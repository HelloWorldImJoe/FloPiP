import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import Foundation
import ScreenCaptureKit

/// 负责将画中画窗口内的鼠标点击、拖拽、滚轮及键盘事件精确换算坐标并反向投递给源窗口或屏幕区域
@MainActor
final class InteractionForwarder: ObservableObject {
    static let shared = InteractionForwarder()

    /// 实时反映当前进程是否已通过 macOS TCC 辅助功能校验
    @Published var isAccessibilityTrusted: Bool = AXIsProcessTrusted()
    /// 允许用户手动关闭顶部权限提示条，避免干扰
    @Published var isBannerDismissed: Bool = false

    private var monitorTimer: Timer?
    private var appActiveObserver: NSObjectProtocol?

    private init() {
        startPermissionMonitoring()
    }

    /// 实时轮询 + 监听应用切回前台事件，一旦用户在系统设置中开启权限，界面立即自动更新
    private func startPermissionMonitoring() {
        isAccessibilityTrusted = AXIsProcessTrusted()

        appActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.isAccessibilityTrusted = AXIsProcessTrusted()
            }
        }

        monitorTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                let trusted = AXIsProcessTrusted()
                if self?.isAccessibilityTrusted != trusted {
                    self?.isAccessibilityTrusted = trusted
                }
            }
        }
    }

    /// 检查当前应用是否已获得 macOS「辅助功能 (Accessibility)」权限（默认绝不弹窗，避免重复打扰）
    func checkAccessibilityPermission(promptIfNeeded: Bool = false) -> Bool {
        let trusted: Bool
        if promptIfNeeded {
            let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            let options = [promptKey: true] as CFDictionary
            trusted = AXIsProcessTrustedWithOptions(options)
        } else {
            trusted = AXIsProcessTrusted()
        }
        isAccessibilityTrusted = trusted
        return trusted
    }

    /// 打开系统设置 -> 隐私与安全性 -> 辅助功能
    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// 激活并跳转到源应用窗口
    func activateSourceApp(pid: pid_t?) {
        guard let pid = pid,
              let app = NSRunningApplication(processIdentifier: pid) else { return }
        app.activate(options: [.activateAllWindows])
    }

    /// 实时查询某个 CGWindowID 在屏幕上的最新 Bounds（Quartz 左上角原点坐标系）
    func currentWindowBounds(windowID: CGWindowID) -> CGRect? {
        guard let infoList = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
              let info = infoList.first,
              let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
            return nil
        }
        return rect
    }

    /// 将画中画内部的归一化坐标 (0~1, 左上角为 0,0) 映射为全局 Quartz 屏幕坐标并执行鼠标点击
    /// 注意：不再使用 checkAccessibilityPermission(promptIfNeeded: true) 拦截或弹窗，直接执行 CGEvent 投递
    func forwardClick(
        normalizedPoint: CGPoint,
        targetQuartzRect: CGRect,
        sourcePID: pid_t?,
        isRightClick: Bool = false,
        clickCount: Int64 = 1
    ) {
        isAccessibilityTrusted = AXIsProcessTrusted()

        let clampedX = min(max(normalizedPoint.x, 0.0), 1.0)
        let clampedY = min(max(normalizedPoint.y, 0.0), 1.0)

        let targetPoint = CGPoint(
            x: targetQuartzRect.origin.x + clampedX * targetQuartzRect.width,
            y: targetQuartzRect.origin.y + clampedY * targetQuartzRect.height
        )

        // 记录当前鼠标在 Quartz 坐标系下的位置，点击完成后瞬移回原位
        let currentAppKitMouse = NSEvent.mouseLocation
        let primaryScreenHeight = NSScreen.screens.first?.frame.height ?? 900
        let savedQuartzMouse = CGPoint(
            x: currentAppKitMouse.x,
            y: primaryScreenHeight - currentAppKitMouse.y
        )

        let downType: CGEventType = isRightClick ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = isRightClick ? .rightMouseUp : .leftMouseUp
        let button: CGMouseButton = isRightClick ? .right : .left

        guard let src = CGEventSource(stateID: .hidSystemState),
              let downEvent = CGEvent(mouseEventSource: src, mouseType: downType, mouseCursorPosition: targetPoint, mouseButton: button),
              let upEvent = CGEvent(mouseEventSource: src, mouseType: upType, mouseCursorPosition: targetPoint, mouseButton: button) else {
            return
        }

        downEvent.setIntegerValueField(.mouseEventClickState, value: clickCount)
        upEvent.setIntegerValueField(.mouseEventClickState, value: clickCount)

        downEvent.post(tap: .cghidEventTap)
        usleep(12_000)
        upEvent.post(tap: .cghidEventTap)

        if let moveBack = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: savedQuartzMouse, mouseButton: .left) {
            moveBack.post(tap: .cghidEventTap)
        }
    }

    /// 将画中画上的滚轮事件转发给源窗口或源屏幕区域（直接投递，不弹窗拦截）
    func forwardScroll(
        normalizedPoint: CGPoint,
        targetQuartzRect: CGRect,
        sourcePID: pid_t?,
        deltaX: Int32,
        deltaY: Int32
    ) {
        guard let src = CGEventSource(stateID: .hidSystemState),
              let scrollEvent = CGEvent(
                  scrollWheelEvent2Source: src,
                  units: .pixel,
                  wheelCount: 2,
                  wheel1: deltaY,
                  wheel2: deltaX,
                  wheel3: 0
              ) else {
            return
        }

        if let pid = sourcePID {
            scrollEvent.postToPid(pid)
        } else {
            let clampedX = min(max(normalizedPoint.x, 0.0), 1.0)
            let clampedY = min(max(normalizedPoint.y, 0.0), 1.0)
            let targetPoint = CGPoint(
                x: targetQuartzRect.origin.x + clampedX * targetQuartzRect.width,
                y: targetQuartzRect.origin.y + clampedY * targetQuartzRect.height
            )
            scrollEvent.location = targetPoint
            scrollEvent.post(tap: .cghidEventTap)
        }
    }

    /// 将画中画处于焦点时的键盘按键直接转发给源应用进程 (postToPid，不弹窗拦截)
    func forwardKeyEvent(_ event: NSEvent, toPID pid: pid_t?) -> Bool {
        guard let pid = pid,
              let cgEvent = event.cgEvent?.copy() else {
            return false
        }
        cgEvent.postToPid(pid)
        return true
    }
}
