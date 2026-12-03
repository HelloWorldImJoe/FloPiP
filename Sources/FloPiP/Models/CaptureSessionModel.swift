import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit
import SwiftUI

enum CaptureSourceDescriptor {
    case window(SCWindow)
    case windowRegion(SCWindow, normalized: CGRect)
    case display(SCDisplay, cropRect: CGRect?)
    case pickerFilter(SCContentFilter, contentSize: CGSize, title: String, cropRect: CGRect?)
    case staticImage(NSImage, title: String)
    case vnc(VNCConnectionConfig)
}

@MainActor
final class CaptureSessionModel: NSObject, ObservableObject {
    let id = UUID()
    @Published var title: String
    @Published var subtitle: String
    let isStaticScreenshot: Bool
    let isVNCSession: Bool

    @Published var fps: Int = 30 {
        didSet {
            if isVNCSession {
                vncClient?.setFPS(fps)
                statusText = isPaused ? "VNC 已暂停" : "VNC 正在同步 (\(fps) FPS)"
                return
            }
            guard !isStaticScreenshot else { return }
            Task { await updateStreamConfiguration() }
        }
    }
    @Published var isPaused: Bool = false {
        didSet {
            if isVNCSession {
                vncClient?.setPaused(isPaused)
                statusText = isPaused ? "VNC 已暂停" : "VNC 正在同步 (\(fps) FPS)"
            } else if !isStaticScreenshot, isPaused != oldValue {
                if !isPaused, !isCaptureInterrupted, let sample = pendingPausedFrame {
                    presentCaptureFrame(sample)
                }
                pendingPausedFrame = nil
                if isPaused { endWindowFallback() } else { scheduleWindowFallback() }
                if !isCaptureInterrupted, stream != nil { statusText = liveCaptureStatus }
            }
        }
    }
    @Published var opacity: Double = 1.0 {
        didSet {
            onOpacityChanged?(opacity)
        }
    }
    @Published var isClickThrough: Bool = false {
        didSet {
            if isClickThrough {
                isInteractiveMode = false
            }
            onClickThroughChanged?(isClickThrough)
        }
    }
    @Published var isInteractiveMode: Bool = false {
        didSet {
            if isInteractiveMode {
                isClickThrough = false
                if isVNCSession {
                    statusText = "VNC 远程互动（点击/滚轮/键盘直达远程桌面）"
                } else {
                    _ = InteractionForwarder.shared.checkAccessibilityPermission(promptIfNeeded: false)
                    if !isCaptureInterrupted { statusText = "互动模式（点击/滚轮直控源窗口）" }
                }
            } else {
                if isVNCSession {
                    statusText = isPaused ? "VNC 已暂停" : "VNC 正在同步 (\(fps) FPS)"
                } else if !isCaptureInterrupted {
                    statusText = isStaticScreenshot ? "静态截屏贴图" : liveCaptureStatus
                }
            }
            onInteractiveModeChanged?(isInteractiveMode)
        }
    }
    @Published var floatAboveFullScreen: Bool = false {
        didSet {
            onWindowLevelChanged?(floatAboveFullScreen)
        }
    }
    @Published var showsCursor: Bool = false {
        didSet {
            guard !isStaticScreenshot && !isVNCSession else { return }
            Task { await updateStreamConfiguration() }
        }
    }
    var keepsSourceRendering = true {
        didSet {
            guard keepsSourceRendering != oldValue else { return }
            if keepsSourceRendering {
                scheduleWindowFallback()
            } else {
                endWindowFallback()
                if statusText == "后台补帧 · 等待实时采集恢复" {
                    statusText = "保留上一帧 · 等待实时采集恢复"
                }
            }
        }
    }
    @Published var isPreviewExpanded = false
    @Published var isPreviewPinned = false
    var onPreviewRequested: (() -> Void)?
    @Published var isHovering: Bool = false
    @Published private(set) var isCaptureInterrupted = false
    var captureBadge: String {
        if statusText.hasPrefix("保活屏") { return statusText }
        if statusText.hasPrefix("后台补帧") { return "后台补帧" }
        if statusText.hasPrefix("采集已停止") { return "采集已停止" }
        return "等待源画面"
    }
    @Published var statusText: String = "准备就绪"
    @Published var aspectRatio: CGSize = CGSize(width: 16, height: 10)
    @Published var toastMessage: String? = nil

    private(set) var sourceWindowID: CGWindowID?
    private(set) var sourcePID: pid_t?
    private(set) var fallbackQuartzRect: CGRect
    private(set) var vncClient: VNCStreamClient?

    let renderView = SampleBufferRenderView(frame: NSRect(x: 0, y: 0, width: 420, height: 260))

    var onOpacityChanged: ((Double) -> Void)?
    var onClickThroughChanged: ((Bool) -> Void)?
    var onInteractiveModeChanged: ((Bool) -> Void)?
    var onWindowLevelChanged: ((Bool) -> Void)?
    var onCloseRequested: (() -> Void)?
    var onFitAspectRatioRequested: (() -> Void)?
    var onResizePresetRequested: ((CGFloat) -> Void)?
    var onFreezeFrameToPinRequested: ((NSImage) -> Void)?

    private var stream: SCStream?
    private var streamOutput: StreamOutputBridge?
    private var streamGeneration = 0
    private var observedWorkspace = false
    private var didRetrySystemStop = false
    private var didRefreshInterruptedFilter = false
    private var refreshTask: Task<Void, Never>?
    private var restartTask: Task<Void, Never>?
    private var captureActivity: NSObjectProtocol?
    private var fallbackTask: Task<Void, Never>?
    private var fallbackID: UUID?
    private var sourceReportedUnavailable = false
    private var windowRecoveryEpoch = 0
    private var lastWindowVisibility: Bool?
    private var rebuiltWindowStreamEpoch: Int?
    private var workspaceChangedAt: ContinuousClock.Instant?
    private var lastStreamFrame: ContinuousClock.Instant?
    private var pendingPausedFrame: CMSampleBuffer?
    private var liveCaptureStatus: String {
        if isPaused { return "已暂停" }
        if isInteractiveMode { return "互动模式（点击/滚轮直控源窗口）" }
        return isSourceParked ? "保活屏 · 正在捕获" : "正在捕获 (\(fps) FPS)"
    }
    private var filter: SCContentFilter?
    private var sourceRect: CGRect?
    private var windowCrop: CGRect?
    private var captureSize: CGSize = CGSize(width: 1280, height: 800)
    private var displayScaleFactor: CGFloat = 2.0
    private var staticSnapshotImage: NSImage?
    private let videoSampleQueue = DispatchQueue(label: "com.openfloatmac.samplequeue.\(UUID().uuidString)", qos: .userInteractive)

    init(descriptor: CaptureSourceDescriptor) {
        switch descriptor {
        case .window(let window), .windowRegion(let window, _):
            let appName = window.owningApplication?.applicationName ?? "窗口"
            let winTitle = (window.title?.isEmpty == false) ? window.title! : appName
            self.title = winTitle
            self.subtitle = "窗口捕获 · \(appName)"
            self.isStaticScreenshot = false
            self.isVNCSession = false
            self.filter = SCContentFilter(desktopIndependentWindow: window)
            self.sourceWindowID = window.windowID
            self.sourcePID = window.owningApplication?.processID
            self.fallbackQuartzRect = window.frame
            let w = max(window.frame.width, 200)
            let h = max(window.frame.height, 140)
            self.captureSize = CGSize(width: w, height: h)
            self.aspectRatio = CGSize(width: w, height: h)
            if case .windowRegion(_, let crop) = descriptor {
                let safe = crop.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
                if !safe.isNull && safe.width > 0 && safe.height > 0 {
                    windowCrop = safe
                    title = "区域 · \(winTitle)"
                    aspectRatio = CGSize(width: w * safe.width, height: h * safe.height)
                    fps = 15
                }
            }

        case .display(let display, let cropRect):
            self.isStaticScreenshot = false
            self.isVNCSession = false
            let displayBounds = CGDisplayBounds(display.displayID)
            if let crop = cropRect {
                self.title = "区域画中画 (\(Int(crop.width))×\(Int(crop.height)))"
                self.subtitle = "屏幕区域裁剪 (sourceRect)"
                self.sourceRect = crop
                self.captureSize = CGSize(width: max(crop.width, 100), height: max(crop.height, 80))
                self.aspectRatio = self.captureSize
                self.fallbackQuartzRect = CGRect(
                    x: displayBounds.origin.x + crop.origin.x,
                    y: displayBounds.origin.y + crop.origin.y,
                    width: crop.width,
                    height: crop.height
                )
            } else {
                self.title = "桌面 \(display.displayID)"
                self.subtitle = "全屏捕获 (\(display.width)×\(display.height))"
                self.captureSize = CGSize(width: CGFloat(display.width), height: CGFloat(display.height))
                self.aspectRatio = self.captureSize
                self.fallbackQuartzRect = displayBounds
            }
            self.filter = SCContentFilter(display: display, excludingWindows: [])

        case .pickerFilter(let pickerFilter, let size, let pickerTitle, let cropRect):
            self.title = pickerTitle
            self.subtitle = cropRect != nil ? "免权限屏幕区域裁剪" : "SCContentSharingPicker 授权流"
            self.isStaticScreenshot = false
            self.isVNCSession = false
            self.filter = pickerFilter
            if #available(macOS 15.2, *), pickerFilter.style == .window,
               pickerFilter.includedWindows.count == 1, let window = pickerFilter.includedWindows.first {
                self.sourceWindowID = window.windowID
                self.sourcePID = window.owningApplication?.processID
            }
            self.sourceRect = cropRect
            let validSize = (size.width > 50 && size.height > 50) ? size : CGSize(width: 960, height: 600)
            self.captureSize = validSize
            self.aspectRatio = validSize
            if let crop = cropRect {
                self.fallbackQuartzRect = crop
            } else {
                let filterRect = pickerFilter.contentRect
                self.fallbackQuartzRect = (filterRect.width > 10 && filterRect.height > 10)
                    ? filterRect
                    : (NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900))
            }

        case .staticImage(let image, let pinTitle):
            self.title = pinTitle
            self.subtitle = "静态截屏贴图 (\(Int(image.size.width))×\(Int(image.size.height)))"
            self.isStaticScreenshot = true
            self.isVNCSession = false
            self.staticSnapshotImage = image
            let w = max(image.size.width, 120)
            let h = max(image.size.height, 80)
            self.captureSize = CGSize(width: w, height: h)
            self.aspectRatio = CGSize(width: w, height: h)
            self.fallbackQuartzRect = CGRect(origin: .zero, size: image.size)
            self.statusText = "静态贴图 (\(Int(image.size.width))×\(Int(image.size.height)))"

        case .vnc(let vncConfig):
            self.title = "VNC · \(vncConfig.title)"
            self.subtitle = "RFB 远程桌面直连 (\(vncConfig.host):\(vncConfig.port))"
            self.isStaticScreenshot = false
            self.isVNCSession = true
            self.captureSize = CGSize(width: 1280, height: 800)
            self.aspectRatio = CGSize(width: 16, height: 10)
            self.fallbackQuartzRect = CGRect(x: 0, y: 0, width: 1280, height: 800)
            self.statusText = "正在连接 VNC \(vncConfig.title)..."
            let client = VNCStreamClient(config: vncConfig)
            self.vncClient = client
            // VNC 模式默认直接开启远程互动（无需本地辅助功能权限即可直接点击和输入远程桌面）
            self.isInteractiveMode = true
        }
        super.init()
    }

    func currentTargetQuartzRect() -> CGRect {
        if let windowID = sourceWindowID {
            if let liveRect = InteractionForwarder.shared.currentWindowBounds(windowID: windowID) {
                fallbackQuartzRect = liveRect
            }
            let bounds = fallbackQuartzRect
            return windowCrop.map { CGRect(x: bounds.minX + bounds.width * $0.minX,
                                           y: bounds.minY + bounds.height * $0.minY,
                                           width: bounds.width * $0.width, height: bounds.height * $0.height) } ?? bounds
        }
        if let crop = sourceRect {
            return crop
        }
        if let filterRect = filter?.contentRect, filterRect.width > 10, filterRect.height > 10 {
            return filterRect
        }
        return fallbackQuartzRect
    }

    @Published private(set) var isSourceParked = false
    @Published private(set) var isChangingSourceParking = false
    private var parkingTask: Task<Void, Never>?
    private var parkingCaptureTask: Task<Void, Never>?
    private var parkedInterruptionTask: Task<Void, Never>?
    private var didRetryParkedInterruption = false
    private var unparkedFilter: SCContentFilter?
    private var parkedCaptureRect: CGRect?
    private var isLeavingSource = false

    var supportsSourceParking: Bool {
        sourceWindowID != nil && sourcePID != nil && sourceRect == nil && !isVNCSession && !isStaticScreenshot
    }

    var sourceParkingTitle: String { isSourceParked ? "恢复源窗口位置" : "移到保活屏（防遮挡）" }

    func toggleSourceParking() {
        guard !isLeavingSource, !isChangingSourceParking, supportsSourceParking,
              let windowID = sourceWindowID, let pid = sourcePID else { return }
        if isSourceParked {
            restoreParkedSource()
            return
        }
        guard stream != nil else { showToast("请等待实时采集连接后再启用保活屏"); return }
        isChangingSourceParking = true
        endWindowFallback()
        refreshTask?.cancel()
        parkingTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.parkingTask = nil
                self.isChangingSourceParking = false
                if !self.isLeavingSource { self.workspaceDidChange() }
            }
            let parking = SourceWindowParking.shared
            let result = await parking.park(id: windowID, pid: pid, owner: self.id) { [weak self] in
                guard let self, self.sourceWindowID == windowID else { return }
                let wasParked = self.isSourceParked
                self.isSourceParked = false
                if wasParked && !self.isLeavingSource { self.reconnectRestoredWindow() }
            }
            guard !Task.isCancelled, !self.isLeavingSource, self.sourceWindowID == windowID else { return }
            self.isSourceParked = parking.isManaging(id: windowID, owner: self.id)
            switch result {
            case .parked:
                if self.isSourceParked {
                    self.didRetryParkedInterruption = false
                    self.connectParkedWindow(windowID: windowID, pid: pid)
                }
            case .failed(let message): self.showToast(message)
            case .skipped: self.showToast("源窗口当前不可移到保活屏")
            }
            if !self.isCaptureInterrupted { self.statusText = self.liveCaptureStatus }
        }
    }

    private func connectParkedWindow(windowID: CGWindowID, pid: pid_t) {
        if unparkedFilter == nil { unparkedFilter = filter }
        parkingCaptureTask?.cancel()
        parkedCaptureRect = nil
        disconnectStreamForParking()
        statusText = "保活屏 · 等待首帧"
        parkingCaptureTask = Task { [weak self] in
            guard let self else { return }
            let parking = SourceWindowParking.shared
            var independentFilter: SCContentFilter?
            // A newly created display may lag behind the WindowServer list.
            for attempt in 0..<8 {
                if attempt > 0 { try? await Task.sleep(for: .milliseconds(200)) }
                guard !Task.isCancelled, self.isSourceParked, !self.isLeavingSource else { return }
                let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
                guard !Task.isCancelled, self.isSourceParked, !self.isLeavingSource else { return }
                guard let placement = parking.capturePlacement(id: windowID, owner: self.id),
                      let content, let window = content.windows.first(where: {
                          $0.windowID == windowID && $0.owningApplication?.processID == pid
                      }) else { continue }
                independentFilter = SCContentFilter(desktopIndependentWindow: window)
                guard let display = content.displays.first(where: { $0.displayID == placement.displayID }) else { continue }
                // Bind to the compositor on the virtual display; never include another window or the desktop.
                self.filter = SCContentFilter(display: display, including: [window])
                self.parkedCaptureRect = placement.sourceRect
                await self.startCapture()
                guard !Task.isCancelled, self.isSourceParked, !self.isLeavingSource else { return }
                if await self.waitForParkedFirstFrame() { return }
                break
            }
            guard !Task.isCancelled, self.isSourceParked, !self.isLeavingSource else { return }
            if let independentFilter {
                // If this system cannot stream the virtual compositor, try a fresh single-window stream.
                self.disconnectStreamForParking()
                self.filter = independentFilter
                self.parkedCaptureRect = nil
                await self.startCapture()
                if await self.waitForParkedFirstFrame() { return }
            }
            guard !Task.isCancelled, self.isSourceParked, !self.isLeavingSource else { return }
            self.isCaptureInterrupted = true
            self.statusText = "保活屏未收到新帧 · 保留上一帧"
        }
    }

    private func waitForParkedFirstFrame() async -> Bool {
        for _ in 0..<30 {
            guard !Task.isCancelled, isSourceParked, !isLeavingSource, stream != nil else { return false }
            if lastStreamFrame != nil { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return !Task.isCancelled && isSourceParked && !isLeavingSource && lastStreamFrame != nil
    }

    private func retryParkedInterruptionIfNeeded() {
        guard isSourceParked, unparkedFilter != nil, !didRetryParkedInterruption,
              parkedInterruptionTask == nil, let lastStreamFrame,
              let windowID = sourceWindowID, let pid = sourcePID else { return }
        let generation = streamGeneration
        parkedInterruptionTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1000))
            guard let self, !Task.isCancelled else { return }
            self.parkedInterruptionTask = nil
            guard self.isSourceParked, !self.isLeavingSource, self.streamGeneration == generation,
                  self.isCaptureInterrupted, self.lastStreamFrame == lastStreamFrame else { return }
            self.didRetryParkedInterruption = true
            self.connectParkedWindow(windowID: windowID, pid: pid)
        }
    }

    private func reconnectRestoredWindow() {
        parkingCaptureTask?.cancel()
        parkedInterruptionTask?.cancel()
        parkedInterruptionTask = nil
        guard let original = unparkedFilter else { workspaceDidChange(); return }
        unparkedFilter = nil
        parkedCaptureRect = nil
        disconnectStreamForParking()
        filter = original
        statusText = "正在重新连接源窗口 · 保留上一帧"
        let generation = streamGeneration
        parkingCaptureTask = Task { [weak self] in
            guard let self else { return }
            let refreshed = await self.resolveDesktopIndependentFilter()
            guard !Task.isCancelled, !self.isLeavingSource, self.streamGeneration == generation else { return }
            self.filter = refreshed ?? original
            await self.startCapture()
        }
    }

    private func disconnectStreamForParking() {
        streamGeneration += 1
        endWindowFallback()
        restartTask?.cancel()
        refreshTask?.cancel()
        if let previousStream = stream {
            if let streamOutput { try? previousStream.removeStreamOutput(streamOutput, type: .screen) }
            Task { try? await previousStream.stopCapture() }
        }
        stream = nil
        streamOutput = nil
        pendingPausedFrame = nil
        lastStreamFrame = nil
        isCaptureInterrupted = true
    }

    private func restoreParkedSource(raise: Bool = false, reportFailure: Bool = true) {
        parkingTask?.cancel()
        guard let windowID = sourceWindowID else { return }
        let parking = SourceWindowParking.shared
        parking.restore(id: windowID, owner: id, raise: raise)
        isSourceParked = parking.isManaging(id: windowID, owner: id)
        if isSourceParked && reportFailure { showToast("正在恢复源窗口位置，请稍候") }
    }

    func bringSourceToFront() {
        if let pid = sourcePID {
            restoreParkedSource(raise: true)
            InteractionForwarder.shared.activateSourceApp(pid: pid)
            workspaceDidChange()
        }
    }

    // MARK: - 截屏贴图与抽帧操作

    private func captureActionFrame() -> CGImage? {
        guard let image = renderView.capturePresentedFrame() else {
            showToast("暂无可用画面")
            return nil
        }
        return image
    }

    func copyCurrentFrameToClipboard() {
        guard let image = captureActionFrame() else { return }
        let copied = ScreenshotPinService.shared.copyImageToClipboard(image)
        showToast(copied ? "已复制图片到剪贴板" : "复制图片失败")
    }

    func saveCurrentFrameAsPNG() {
        guard let image = captureActionFrame() else { return }
        let name = title
        Task {
            do {
                if try await ScreenshotPinService.shared.saveImageAsPNG(image, suggestedName: name) {
                    showToast("已保存 PNG 图片")
                }
            } catch {
                showToast("保存失败：\(error.localizedDescription)")
            }
        }
    }

    func freezeCurrentFrameAsPin() {
        guard let image = captureActionFrame() else { return }
        onFreezeFrameToPinRequested?(ScreenshotPinService.shared.pinImage(from: image))
        showToast("已生成定格悬浮贴图")
    }

    func recognizeTextWithOCR() {
        guard let image = captureActionFrame() else { return }
        showToast("正在识别截图中的文字…")
        Task {
            do {
                guard let text = try await ScreenshotPinService.shared.performOCROnImage(image) else {
                    showToast("未在截图中识别到文字")
                    return
                }
                let pb = NSPasteboard.general
                pb.clearContents()
                if pb.setString(text, forType: .string) {
                    let preview = text.replacingOccurrences(of: "\n", with: " ").prefix(28)
                    showToast("已复制 OCR 结果：\(preview)")
                } else {
                    showToast("复制 OCR 结果失败")
                }
            } catch {
                showToast("OCR 识别失败：\(error.localizedDescription)")
            }
        }
    }

    func showToast(_ message: String) {
        toastMessage = message
        Task {
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            if toastMessage == message {
                toastMessage = nil
            }
        }
    }

    // MARK: - 启动捕获 / VNC 流 / 静态贴图

    func startCapture() async {
        if isStaticScreenshot, let image = staticSnapshotImage {
            renderView.displayStaticImage(image)
            statusText = "静态贴图 (\(Int(image.size.width))×\(Int(image.size.height)))"
            return
        }

        if isVNCSession, let client = vncClient {
            client.setFPS(fps)
            client.onStatusChanged = { [weak self] status in
                Task { @MainActor in
                    self?.statusText = status
                }
            }
            client.onServerNameReceived = { [weak self] desktopName in
                Task { @MainActor in
                    self?.title = "VNC · \(desktopName)"
                }
            }
            client.onFrameUpdated = { [weak self] frameImage, dimensions in
                Task { @MainActor in
                    guard let self = self, !self.isPaused else { return }
                    self.aspectRatio = dimensions
                    self.renderView.displayStaticImage(frameImage)
                }
            }
            client.start()
            return
        }

        guard stream == nil, let filter else { return }
        observeWorkspaceChanges()
        if captureActivity == nil {
            captureActivity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                                    reason: "Keep the user-selected live preview updating")
        }
        lastStreamFrame = nil
        sourceReportedUnavailable = false
        workspaceChangedAt = nil
        streamGeneration += 1
        let generation = streamGeneration
        let outputBridge = StreamOutputBridge { [weak self] event in
            guard let self, self.streamGeneration == generation else { return }
            self.handleStreamEvent(event)
        } onStreamError: { [weak self] error in
            guard let self, self.streamGeneration == generation else { return }
            self.handleStreamStop(error)
        }
        let newStream = SCStream(filter: filter, configuration: makeStreamConfiguration(), delegate: outputBridge)
        stream = newStream
        streamOutput = outputBridge
        statusText = isSourceParked ? "保活屏 · 等待首帧" : (isCaptureInterrupted ? "正在恢复采集 · 保留上一帧" : "正在连接采集源…")
        do {
            try newStream.addStreamOutput(outputBridge, type: .screen, sampleHandlerQueue: videoSampleQueue)
            try await newStream.startCapture()
            guard streamGeneration == generation else { return }
            scheduleWindowFallback()
        } catch {
            guard streamGeneration == generation else { return }
            handleStreamStop(error, allowRestart: false)
        }
    }

    private func presentCaptureFrame(_ sample: CMSampleBuffer) {
        guard let crop = windowCrop else { renderView.enqueue(sample); return }
        guard let buffer = CMSampleBufferGetImageBuffer(sample),
              let image = ScreenshotPinService.shared.cgImageFromPixelBuffer(buffer, normalizedCrop: crop) else { return }
        renderView.displayStillFrame(image)
    }

    private func displayFallbackFrame(_ image: CGImage) {
        guard let crop = windowCrop else { renderView.displayStillFrame(image); return }
        let rect = CGRect(x: crop.minX * CGFloat(image.width), y: crop.minY * CGFloat(image.height),
                          width: crop.width * CGFloat(image.width), height: crop.height * CGFloat(image.height)).integral
        if let image = image.cropping(to: rect) { renderView.displayStillFrame(image) }
    }

    private func handleStreamEvent(_ event: StreamOutputBridge.Event) {
        switch event {
        case .frame(let sample):
            lastStreamFrame = .now
            sourceReportedUnavailable = false
            workspaceChangedAt = nil
            if isCaptureInterrupted || statusText == "正在连接采集源…" {
                isCaptureInterrupted = false
                didRefreshInterruptedFilter = false
                statusText = liveCaptureStatus
            }
            if isPaused {
                pendingPausedFrame = sample
            } else {
                presentCaptureFrame(sample)
            }
        case .sourceUnavailable:
            sourceReportedUnavailable = true
            pendingPausedFrame = nil
            if !isCaptureInterrupted {
                isCaptureInterrupted = true
                statusText = isSourceParked ? "保活屏暂未出帧 · 保留上一帧" : "等待源画面 · 保留上一帧"
            }
            retryParkedInterruptionIfNeeded()
            scheduleWindowFallback()
        }
    }

    private func handleStreamStop(_ error: Error, allowRestart: Bool = true) {
        streamGeneration += 1
        let generation = streamGeneration
        endWindowFallback()
        endCaptureActivity()
        stream = nil
        streamOutput = nil
        pendingPausedFrame = nil
        isCaptureInterrupted = true
        // 不重试用户主动停止、撤权或源已关闭，也不连续重启。
        if #available(macOS 15.0, *), allowRestart, !isSourceParked, !didRetrySystemStop,
           let captureError = error as? SCStreamError, captureError.code == .systemStoppedStream {
            didRetrySystemStop = true
            statusText = "系统中断了采集 · 正在重连"
            restartTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !Task.isCancelled, self.streamGeneration == generation else { return }
                await self.startCapture()
            }
        } else {
            statusText = "采集已停止：\(error.localizedDescription)"
            retryParkedInterruptionIfNeeded()
        }
    }

    private func observeWorkspaceChanges() {
        guard !observedWorkspace else { return }
        observedWorkspace = true
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(onWorkspaceChange(_:)), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(onWorkspaceChange(_:)), name: NSWorkspace.didWakeNotification, object: nil)
    }

    @objc nonisolated private func onWorkspaceChange(_ notification: Notification) {
        Task { @MainActor [weak self] in self?.workspaceDidChange() }
    }

    private func workspaceDidChange() {
        guard stream != nil, !isSourceParked, !isChangingSourceParking, !isLeavingSource else { return }
        workspaceChangedAt = .now
        windowRecoveryEpoch += 1
        scheduleWindowFallback()
        refreshTask?.cancel()
        // 单窗保活由看门狗恢复，避免两个任务同时更新同一条流。
        guard fallbackTask == nil else { return }
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, !Task.isCancelled, self.isCaptureInterrupted, !self.didRefreshInterruptedFilter,
                  let stream = self.stream, let filter = self.filter else { return }
            self.didRefreshInterruptedFilter = true
            // 给系统自行恢复的机会，只在桌面变更或唤醒时重应用一次同一采集源。
            try? await stream.updateContentFilter(filter)
        }
    }

    // 只在单个授权窗口停止出帧时尝试补帧，不切换桌面、不激活源应用。
    private func scheduleWindowFallback() {
        guard keepsSourceRendering, !isPaused, !isSourceParked, !isChangingSourceParking, !isLeavingSource, stream != nil, fallbackTask == nil,
              sourceRect == nil, let filter, filter.style == .window else { return }
        if #available(macOS 15.2, *), filter.includedWindows.count > 1 { return }
        let id = UUID()
        fallbackID = id
        fallbackTask = Task { [weak self] in
            var nextAttempt = ContinuousClock.now
            var failureCount = 0
            var observedFrame: ContinuousClock.Instant?
            var observedEpoch: Int?
            var attemptedRebind = false
            var rebuiltFilter: SCContentFilter?
            var rebindTime: ContinuousClock.Instant?
            var captureFilter = filter
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled, self.fallbackID == id, let stream = self.stream else { break }
                let isOnScreen = self.windowIsOnScreen()
                if let isOnScreen, let previous = self.lastWindowVisibility, previous != isOnScreen {
                    // Mission Control can move a window without changing the active Space.
                    self.windowRecoveryEpoch += 1
                    self.workspaceChangedAt = .now
                }
                self.lastWindowVisibility = isOnScreen
                let epoch = self.windowRecoveryEpoch
                let now = ContinuousClock.now
                let lastFrame = self.lastStreamFrame
                if observedFrame != lastFrame || observedEpoch != epoch {
                    observedFrame = lastFrame
                    observedEpoch = epoch
                    failureCount = 0
                    nextAttempt = now
                    attemptedRebind = false
                    rebuiltFilter = nil
                    rebindTime = nil
                }
                if let lastFrame, lastFrame.duration(to: now) < .seconds(1) { continue }
                if let pid = self.sourcePID, NSRunningApplication(processIdentifier: pid)?.isTerminated != false { break }
                guard self.shouldSupplementWindow(hasStreamFrame: lastFrame != nil, isOnScreen: isOnScreen, now: now) else { continue }
                if !self.isCaptureInterrupted {
                    self.isCaptureInterrupted = true
                    self.statusText = "等待源画面 · 保留上一帧"
                }
                if let rebuiltFilter, let rebindTime, rebindTime.duration(to: now) >= .seconds(2),
                   self.rebuiltWindowStreamEpoch != epoch, CGPreflightScreenCaptureAccess() {
                    self.rebuiltWindowStreamEpoch = epoch
                    self.rebuildWindowStream(using: rebuiltFilter, replacing: stream)
                    break
                }
                guard now >= nextAttempt else { continue }

                if !attemptedRebind {
                    attemptedRebind = true
                    // 从包含离屏窗口的列表重新解析同一个窗口，而不是沿用移动前的窗口对象。
                    // 没有全局权限时保留系统选择器给出的原始采集范围。
                    let refreshedFilter = await self.resolveDesktopIndependentFilter()
                    guard !Task.isCancelled, self.fallbackID == id else { break }
                    guard self.windowRecoveryEpoch == epoch, self.lastStreamFrame == lastFrame else { continue }
                    rebuiltFilter = refreshedFilter
                    rebindTime = .now
                    let candidate = refreshedFilter ?? captureFilter
                    do {
                        try await stream.updateContentFilter(candidate)
                        guard !Task.isCancelled, self.fallbackID == id else { break }
                        self.filter = candidate
                        captureFilter = candidate
                    } catch {
                        // 更新流失败时，单帧仍可以使用同一窗口的新过滤器。
                        guard !Task.isCancelled, self.fallbackID == id else { break }
                        captureFilter = candidate
                    }
                    guard self.windowRecoveryEpoch == epoch, self.lastStreamFrame == lastFrame else { continue }
                }

                do {
                    let image = try await SCScreenshotManager.captureImage(contentFilter: captureFilter,
                                                                            configuration: self.makeStreamConfiguration())
                    guard !Task.isCancelled, self.fallbackID == id else { break }
                    // 单帧请求期间实时流已恢复时，不用较旧的截图覆盖新画面。
                    guard self.windowRecoveryEpoch == epoch, lastFrame == self.lastStreamFrame else { continue }
                    self.displayFallbackFrame(image)
                    self.isCaptureInterrupted = true
                    if self.statusText != "后台补帧 · 等待实时采集恢复" {
                        self.statusText = "后台补帧 · 等待实时采集恢复"
                    }
                    failureCount = 0
                    nextAttempt = .now
                } catch {
                    guard !Task.isCancelled, self.fallbackID == id else { break }
                    guard self.windowRecoveryEpoch == epoch, lastFrame == self.lastStreamFrame else { continue }
                    failureCount = min(3, failureCount + 1)
                    nextAttempt = .now.advanced(by: .seconds(1 << failureCount))
                    if !self.isCaptureInterrupted || self.statusText == "后台补帧 · 等待实时采集恢复" {
                        self.isCaptureInterrupted = true
                        self.statusText = "等待源画面 · 保留上一帧"
                    }
                }
            }
            if self?.fallbackID == id { self?.endWindowFallback() }
        }
    }

    private func resolveDesktopIndependentFilter() async -> SCContentFilter? {
        guard let windowID = sourceWindowID, let pid = sourcePID, CGPreflightScreenCaptureAccess(),
              let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false),
              let window = content.windows.first(where: { $0.windowID == windowID && $0.owningApplication?.processID == pid }) else {
            return nil
        }
        return SCContentFilter(desktopIndependentWindow: window)
    }

    private func rebuildWindowStream(using filter: SCContentFilter, replacing previousStream: SCStream) {
        // Only rebuild when resolution proved this is the same authorized window and process.
        // Keep the last presented frame until ScreenCaptureKit produces a replacement.
        guard stream === previousStream else { return }
        streamGeneration += 1
        let generation = streamGeneration
        endWindowFallback()
        refreshTask?.cancel()
        self.filter = filter
        let originalOutput = streamOutput
        if let originalOutput { try? previousStream.removeStreamOutput(originalOutput, type: .screen) }
        stream = nil
        streamOutput = nil
        pendingPausedFrame = nil
        isCaptureInterrupted = true
        statusText = "正在重连源窗口 · 保留上一帧"
        restartTask?.cancel()
        restartTask = Task { [weak self] in
            try? await previousStream.stopCapture()
            guard let self, !Task.isCancelled, self.streamGeneration == generation else { return }
            await self.startCapture()
        }
    }

    private func windowIsOnScreen() -> Bool? {
        guard let sourceWindowID else { return nil }
        let windows = CGWindowListCopyWindowInfo(.optionIncludingWindow, sourceWindowID) as? [[String: Any]]
        let info = windows?.first { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == sourceWindowID }
        // A window can disappear from WindowServer's list while in a different Space.
        return (info?[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true
    }

    private func shouldSupplementWindow(hasStreamFrame: Bool, isOnScreen: Bool?, now: ContinuousClock.Instant) -> Bool {
        if sourceReportedUnavailable || !hasStreamFrame || isCaptureInterrupted || isOnScreen == false { return true }
        // Also probe briefly when returning to the source desktop, including when a picker doesn't expose the window ID.
        return workspaceChangedAt.map { $0.duration(to: now) < .seconds(5) } ?? false
    }

    func ownsStream(_ candidate: SCStream) -> Bool { stream === candidate }

    private func endWindowFallback() {
        fallbackID = nil
        fallbackTask?.cancel()
        fallbackTask = nil
    }

    private func endCaptureActivity() {
        if let captureActivity { ProcessInfo.processInfo.endActivity(captureActivity) }
        captureActivity = nil
    }

    var layoutSourceAfterPickerUpdate: FloatLayout.Source? {
        guard let filter, sourceRect == nil else { return nil }
        return FloatLayout.Source(descriptor: .pickerFilter(filter, contentSize: filter.contentRect.size, title: title, cropRect: nil))
    }

    func updateWithPickerFilter(_ newFilter: SCContentFilter) async {
        isLeavingSource = true
        parkingCaptureTask?.cancel()
        parkedInterruptionTask?.cancel()
        parkedInterruptionTask = nil
        if unparkedFilter != nil { disconnectStreamForParking() }
        unparkedFilter = nil
        parkedCaptureRect = nil
        let generation = streamGeneration
        restoreParkedSource(reportFailure: false)
        await parkingTask?.value
        guard generation == streamGeneration else { return }
        isLeavingSource = false
        isSourceParked = false
        endWindowFallback()
        windowRecoveryEpoch += 1
        lastWindowVisibility = nil
        sourceReportedUnavailable = false
        workspaceChangedAt = nil
        lastStreamFrame = nil
        refreshTask?.cancel()
        self.filter = newFilter
        windowCrop = nil // A new system-selected source does not inherit the old window's crop.
        sourceWindowID = nil
        sourcePID = nil
        if #available(macOS 15.2, *), newFilter.style == .window,
           newFilter.includedWindows.count == 1, let window = newFilter.includedWindows.first {
            sourceWindowID = window.windowID
            sourcePID = window.owningApplication?.processID
        }
        guard let stream = stream else {
            await startCapture()
            return
        }
        do {
            try await stream.updateContentFilter(newFilter)
            scheduleWindowFallback()
            if !isCaptureInterrupted { statusText = liveCaptureStatus }
        } catch {
            self.statusText = "更新捕获源失败: \(error.localizedDescription)"
        }
    }

    func updateStreamConfiguration() async {
        guard let stream = stream else { return }
        let config = makeStreamConfiguration()
        do {
            try await stream.updateConfiguration(config)
            if !isCaptureInterrupted { statusText = liveCaptureStatus }
        } catch {
            self.statusText = "配置更新失败: \(error.localizedDescription)"
        }
    }

    private func makeStreamConfiguration() -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        let scale = NSScreen.main?.backingScaleFactor ?? displayScaleFactor
        config.width = max(Int(captureSize.width * scale), 320)
        config.height = max(Int(captureSize.height * scale), 200)
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(fps, 1)))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = showsCursor
        config.queueDepth = 5
        config.ignoreGlobalClipSingleWindow = true
        if let crop = parkedCaptureRect {
            config.sourceRect = crop
            config.width = max(Int(crop.width * scale), 1)
            config.height = max(Int(crop.height * scale), 1)
        } else if let crop = sourceRect {
            config.sourceRect = crop
        }
        return config
    }

    func stopCapture() {
        isLeavingSource = true
        parkingCaptureTask?.cancel()
        parkedInterruptionTask?.cancel()
        restoreParkedSource(reportFailure: false)
        endWindowFallback()
        endCaptureActivity()
        streamGeneration += 1
        refreshTask?.cancel()
        restartTask?.cancel()
        if observedWorkspace {
            NSWorkspace.shared.notificationCenter.removeObserver(self)
            observedWorkspace = false
        }
        pendingPausedFrame = nil
        streamOutput = nil
        if isVNCSession {
            vncClient?.stop()
            vncClient = nil
        }
        let activeStream = stream
        stream = nil
        if let activeStream = activeStream {
            Task {
                try? await activeStream.stopCapture()
            }
        }
        renderView.flush()
    }
}

final class StreamOutputBridge: NSObject, SCStreamOutput, SCStreamDelegate {
    enum Event {
        case frame(CMSampleBuffer)
        case sourceUnavailable
    }

    private let lock = NSLock()
    private var pendingEvent: Event?
    private let onEvent: @MainActor (Event) -> Void
    private let onStreamError: @MainActor (Error) -> Void

    init(onEvent: @escaping @MainActor (Event) -> Void, onStreamError: @escaping @MainActor (Error) -> Void) {
        self.onEvent = onEvent
        self.onStreamError = onStreamError
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus) else { return }
        switch status {
        case .complete, .started:
            guard CMSampleBufferDataIsReady(sampleBuffer), CMSampleBufferGetImageBuffer(sampleBuffer) != nil else { return }
            publish(.frame(sampleBuffer))
        case .blank, .suspended, .stopped:
            publish(.sourceUnavailable)
        case .idle:
            // 静止画面不是流故障，不清屏、不重连。
            break
        @unknown default:
            break
        }
    }

    private func publish(_ event: Event) {
        lock.lock()
        let needsDelivery = pendingEvent == nil
        pendingEvent = event
        lock.unlock()
        // 主线程忙时只保留最新事件，避免堆积旧帧占满 ScreenCaptureKit 的缓冲池。
        guard needsDelivery else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let event = self.takePendingEvent() else { return }
            self.onEvent(event)
        }
    }

    private func takePendingEvent() -> Event? {
        lock.lock()
        defer { lock.unlock() }
        let event = pendingEvent
        pendingEvent = nil
        return event
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in self?.onStreamError(error) }
    }
}
