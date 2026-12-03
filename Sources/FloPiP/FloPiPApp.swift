import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        #if SWIFT_PACKAGE
        if let icon = AppBrand.icon { NSApp.applicationIconImage = icon }
        #endif
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        // 程序退出前自动保存所有 VNC 主机记录与正在运行的 VNC 悬浮窗快照
        PiPManager.shared.handleApplicationWillTerminate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }
}

@main
struct FloPiPApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var manager = PiPManager.shared

    var body: some Scene {
        WindowGroup("FloPiP") {
            DashboardView(manager: manager)
        }
        .defaultSize(width: 1000, height: 660)
        .windowResizability(.contentMinSize)

        // 顶部菜单栏常驻快捷控制
        MenuBarExtra("FloPiP", systemImage: "pip.fill") {
            Button("连接 / 管理 VNC 远程桌面 (\(manager.shortcutLabel(.vnc)))…") {
                manager.showVNCConnection()
            }

            if !manager.savedVNCProfiles.isEmpty {
                Menu("已保存的 VNC 主机记录 (\(manager.savedVNCProfiles.count))") {
                    ForEach(manager.savedVNCProfiles) { profile in
                        Button("开启: \(profile.title)") {
                            manager.launchDirectVNCPiP(config: profile, saveToLibrary: true)
                        }
                    }
                    Divider()
                    Button("同时开启全部 VNC 主机 (\(manager.savedVNCProfiles.count))") {
                        manager.launchAllSavedVNCProfiles()
                    }
                }
            }

            if !manager.lastSavedVNCSnapshots.isEmpty {
                Button("恢复上次关闭前的 VNC 悬浮窗 (\(manager.lastSavedVNCSnapshots.count))") {
                    manager.restoreLastVNCSnapshots()
                }
            }

            Divider()

            Button("截屏悬浮贴图 (\(manager.shortcutLabel(.screenshot)))") {
                manager.startInteractiveScreenshotPin()
            }
            Button("从剪贴板新建贴图 (\(manager.shortcutLabel(.clipboard)))") {
                manager.pinFromClipboard()
            }

            Divider()

            Button("悬浮当前窗口 (\(manager.shortcutLabel(.frontWindow)))") {
                manager.floatFrontWindow()
            }
            Button("系统窗口选择器 (实时画中画)") {
                manager.presentSystemWindowPicker()
            }
            Button("框选实时区域画中画 (\(manager.shortcutLabel(.liveRegion)))") {
                manager.startInteractiveRegionCapture()
            }
            Toggle("保持源窗口渲染", isOn: $manager.keepsSourceRendering)
            Toggle("新建本地浮窗时移走源窗口（保活屏）", isOn: $manager.autoParksNewSourceWindows)
            Toggle("悬停放大预览", isOn: $manager.hoverPreviewEnabled)
            Toggle("窗口右上角一键悬浮", isOn: $manager.windowCornerTriggerEnabled)
            FloatLayoutMenu(manager: manager)

            Divider()

            if manager.sessions.isEmpty {
                Text("当前无活跃悬浮窗")
            } else {
                Text("活跃悬浮窗 (\(manager.sessions.count))")
                ForEach(manager.sessions, id: \.id) { session in
                    let tag = session.isVNCSession ? "[VNC]" : (session.isStaticScreenshot ? "[贴图]" : "[实时]")
                    Menu("\(tag) \(session.title)") {
                        if session.supportsSourceParking {
                            Section {
                                Button(session.sourceParkingTitle) { session.toggleSourceParking() }
                                    .disabled(session.isChangingSourceParking)
                            }
                        }
                        if !session.isStaticScreenshot {
                            Button(session.isPaused ? "恢复画面更新" : "暂停画面更新") {
                                session.isPaused.toggle()
                            }
                            Button(session.isInteractiveMode ? "关闭远程/源窗口互动" : "开启远程/源窗口互动") {
                                session.isInteractiveMode.toggle()
                            }
                            Button("定格当前帧为截屏贴图") {
                                session.freezeCurrentFrameAsPin()
                            }
                        }
                        Button("OCR 识别画面文字并复制") {
                            session.recognizeTextWithOCR()
                        }
                        Button("复制画面图片到剪贴板") {
                            session.copyCurrentFrameToClipboard()
                        }
                        Button("保存为 PNG 图片...") {
                            session.saveCurrentFrameAsPNG()
                        }
                        Divider()
                        Button(session.isClickThrough ? "关闭鼠标穿透" : "开启鼠标穿透") {
                            session.isClickThrough.toggle()
                        }
                        Button(session.floatAboveFullScreen ? "切换为普通置顶 (.floating)" : "切换为全屏之上 (.screenSaver)") {
                            session.floatAboveFullScreen.toggle()
                        }
                        Divider()
                        Button("关闭此悬浮窗", role: .destructive) {
                            manager.closeSession(session.id)
                        }
                    }
                }

                Divider()

                Button("自动网格排列所有悬浮窗") {
                    manager.tileActivePiPWindows()
                }
                Button("切换全部鼠标穿透 (\(manager.shortcutLabel(.clickThrough)))") {
                    manager.toggleAllClickThrough()
                }
                Button("关闭所有悬浮窗", role: .destructive) {
                    manager.closeAllSessions()
                }
            }

            Divider()

            Button("显示主面板") {
                NSApp.activate(ignoringOtherApps: true)
                for window in NSApp.windows where !(window is PiPWindow) && !(window is RegionSelectionWindow) {
                    window.makeKeyAndOrderFront(nil)
                }
            }

            Button("退出 FloPiP") {
                NSApp.terminate(nil)
            }
        }
    }
}
