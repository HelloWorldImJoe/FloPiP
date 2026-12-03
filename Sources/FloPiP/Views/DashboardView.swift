import AppKit
import ScreenCaptureKit
import SwiftUI

struct DashboardView: View {
    @ObservedObject var manager = PiPManager.shared
    @ObservedObject var forwarder = InteractionForwarder.shared
    @State private var destination: DashboardDestination = .overview
    @State private var closeAllConfirmation = false
    @State private var profileToEdit: VNCConnectionConfig?
    @State private var showPermissionHelperSheet = false
    @State private var showShortcutSheet = false
    @State private var showStatusDetail = false
    @State private var confirmPermissionQuit = false

    private let sidebarWidth: CGFloat = 206

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                sidebar
                Divider()
                VStack(spacing: 0) {
                    pageHeader
                    Divider()
                    pageContent
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .background(DashboardPalette.canvas)
            }
            Divider()
            dashboardFooter
        }
        .frame(minWidth: 860, minHeight: 600)
        .sheet(isPresented: $showPermissionHelperSheet) {
            permissionHelperSheet
        }
        .sheet(isPresented: $showShortcutSheet, onDismiss: manager.cancelShortcutRecording) {
            shortcutSettingsSheet
        }
        .sheet(isPresented: $manager.isShowingVNCConnectSheet, onDismiss: {
            profileToEdit = nil
        }) {
            vncConnectSheet
        }
        .confirmationDialog("关闭所有悬浮窗？", isPresented: $closeAllConfirmation, titleVisibility: .visible) {
            Button("关闭全部", role: .destructive) { manager.closeAllSessions() }
        } message: {
            Text("这会关闭当前的 \(manager.sessions.count) 个悬浮窗，不会删除已保存的 VNC 主机。")
        }
        .task {
            _ = forwarder.checkAccessibilityPermission(promptIfNeeded: false)
            await manager.silentRefreshIfAuthorized()
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                AppBrandMark(size: 43)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("FloPiP").font(.system(size: 14, weight: .semibold))
                    Text("悬浮窗工作台").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 27)

            sidebarHeading("工作台")
            sidebarLink(.overview)
            sidebarLink(.sessions, count: manager.sessions.count)

            sidebarHeading("来源")
                .padding(.top, 22)
            sidebarLink(.vnc, count: manager.savedVNCProfiles.count)
            sidebarLink(.windows, count: manager.availableWindows.count)
            sidebarLink(.displays, count: manager.availableDisplays.count)

            Spacer(minLength: 20)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 20)
        .frame(width: sidebarWidth)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(DashboardPalette.sidebar)
    }

    private func sidebarHeading(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.bottom, 7)
            .accessibilityAddTraits(.isHeader)
    }

    private func sidebarLink(_ item: DashboardDestination, count: Int? = nil) -> some View {
        let selected = destination == item
        return Button {
            destination = item
        } label: {
            HStack(spacing: 9) {
                Image(systemName: item.icon)
                    .frame(width: 17)
                    .foregroundStyle(selected ? DashboardPalette.blue : Color.secondary)
                    .accessibilityHidden(true)
                Text(item.title)
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                Spacer(minLength: 4)
                if let count {
                    Text(count.formatted())
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 34)
            .background(selected ? DashboardPalette.blue.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.title)
        .accessibilityValue(count.map { "\($0) 项" } ?? "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var pageHeader: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text(destination.title)
                    .font(.system(size: 28, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(destination.subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if destination == .windows || destination == .displays {
                Button {
                    Task { await manager.refreshShareableContent(userInitiated: true) }
                } label: {
                    Label(manager.isRefreshingSources ? "正在刷新…" : "刷新", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .disabled(manager.isRefreshingSources)
            }
            if destination == .vnc {
                Button {
                    showVNCForm()
                } label: {
                    Label("连接 VNC", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
            } else {
                newWindowMenu
            }
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 20)
        .background(DashboardPalette.surface)
    }

    private var newWindowMenu: some View {
        Menu {
            Button("选择应用窗口", systemImage: "macwindow") { manager.presentSystemWindowPicker(windowOnly: true) }
            Button("框选实时区域", systemImage: "viewfinder") { manager.startInteractiveRegionCapture() }
            Divider()
            Button("截屏贴图", systemImage: "camera.viewfinder") { manager.startInteractiveScreenshotPin() }
            Button("剪贴板贴图", systemImage: "doc.on.clipboard") { manager.pinFromClipboard() }
            Divider()
            Button("连接 VNC", systemImage: "network") { showVNCForm() }
        } label: {
            Label("新建悬浮窗", systemImage: "plus")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(DashboardPalette.blue.opacity(0.11), in: RoundedRectangle(cornerRadius: 8))
    }

    private func showVNCForm(_ profile: VNCConnectionConfig? = nil) {
        profileToEdit = profile
        manager.isShowingVNCConnectSheet = true
    }

    @ViewBuilder private var pageContent: some View {
        switch destination {
        case .overview:
            VStack(spacing: 0) {
                captureActionsGrid.padding(.horizontal, 26).padding(.vertical, 20)
                Divider().padding(.horizontal, 26)
                activeSessionsPane
            }
        case .sessions:
            activeSessionsPane
        case .vnc:
            VStack(spacing: 0) {
                if !manager.savedVNCProfiles.isEmpty {
                    HStack(spacing: 8) {
                        Text("已保存主机").font(.headline)
                        Spacer()
                        Button("批量测试") { manager.testAllSavedVNCProfiles() }
                        Button("全部开启") { manager.launchAllSavedVNCProfiles() }
                    }
                    .padding(.horizontal, 26)
                    .padding(.vertical, 12)
                }
                if canRestoreVNC {
                    restoreButton
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 26)
                        .padding(.top, 12)
                }
                vncHostLibraryView
            }
        case .windows:
            localWindowsListView
        case .displays:
            localDisplaysListView
        }
    }

    // MARK: - VNC 连接

    private var vncConnectSheet: some View {
        VNCConnectionSheet(
            initial: profileToEdit ?? manager.lastDraftVNCConfig,
            profiles: manager.savedVNCProfiles,
            results: manager.vncProfileTestResults,
            restoreOnLaunch: $manager.autoRestoreVNCOnLaunch,
            onClose: { config in
                if let config { manager.updateDraftVNCConfig(config) }
                manager.isShowingVNCConnectSheet = false
            },
            onSave: { config in
                destination = .vnc
                return manager.saveVNCProfile(config)
            },
            onConnect: { config in
                manager.isShowingVNCConnectSheet = false
                destination = .vnc
                manager.launchDirectVNCPiP(config: config, saveToLibrary: true)
            },
            onOpenScreenSharing: { config in
                manager.isShowingVNCConnectSheet = false
                manager.openSystemScreenSharingAndPick(config: config)
            },
            onTest: { config in
                var saved = manager.saveVNCProfile(config)
                let result = await VNCStreamClient.testConnection(config: saved)
                if result.success, saved.alias.isEmpty,
                   let remoteName = result.remoteDesktopName, !remoteName.isEmpty {
                    saved.alias = remoteName
                    saved = manager.saveVNCProfile(saved)
                }
                manager.vncProfileTestResults[saved.id] = result
                return (saved, result)
            }
        )
    }

    // MARK: - 权限与诊断

    private var permissionHelperSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("权限与诊断", systemImage: "checkmark.shield")
                .font(.title3.bold())
                .accessibilityAddTraits(.isHeader)
            Text("按需开启权限。使用系统选择器共享指定窗口，或建立 VNC 连接，无需开启全局屏幕录制权限。")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            GroupBox {
                VStack(spacing: 12) {
                    permissionRow("屏幕录制", detail: "用于直接读取窗口列表、框选和尝试跨桌面恢复采集。",
                                  granted: manager.hasScreenRecordingPermission, openSettings: manager.openScreenRecordingSettings)
                    Divider()
                    permissionRow("辅助功能", detail: "用于转发本地窗口输入，以及在其他 App 前台时监听快捷键。",
                                  granted: forwarder.isAccessibilityTrusted, openSettings: forwarder.openAccessibilitySettings)
                }
                .padding(6)
            }

            if !manager.hasScreenRecordingPermission || !forwarder.isAccessibilityTrusted {
                Text(manager.hasScreenRecordingPermission
                     ? "授权后返回 FloPiP，状态会自动刷新。"
                     : "授权后返回 FloPiP，状态会自动刷新。若屏幕录制仍显示未授权，请退出后重新打开应用。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Button("重新检查", action: manager.refreshPermissionStatus)
                if !manager.hasScreenRecordingPermission {
                    Button("退出以重新打开…") { confirmPermissionQuit = true }
                }
                Spacer()
                Button("完成") { showPermissionHelperSheet = false }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 550)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            manager.refreshPermissionStatus()
        }
        .alert("退出 FloPiP？", isPresented: $confirmPermissionQuit) {
            Button("取消", role: .cancel) {}
            Button("退出", role: .destructive) { NSApp.terminate(nil) }
        } message: {
            Text("当前悬浮窗会关闭。请在应用退出后，从 Finder 或 Dock 重新打开。")
        }
    }

    private func permissionRow(_ name: String, detail: String, granted: Bool, openSettings: @escaping () -> Void) -> some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.headline)
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            if granted {
                Label {
                    Text("已授权")
                } icon: {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                }
                .font(.callout.weight(.medium))
                .fixedSize()
                .accessibilityLabel("\(name)已授权")
            } else {
                Button("去授权", action: openSettings)
                    .fixedSize()
                    .accessibilityLabel("去授权：\(name)")
                    .accessibilityHint("打开系统设置")
            }
        }
    }

    private var shortcutSettingsSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("快捷键", systemImage: "keyboard")
                .font(.title3.bold())
                .accessibilityAddTraits(.isHeader)
            Text("点击要修改的快捷键，然后按下新组合。关闭悬浮窗的快捷键只对当前选中的悬浮窗生效。")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            GroupBox {
                VStack(spacing: 9) {
                    ForEach(AppShortcut.allCases) { action in
                        HStack {
                            Text(action.title)
                            Spacer()
                            Button {
                                if manager.recordingShortcut == action {
                                    manager.cancelShortcutRecording()
                                } else {
                                    manager.beginShortcutRecording(action)
                                }
                            } label: {
                                Text(manager.recordingShortcut == action ? "按下新组合…" : manager.shortcutLabel(action))
                                    .monospaced()
                                    .frame(minWidth: 104)
                            }
                            .accessibilityLabel("\(action.title)：\(manager.shortcutLabel(action))，修改")
                        }
                    }
                }
                .padding(6)
            }
            if let error = manager.shortcutError {
                Label(error, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red)
            } else if manager.recordingShortcut != nil {
                Text("使用至少两个修饰键加字母或数字；按 Esc 取消。")
                    .foregroundStyle(.secondary)
            } else {
                Text("在其他应用前台使用全局快捷键，需要辅助功能权限。")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("恢复默认", action: manager.resetShortcuts)
                Spacer()
                Button("完成") { showShortcutSheet = false }
            }
        }
        .padding(22)
        .frame(width: 480)
    }

    // MARK: - 五大核心捕获、多 VNC 与截屏贴图入口卡片

    private var captureActionsGrid: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text("快速开始")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                ActionCardButton(title: "应用窗口", subtitle: "实时跟随选中的应用窗口", icon: "macwindow") {
                    manager.presentSystemWindowPicker(windowOnly: true)
                }
                ActionCardButton(title: "截屏贴图", subtitle: "截取窗口或区域并置顶", icon: "camera.viewfinder", shortcut: manager.shortcutLabel(.screenshot)) {
                    manager.startInteractiveScreenshotPin()
                }
                ActionCardButton(title: "实时区域", subtitle: "框选屏幕局部并实时更新", icon: "viewfinder", shortcut: manager.shortcutLabel(.liveRegion)) {
                    manager.startInteractiveRegionCapture()
                }
                ActionCardButton(title: "剪贴板贴图", subtitle: "将图片或文字变成悬浮贴图", icon: "doc.on.clipboard", shortcut: manager.shortcutLabel(.clipboard)) {
                    manager.pinFromClipboard()
                }
            }
        }
    }

    private var canRestoreVNC: Bool {
        !manager.lastSavedVNCSnapshots.isEmpty && !manager.sessions.contains(where: \.isVNCSession)
    }

    private var restoreButton: some View {
        Button {
            manager.restoreLastVNCSnapshots()
        } label: {
            Label("恢复上次的 \(manager.lastSavedVNCSnapshots.count) 个 VNC 悬浮窗", systemImage: "clock.arrow.circlepath")
        }
        .buttonStyle(.bordered)
        .help("恢复上次退出时的 VNC 会话及窗口位置")
    }

    private var activeSessionsPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(destination == .overview ? "活跃悬浮窗" : "当前会话")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Text(manager.sessions.count.formatted())
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                if !manager.sessions.isEmpty {
                    Button {
                        manager.tileActivePiPWindows()
                    } label: {
                        Label("网格排列", systemImage: "square.grid.2x2")
                    }
                    .disabled(manager.sessions.count < 2)

                    Menu {
                        Button(manager.sessions.contains(where: \.isClickThrough) ? "恢复全部点击" : "全部鼠标穿透") {
                            manager.toggleAllClickThrough()
                        }
                        Divider()
                        Button("关闭所有悬浮窗…", role: .destructive) { closeAllConfirmation = true }
                    } label: {
                        Label("批量管理", systemImage: "ellipsis.circle")
                    }
                    .fixedSize()
                }
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 13)

            if manager.sessions.isEmpty {
                VStack(spacing: 10) {
                    DashboardEmptyState(icon: "pip", title: "还没有活跃悬浮窗", message: "新建画中画、贴图或 VNC 连接后，会话会出现在这里。")
                    if canRestoreVNC { restoreButton }
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(manager.sessions, id: \.id) { session in
                            ActiveSessionRow(session: session) { manager.closeSession(session.id) }
                        }
                    }
                    .padding(.horizontal, 26)
                    .padding(.vertical, 6)
                }
            }
        }
    }

    private var vncHostLibraryView: some View {
        Group {
            if manager.savedVNCProfiles.isEmpty {
                DashboardEmptyState(icon: "server.rack", title: "还没有已保存的 VNC 主机", message: "使用右上角的「连接 VNC」添加主机。保存后可在这里重新连接或测试。")
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(manager.savedVNCProfiles) { profile in
                            VNCProfileRow(
                                profile: profile,
                                testResult: manager.vncProfileTestResults[profile.id],
                                isTesting: manager.testingVNCProfileIDs.contains(profile.id),
                                activeCount: manager.sessions.filter { $0.isVNCSession && $0.subtitle.contains("\(profile.host):\(profile.port)") }.count,
                                onConnect: {
                                    manager.launchDirectVNCPiP(config: profile, saveToLibrary: true)
                                },
                                onTest: {
                                    manager.testSavedVNCProfile(profile)
                                },
                                onEdit: {
                                    showVNCForm(profile)
                                },
                                onDelete: {
                                    manager.deleteVNCProfile(profile.id)
                                }
                            )
                        }
                    }
                    .padding(.horizontal, 26)
                    .padding(.vertical, 8)
                }
            }
        }
    }

    private var localWindowsListView: some View {
        Group {
            if manager.availableWindows.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "macwindow.badge.plus")
                        .font(.system(size: 28))
                        .foregroundColor(.blue)
                    Text("推荐使用上方「系统窗口选择器」免全局权限选窗")
                        .font(.system(size: 12, weight: .semibold))
                    Text("点击下方按钮可直接唤起 macOS 原生窗口选择器开启任意多个本地应用窗口画中画。")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)

                    Button("唤起系统窗口选择器") {
                        manager.presentSystemWindowPicker(windowOnly: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(manager.availableWindows, id: \.windowID) { window in
                    let isVNCApp = manager.isRemoteOrVNCWindow(window)
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                if isVNCApp {
                                    Text("远程/VNC")
                                        .font(.system(size: 9, weight: .bold))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.orange.opacity(0.2))
                                        .foregroundColor(.orange)
                                        .clipShape(Capsule())
                                }
                                Text(window.title?.isEmpty == false ? window.title! : (window.owningApplication?.applicationName ?? "未命名窗口"))
                                    .font(.system(size: 12, weight: .medium))
                                    .lineLimit(1)
                            }
                            Text("\(window.owningApplication?.applicationName ?? "应用") · \(Int(window.frame.width))×\(Int(window.frame.height))")
                                .font(.system(size: 10))
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Button("裁剪此窗口") { manager.startWindowRegionCapture(window) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        Button("开启画中画") {
                            Task { await manager.launchWindowPiP(window) }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(isVNCApp ? .orange : .blue)
                        .controlSize(.small)
                    }
                    .padding(.vertical, 6)
                    .listRowInsets(EdgeInsets(top: 0, leading: 26, bottom: 0, trailing: 26))
                }
                .listStyle(.plain)
            }
        }
    }

    @ViewBuilder private var localDisplaysListView: some View {
        if manager.availableDisplays.isEmpty {
            DashboardEmptyState(icon: "display", title: "未列出显示器", message: "点击「刷新」重新读取显示器；如有需要，请在「权限与诊断」中检查屏幕录制权限。")
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(manager.availableDisplays, id: \.displayID) { display in
                HStack {
                    Image(systemName: "display")
                        .font(.system(size: 18))
                        .foregroundColor(.blue)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("显示器 #\(display.displayID)")
                            .font(.system(size: 12, weight: .semibold))
                        Text("分辨率: \(display.width) × \(display.height)")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Button("全屏画中画") {
                        Task { await manager.launchDisplayPiP(display) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.vertical, 7)
                .listRowInsets(EdgeInsets(top: 0, leading: 26, bottom: 0, trailing: 26))
            }
            .listStyle(.plain)
        }
    }

    private var dashboardFooter: some View {
        HStack(spacing: 0) {
            footerUtilityMenu
                .padding(.horizontal, 14)
                .frame(width: sidebarWidth)
                .frame(maxHeight: .infinity)
                .background(DashboardPalette.sidebar)
            Divider()
            footerStatusBar
                .padding(.horizontal, 26)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DashboardPalette.surface)
        }
        .frame(height: 46)
    }

    private var footerUtilityMenu: some View {
        Menu {
            Button {
                showShortcutSheet = true
            } label: {
                Label("快捷键设置…", systemImage: "keyboard")
            }
            Button {
                manager.refreshPermissionStatus()
                showPermissionHelperSheet = true
            } label: {
                Label("权限与诊断…", systemImage: "checkmark.shield")
            }
            Divider()
            Toggle("保持源窗口渲染", isOn: $manager.keepsSourceRendering)
            Toggle("新建本地浮窗时移走源窗口（保活屏）", isOn: $manager.autoParksNewSourceWindows)
            Toggle("悬停放大预览", isOn: $manager.hoverPreviewEnabled)
            Toggle("窗口右上角一键悬浮", isOn: $manager.windowCornerTriggerEnabled)
            FloatLayoutMenu(manager: manager)
        } label: {
            HStack(spacing: 9) {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 15))
                    .frame(width: 17)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("更多").font(.system(size: 13, weight: .medium))
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 8)
            .frame(height: 32)
            .background(DashboardPalette.surface.opacity(0.58), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .accessibilityLabel("更多操作")
        .fixedSize()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var footerMessage: String {
        manager.isRefreshingSources ? "正在刷新窗口与显示器…" : manager.statusMessage
    }

    private var footerStatusBar: some View {
        HStack(spacing: 16) {
            Button {
                showStatusDetail.toggle()
            } label: {
                HStack(spacing: 8) {
                    if manager.isRefreshingSources {
                        ProgressView().controlSize(.small)
                            .accessibilityHidden(true)
                    } else {
                        Image(systemName: "info.circle")
                            .foregroundStyle(DashboardPalette.blue)
                            .accessibilityHidden(true)
                    }
                    Text(footerMessage)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(minHeight: 30)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help(footerMessage)
            .accessibilityLabel("查看工作台状态：\(footerMessage)")
            .popover(isPresented: $showStatusDetail, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("工作台状态")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    Text(footerMessage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(16)
                .frame(width: 300, alignment: .leading)
            }

            Spacer(minLength: 0)

            Button {
                destination = .sessions
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "pip")
                        .accessibilityHidden(true)
                    Text("活跃悬浮窗")
                    Text(manager.sessions.count.formatted())
                        .monospacedDigit()
                        .fontWeight(.semibold)
                }
                .padding(.horizontal, 10)
                .frame(height: 29)
                .background(DashboardPalette.canvas, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.borderless)
            .fixedSize()
            .help("显示活跃悬浮窗")
            .accessibilityLabel("显示活跃悬浮窗：\(manager.sessions.count) 个")
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }
}

private enum DashboardDestination: Hashable {
    case overview, sessions, vnc, windows, displays

    var title: String {
        switch self {
        case .overview: "概览"
        case .sessions: "活跃悬浮窗"
        case .vnc: "VNC 主机"
        case .windows: "本地窗口"
        case .displays: "显示器"
        }
    }

    var icon: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .sessions: "pip"
        case .vnc: "server.rack"
        case .windows: "macwindow"
        case .displays: "display"
        }
    }

    var subtitle: String {
        switch self {
        case .overview: "把窗口、屏幕区域和贴图留在手边。"
        case .sessions: "管理正在运行的画中画、贴图和 VNC 会话。"
        case .vnc: "连接远程桌面，或管理已保存的主机。"
        case .windows: "选择一个正在运行的应用窗口并悬浮显示。"
        case .displays: "将一台显示器的完整画面放进悬浮窗。"
        }
    }
}

private struct DashboardEmptyState: View {
    let icon: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 23, weight: .medium))
                .foregroundStyle(DashboardPalette.blue)
                .frame(width: 52, height: 52)
                .background(DashboardPalette.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 15))
                .accessibilityHidden(true)
            Text(title).font(.headline)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }
}

private struct VNCProfileRow: View {
    let profile: VNCConnectionConfig
    let testResult: VNCConnectionTestResult?
    let isTesting: Bool
    let activeCount: Int
    let onConnect: () -> Void
    let onTest: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.orange)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(profile.title)
                            .font(.system(size: 12.5, weight: .semibold))
                            .lineLimit(1)

                        if activeCount > 0 {
                            Text("运行中 ×\(activeCount)")
                                .font(.system(size: 9, weight: .bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Color.green.opacity(0.2))
                                .foregroundColor(.green)
                                .clipShape(Capsule())
                        }
                    }

                    Text("\(profile.authMode.rawValue) \(profile.authMode == .registeredUser ? "· 用户: \(profile.username)" : "")")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }

                Spacer()

                Button {
                    onTest()
                } label: {
                    if isTesting {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("测试连通")
                    }
                }
                .controlSize(.small)
                .disabled(isTesting)

                Button("开启画中画") {
                    onConnect()
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.small)

                Button {
                    onEdit()
                } label: {
                    Image(systemName: "pencil")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("编辑 \(profile.title)")
                .help("编辑此 VNC 主机配置")

                Button {
                    onDelete()
                } label: {
                    Image(systemName: "trash")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("删除 \(profile.title)")
                .help("删除此 VNC 主机配置")
            }

            if let res = testResult {
                HStack(spacing: 5) {
                    Image(systemName: res.success ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .font(.system(size: 11))
                        .foregroundColor(res.success ? .green : .red)
                    Text(res.summary)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(res.success ? .green : .red)
                        .lineLimit(1)
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(NSColor.controlBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(activeCount > 0 ? Color.orange.opacity(0.6) : Color.primary.opacity(0.08), lineWidth: 1)
                )
        )
    }
}

private struct ActionCardButton: View {
    let title: String
    let subtitle: String
    let icon: String
    var shortcut: String? = nil
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(DashboardPalette.blue)
                    .frame(width: 39, height: 39)
                    .background(DashboardPalette.blue.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 13, weight: .semibold))
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if let shortcut {
                    Text(shortcut).font(.caption.monospaced()).foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 3)
                        .background(DashboardPalette.canvas, in: RoundedRectangle(cornerRadius: 4))
                        .accessibilityHidden(true)
                }
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 65)
            .background(DashboardPalette.surface, in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(hovering ? DashboardPalette.blue.opacity(0.52) : Color.primary.opacity(0.095))
                    .allowsHitTesting(false)
            }
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(title)
        .accessibilityHint(subtitle)
    }
}

private struct ActiveSessionRow: View {
    @ObservedObject var session: CaptureSessionModel
    let onClose: () -> Void

    private var kind: (title: String, icon: String, tint: Color) {
        if session.isVNCSession { return ("VNC", "network", .orange) }
        if session.isStaticScreenshot { return ("贴图", "photo", .purple) }
        return ("实时", "pip", .accentColor)
    }

    var body: some View {
        HStack(spacing: 11) {
            let kind = kind
            Image(systemName: kind.icon)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(kind.tint)
                .frame(width: 36, height: 36)
                .background(kind.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(session.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Text("\(kind.title) · \(session.isPaused ? "画面已暂停" : session.statusText)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .help(session.title)
            Spacer(minLength: 8)
            if !session.isStaticScreenshot {
                Toggle("互动", isOn: $session.isInteractiveMode)
                    .toggleStyle(.button)
                    .help("与源窗口或远程桌面互动")
            }
            Toggle("穿透", isOn: $session.isClickThrough)
                .toggleStyle(.button)
                .help("让鼠标点击穿过悬浮窗")
            Menu {
                if !session.isStaticScreenshot {
                    Button(session.isPaused ? "恢复画面更新" : "暂停画面更新") { session.isPaused.toggle() }
                    Button("定格为贴图") { session.freezeCurrentFrameAsPin() }
                    Divider()
                }
                Button("OCR 取词并复制") { session.recognizeTextWithOCR() }
                Button("复制图片") { session.copyCurrentFrameToClipboard() }
                Button("保存为 PNG…") { session.saveCurrentFrameAsPNG() }
                Divider()
                Toggle("全屏之上置顶", isOn: $session.floatAboveFullScreen)
                Button("关闭悬浮窗", role: .destructive, action: onClose)
            } label: {
                Label("更多操作", systemImage: "ellipsis.circle")
                    .labelStyle(.iconOnly)
            }
            .fixedSize()
            .help("更多会话操作")
        }
        .padding(12)
        .controlSize(.small)
        .background(DashboardPalette.surface, in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.primary.opacity(0.10))
                .allowsHitTesting(false)
        }
    }
}
