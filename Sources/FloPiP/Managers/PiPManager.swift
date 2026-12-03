import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit
import SwiftUI

enum PickerIntent {
    case livePiP
    case screenshotPin
    case liveRegionCrop
}

@MainActor
final class PiPManager: NSObject, ObservableObject {
    static let shared = PiPManager()

    @Published var sessions: [CaptureSessionModel] = []
    @Published var availableWindows: [SCWindow] = []
    @Published var availableDisplays: [SCDisplay] = []
    @Published var hasScreenRecordingPermission: Bool = CGPreflightScreenCaptureAccess()
    @Published var statusMessage: String = "准备就绪：所有 VNC 主机记录与会话状态均自动持久化保存"
    @Published var isRefreshingSources: Bool = false
    @Published var isShowingVNCConnectSheet: Bool = false
    @Published private(set) var shortcutOverrides: [String: AppKeyChord] = [:]
    @Published private(set) var recordingShortcut: AppShortcut?
    @Published private(set) var shortcutError: String?
    private static let shortcutsKey = "OpenFloatMac.Shortcuts.v1"

    private static let keepRenderingKey = "OpenFloatMac.KeepSourceRendering"
    @Published var keepsSourceRendering = UserDefaults.standard.object(forKey: PiPManager.keepRenderingKey) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(keepsSourceRendering, forKey: Self.keepRenderingKey)
            for session in sessions { session.keepsSourceRendering = keepsSourceRendering }
        }
    }

    private static let autoParkKey = "OpenFloatMac.AutoParkSourceWindows"
    @Published var autoParksNewSourceWindows = UserDefaults.standard.bool(forKey: PiPManager.autoParkKey) {
        didSet { UserDefaults.standard.set(autoParksNewSourceWindows, forKey: Self.autoParkKey) }
    }

    // MARK: - 多 VNC 主机库、上次输入草稿与会话恢复状态（双重持久化：Application Support JSON 文件 + UserDefaults）
    @Published var savedVNCProfiles: [VNCConnectionConfig] = []
    @Published var lastDraftVNCConfig: VNCConnectionConfig = VNCConnectionConfig(host: "127.0.0.1", port: 5900)
    @Published var lastSavedVNCSnapshots: [SavedVNCSessionSnapshot] = []
    @Published var autoRestoreVNCOnLaunch: Bool = false {
        didSet {
            persistVNCStoreToDisk()
        }
    }
    @Published var vncProfileTestResults: [UUID: VNCConnectionTestResult] = [:]
    @Published var testingVNCProfileIDs: Set<UUID> = []

    private let vncProfilesStorageKey = "OpenFloatMac.SavedVNCProfiles.v2"
    private let pipSizeStore = PiPSizeStore()
    private var pipWindows: [UUID: PiPWindow] = [:]
    private var vncSessionConfigs: [UUID: VNCConnectionConfig] = [:]
    private var regionSelectorWindow: RegionSelectionWindow?
    @Published var hoverPreviewEnabled = UserDefaults.standard.object(forKey: "OpenFloatMac.HoverPreview") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(hoverPreviewEnabled, forKey: "OpenFloatMac.HoverPreview")
            for window in pipWindows.values { window.hoverPreviewEnabled = hoverPreviewEnabled }
        }
    }
    private static let cornerTriggerKey = "OpenFloatMac.WindowCornerTrigger"
    @Published var windowCornerTriggerEnabled = UserDefaults.standard.bool(forKey: PiPManager.cornerTriggerKey) {
        didSet {
            UserDefaults.standard.set(windowCornerTriggerEnabled, forKey: Self.cornerTriggerKey)
            windowCornerTrigger.setEnabled(windowCornerTriggerEnabled)
        }
    }
    private lazy var windowCornerTrigger = WindowCornerTrigger { [weak self] id, pid in
        self?.floatWindowFromCorner(id: id, pid: pid)
    }
    private var isOpeningCornerWindow = false
    @Published private(set) var layouts: [FloatLayout] = FloatLayoutStore.load()
    @Published private(set) var pendingLayoutEntries: [FloatLayout.Entry] = []
    @Published private(set) var isRestoringLayout = false
    private var restoredFloatIDs: [UUID: UUID] = [:]
    private var layoutSources: [UUID: FloatLayout.Source] = [:]
    private var lastExternalPID: pid_t?
    private var temporaryHideKey: UInt16?
    private var temporarilyHiddenIDs: Set<UUID> = []
    private var temporaryHideTimer: Timer?
    private var globalReleaseMonitor: Any?
    private var localKeyMonitor: Any?
    private var globalKeyMonitor: Any?
    private var consumedClosePress = false
    private var hasPerformedLaunchRestore = false

    private var cachedAuthorizedDisplayFilter: SCContentFilter?
    private var cachedAuthorizedDisplaySize: CGSize = NSScreen.main?.frame.size ?? CGSize(width: 1440, height: 900)
    private var currentPickerIntent: PickerIntent = .livePiP

    override private init() {
        super.init()
        if let data = UserDefaults.standard.data(forKey: Self.shortcutsKey) {
            shortcutOverrides = (try? JSONDecoder().decode([String: AppKeyChord].self, from: data)) ?? [:]
        }
        loadVNCStoreFromDisk()
        setupContentSharingPicker()
        setupKeyboardShortcuts()
        lastExternalPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(frontAppChanged(_:)), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(displayLayoutChanged(_:)), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        if windowCornerTriggerEnabled { windowCornerTrigger.setEnabled(true) }
    }

    // MARK: - 1. 可靠的磁盘 JSON + UserDefaults 双重持久化机制（确保关闭程序或重编译后 VNC 记录 100% 保留）

    /// 获取 ~/Library/Application Support/OpenFloatMac/vnc_storage.json 路径
    private func vncStorageFileURL() -> URL {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let folder = appSupport.appendingPathComponent("OpenFloatMac", isDirectory: true)
        if !fm.fileExists(atPath: folder.path) {
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        return folder.appendingPathComponent("vnc_storage.json")
    }

    private func loadVNCStoreFromDisk() {
        let fileURL = vncStorageFileURL()
        let decoder = JSONDecoder()

        // 1. 优先从 ~/Library/Application Support/OpenFloatMac/vnc_storage.json 读取（不受重编译或缓存清理影响）
        if let data = try? Data(contentsOf: fileURL),
           let store = try? decoder.decode(VNCPersistentStoreData.self, from: data) {
            self.savedVNCProfiles = store.profiles
            if let draft = store.lastDraft {
                self.lastDraftVNCConfig = draft
            } else if let first = store.profiles.first {
                self.lastDraftVNCConfig = first
            }
            self.lastSavedVNCSnapshots = store.activeSnapshots
            self.autoRestoreVNCOnLaunch = store.autoRestoreOnLaunch
            return
        }

        // 2. 兼容读取旧版 UserDefaults 数据并自动迁移到磁盘文件
        if let data = UserDefaults.standard.data(forKey: vncProfilesStorageKey),
           let store = try? decoder.decode(VNCPersistentStoreData.self, from: data) {
            self.savedVNCProfiles = store.profiles
            if let draft = store.lastDraft {
                self.lastDraftVNCConfig = draft
            } else if let first = store.profiles.first {
                self.lastDraftVNCConfig = first
            }
            self.lastSavedVNCSnapshots = store.activeSnapshots
            self.autoRestoreVNCOnLaunch = store.autoRestoreOnLaunch
            persistVNCStoreToDisk()
            return
        }

        if let legacyData = UserDefaults.standard.data(forKey: "OpenFloatMac.SavedVNCProfiles.v1"),
           let legacyProfiles = try? decoder.decode([VNCConnectionConfig].self, from: legacyData) {
            self.savedVNCProfiles = legacyProfiles
            if let first = legacyProfiles.first {
                self.lastDraftVNCConfig = first
            }
            persistVNCStoreToDisk()
        }
    }

    /// 原子写入磁盘文件并同步刷新 UserDefaults
    func persistVNCStoreToDisk() {
        let store = VNCPersistentStoreData(
            profiles: savedVNCProfiles,
            lastDraft: lastDraftVNCConfig,
            activeSnapshots: lastSavedVNCSnapshots,
            autoRestoreOnLaunch: autoRestoreVNCOnLaunch
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(store) else { return }

        // 写入 ~/Library/Application Support/OpenFloatMac/vnc_storage.json
        let fileURL = vncStorageFileURL()
        try? data.write(to: fileURL, options: Data.WritingOptions.atomic)

        // 同步备份到 UserDefaults
        UserDefaults.standard.set(data, forKey: vncProfilesStorageKey)
        UserDefaults.standard.synchronize()
    }

    /// 实时更新用户当前在表单中编辑的草稿配置（保证就算没点保存直接关掉窗口，下次打开也在）
    func updateDraftVNCConfig(_ draft: VNCConnectionConfig) {
        self.lastDraftVNCConfig = draft
        persistVNCStoreToDisk()
    }

    /// 记录当前正在运行的所有 VNC 悬浮窗位置、尺寸与帧率快照（用于退出程序后下次恢复）
    func captureActiveVNCSnapshots() {
        var snapshots: [SavedVNCSessionSnapshot] = []
        for session in sessions where session.isVNCSession {
            guard let cfg = vncSessionConfigs[session.id],
                  let win = pipWindows[session.id] else { continue }
            let frame = win.persistentFrame
            snapshots.append(
                SavedVNCSessionSnapshot(
                    config: cfg,
                    windowX: frame.origin.x,
                    windowY: frame.origin.y,
                    windowWidth: frame.size.width,
                    windowHeight: frame.size.height,
                    fps: session.fps,
                    opacity: session.opacity,
                    floatAboveFullScreen: session.floatAboveFullScreen
                )
            )
        }
        self.lastSavedVNCSnapshots = snapshots
        persistVNCStoreToDisk()
    }

    /// 在应用准备退出时调用：保存所有当前打开的 VNC 窗口快照与主机列表
    func handleApplicationWillTerminate() {
        SourceWindowParking.shared.restoreAll()
        if sessions.contains(where: \.isVNCSession) {
            captureActiveVNCSnapshots()
        } else {
            persistVNCStoreToDisk()
        }
    }

    /// 一键恢复上次关闭程序前正在运行的 VNC 悬浮窗（含窗口位置、大小、FPS 与透明度）
    func restoreLastVNCSnapshots() {
        guard !lastSavedVNCSnapshots.isEmpty else {
            statusMessage = "没有找到上次未关闭的 VNC 会话快照"
            return
        }
        let snapshotsToRestore = lastSavedVNCSnapshots
        Task {
            for snap in snapshotsToRestore {
                await launchVNCSessionWithSnapshot(snap)
            }
            statusMessage = "已恢复上次关闭前的 \(snapshotsToRestore.count) 个 VNC 悬浮窗！"
        }
    }

    private func launchVNCSessionWithSnapshot(_ snap: SavedVNCSessionSnapshot) async {
        let session = CaptureSessionModel(descriptor: .vnc(snap.config))
        session.fps = snap.fps
        session.opacity = snap.opacity
        session.floatAboveFullScreen = snap.floatAboveFullScreen

        let pipWindow = PiPWindow(session: session)
        pipWindow.hoverPreviewEnabled = hoverPreviewEnabled
        let key = vncWindowSizeKey(snap.config)
        let snapshotSize = NSSize(width: snap.windowWidth, height: snap.windowHeight)
        let snapshotFrame = NSRect(origin: NSPoint(x: snap.windowX, y: snap.windowY), size: snapshotSize)
        let screen = NSScreen.screens.first { $0.visibleFrame.contains(snapshotFrame.origin) } ?? NSScreen.main
        let size = pipSizeStore.size(for: key) ?? (PiPSizeStore.isValid(snapshotSize) ? snapshotSize : pipWindow.frame.size)
        var savedFrame = snapshotFrame
        savedFrame.size = size
        if let visibleFrame = screen?.visibleFrame {
            savedFrame.size = PiPSizeStore.fittedSize(size, minimum: pipWindow.minSize, available: visibleFrame.size)
            savedFrame = frameWithinScreen(savedFrame, visibleFrame: visibleFrame)
        }
        pipWindow.setFrame(savedFrame, display: true)
        rememberUserResizes(of: pipWindow, key: key)

        session.onCloseRequested = { [weak self, weak session] in
            guard let self = self, let session = session else { return }
            self.closeSession(session.id)
        }
        session.onFreezeFrameToPinRequested = { [weak self, weak session] (frozenImage: NSImage) in
            guard let self = self else { return }
            let baseTitle = session?.title ?? "VNC"
            Task { @MainActor in
                await self.launchSession(with: .staticImage(frozenImage, title: "定格 · \(baseTitle)"))
            }
        }

        sessions.append(session)
        pipWindows[session.id] = pipWindow
        vncSessionConfigs[session.id] = snap.config
        layoutSources[session.id] = .vnc(profileID: snap.config.id)
        orderNewFloat(pipWindow)

        await session.startCapture()
    }

    /// 保存或更新一台 VNC 主机配置到多主机库（并同时设为最近使用的默认记录）
    @discardableResult
    func saveVNCProfile(_ config: VNCConnectionConfig) -> VNCConnectionConfig {
        var clean = config
        clean.host = config.host.trimmingCharacters(in: .whitespacesAndNewlines)
        clean.alias = config.alias.trimmingCharacters(in: .whitespacesAndNewlines)
        clean.username = config.username.trimmingCharacters(in: .whitespacesAndNewlines)
        clean.lastUpdated = Date()

        guard !clean.host.isEmpty else { return clean }

        if let existingIdx = savedVNCProfiles.firstIndex(where: {
            $0.id == clean.id || ($0.host.lowercased() == clean.host.lowercased() && $0.port == clean.port && $0.username == clean.username && $0.authMode == clean.authMode)
        }) {
            clean.id = savedVNCProfiles[existingIdx].id
            savedVNCProfiles[existingIdx] = clean
        } else {
            savedVNCProfiles.insert(clean, at: 0)
        }

        self.lastDraftVNCConfig = clean
        persistVNCStoreToDisk()
        statusMessage = "已永久保存 VNC 主机记录：\(clean.title)（共 \(savedVNCProfiles.count) 条记录）"
        return clean
    }

    func deleteVNCProfile(_ id: UUID) {
        savedVNCProfiles.removeAll { $0.id == id }
        vncProfileTestResults.removeValue(forKey: id)
        if lastDraftVNCConfig.id == id, let first = savedVNCProfiles.first {
            lastDraftVNCConfig = first
        }
        persistVNCStoreToDisk()
        statusMessage = "已删除 VNC 主机记录（剩余 \(savedVNCProfiles.count) 台）"
    }

    func testSavedVNCProfile(_ profile: VNCConnectionConfig) {
        testingVNCProfileIDs.insert(profile.id)
        Task {
            let result = await VNCStreamClient.testConnection(config: profile)
            self.vncProfileTestResults[profile.id] = result
            self.testingVNCProfileIDs.remove(profile.id)
            self.statusMessage = "\(profile.title): \(result.summary)"
        }
    }

    func testAllSavedVNCProfiles() {
        guard !savedVNCProfiles.isEmpty else {
            statusMessage = "VNC 主机库为空，请先添加至少一台 VNC 主机"
            return
        }
        statusMessage = "正在并发测试 \(savedVNCProfiles.count) 台 VNC 主机的连通性与登录认证..."
        for profile in savedVNCProfiles {
            testSavedVNCProfile(profile)
        }
    }

    func launchDirectVNCPiP(config: VNCConnectionConfig, saveToLibrary: Bool = true) {
        let trimmedHost = config.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            statusMessage = "请输入有效的 VNC 主机 IP 或域名"
            return
        }
        let profile = saveToLibrary ? saveVNCProfile(config) : config
        Task {
            await launchSession(with: .vnc(profile))
            captureActiveVNCSnapshots()
        }
    }

    func launchAllSavedVNCProfiles() {
        guard !savedVNCProfiles.isEmpty else {
            statusMessage = "VNC 主机库为空，请先添加 VNC 主机"
            return
        }
        Task {
            let profiles = savedVNCProfiles
            let hasRememberedSize = profiles.contains { pipSizeStore.size(for: vncWindowSizeKey($0)) != nil }
            for profile in profiles {
                await launchSession(with: .vnc(profile))
            }
            // Automatic tiling changes window sizes. Keep saved sizes when reopening a batch.
            if !hasRememberedSize { tileActivePiPWindows() }
            captureActiveVNCSnapshots()
            statusMessage = "已同时开启 \(profiles.count) 台 VNC 远程桌面画中画"
        }
    }

    func tileActivePiPWindows() {
        guard !sessions.isEmpty else { return }
        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let count = sessions.count
        let margin: CGFloat = 16
        let spacing: CGFloat = 14

        let columns = count <= 3 ? 1 : 2
        let rows = Int(ceil(Double(count) / Double(columns)))

        let maxColumnWidth: CGFloat = columns == 1 ? 420 : 360
        let availableHeight = screenFrame.height - margin * 2 - CGFloat(max(rows - 1, 0)) * spacing
        let cellHeight = min(max(floor(availableHeight / CGFloat(max(rows, 1))), 160), 320)

        for (index, session) in sessions.enumerated() {
            guard let win = pipWindows[session.id] else { continue }
            win.dismissPreview()
            let col = index / rows
            let row = index % rows

            let ratio = max(session.aspectRatio.width / max(session.aspectRatio.height, 1), 1.2)
            let cellWidth = min(max(round(cellHeight * ratio), 240), maxColumnWidth)

            let x = screenFrame.maxX - margin - CGFloat(col + 1) * cellWidth - CGFloat(col) * spacing
            let y = screenFrame.maxY - margin - CGFloat(row + 1) * cellHeight - CGFloat(row) * spacing

            let targetRect = NSRect(x: max(x, screenFrame.minX + margin), y: max(y, screenFrame.minY + margin), width: cellWidth, height: cellHeight)
            win.setFrame(targetRect, display: true, animate: true)
        }
        captureActiveVNCSnapshots()
        statusMessage = "已将 \(count) 个悬浮窗自动网格对齐排列"
    }

    func openSystemScreenSharingAndPick(config: VNCConnectionConfig) {
        let trimmedHost = config.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            statusMessage = "请输入有效的 VNC 主机 IP 或域名"
            return
        }
        _ = saveVNCProfile(config)
        var urlString = "vnc://"
        let user = config.username.trimmingCharacters(in: .whitespacesAndNewlines)
        if !user.isEmpty {
            let encodedUser = user.addingPercentEncoding(withAllowedCharacters: .urlUserAllowed) ?? user
            urlString += "\(encodedUser)@"
        }
        urlString += "\(trimmedHost):\(config.port)"

        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
            statusMessage = "已唤起 macOS 系统「屏幕共享」连接 \(trimmedHost):\(config.port)，连接成功后可在选择器中点选该窗口转为画中画"
            Task {
                try? await Task.sleep(nanoseconds: 1_800_000_000)
                self.presentSystemWindowPicker()
            }
        }
    }

    func isRemoteOrVNCWindow(_ window: SCWindow) -> Bool {
        let appName = (window.owningApplication?.applicationName ?? "").lowercased()
        let bundleID = (window.owningApplication?.bundleIdentifier ?? "").lowercased()
        let title = (window.title ?? "").lowercased()
        let keywords = [
            "screen sharing", "屏幕共享", "vnc", "realvnc", "tigervnc", "turbovnc",
            "chicken", "jump desktop", "royal tsx", "remotedesktop", "remote desktop",
            "microsoft remote desktop", "windows app", "parallels", "vmware", "utm",
            "rustdesk", "anydesk", "teamviewer", "parsec", "moonlight", "sunshine"
        ]
        return keywords.contains { kw in
            appName.contains(kw) || bundleID.contains(kw) || title.contains(kw)
        }
    }

    // MARK: - 2. 零权限弹窗的「截屏悬浮贴图 (⌘⇧S)」与「剪贴板贴图 (⌘⇧V)」

    func startInteractiveScreenshotPin() {
        Task {
            if let displayFilter = cachedAuthorizedDisplayFilter {
                presentRegionOverlayForScreenshot(using: displayFilter, displaySize: cachedAuthorizedDisplaySize)
                return
            }

            if CGPreflightScreenCaptureAccess() {
                if let (filter, size) = await fetchPrimaryDisplayFilterSilently() {
                    self.cachedAuthorizedDisplayFilter = filter
                    self.cachedAuthorizedDisplaySize = size
                    presentRegionOverlayForScreenshot(using: filter, displaySize: size)
                    return
                }
            }

            currentPickerIntent = .screenshotPin
            let picker = SCContentSharingPicker.shared
            var config = SCContentSharingPickerConfiguration()
            config.allowedPickerModes = [.singleWindow, .singleDisplay]
            picker.defaultConfiguration = config
            picker.isActive = true
            picker.present()
            statusMessage = "免权限截屏模式：点击任意窗口直接生成悬浮贴图；或点击「整个屏幕」进入自由区域框选"
        }
    }

    private func presentRegionOverlayForScreenshot(using displayFilter: SCContentFilter, displaySize: CGSize) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let selector = RegionSelectionWindow(screen: screen)
        selector.onRegionSelected = { [weak self] cropRect, _ in
            Task { @MainActor in
                guard let self = self else { return }
                self.regionSelectorWindow = nil
                self.statusMessage = "正在生成高清截屏悬浮贴图..."
                if let image = await ScreenshotPinService.shared.captureSingleFrame(
                    filter: displayFilter,
                    cropRect: cropRect,
                    baseSize: displaySize
                ) {
                    let pinIndex = self.sessions.filter(\.isStaticScreenshot).count + 1
                    await self.launchSession(with: .staticImage(image, title: "截屏贴图 #\(pinIndex)"))
                } else {
                    self.statusMessage = "截屏抽帧未完成，请重试"
                }
            }
        }
        selector.onCancelled = { [weak self] in
            Task { @MainActor in
                self?.statusMessage = "已取消截屏框选"
                self?.regionSelectorWindow = nil
            }
        }
        self.regionSelectorWindow = selector
        selector.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        statusMessage = "拖拽鼠标框选需要悬浮贴图的区域（按 ESC 取消）..."
    }

    func pinFromClipboard() {
        guard let item = ScreenshotPinService.shared.imageFromClipboard() else {
            statusMessage = "剪贴板中未找到可悬浮的图片或文本（可先复制图片/文字，或使用「截屏贴图」）"
            return
        }
        Task {
            await self.launchSession(with: .staticImage(item.image, title: item.title))
        }
    }

    // MARK: - 3. macOS 原生 SCContentSharingPicker & 启动检查

    private func setupContentSharingPicker() {
        let picker = SCContentSharingPicker.shared
        picker.add(self)
        var config = SCContentSharingPickerConfiguration()
        config.allowedPickerModes = [.singleWindow, .multipleWindows, .singleApplication, .singleDisplay]
        picker.defaultConfiguration = config
    }

    func presentSystemWindowPicker(windowOnly: Bool = false) {
        currentPickerIntent = .livePiP
        let picker = SCContentSharingPicker.shared
        var config = SCContentSharingPickerConfiguration()
        config.allowedPickerModes = windowOnly ? [.singleWindow] : [.singleWindow, .multipleWindows, .singleApplication, .singleDisplay]
        picker.defaultConfiguration = config
        picker.isActive = true
        picker.present()
        statusMessage = "已唤起 macOS 原生窗口选择器 (SCContentSharingPicker)..."
    }

    func silentRefreshIfAuthorized() async {
        // 若用户开启了「启动时自动恢复上次未关闭的 VNC 悬浮窗」，在首次启动时自动恢复
        if !hasPerformedLaunchRestore {
            hasPerformedLaunchRestore = true
            if autoRestoreVNCOnLaunch && !lastSavedVNCSnapshots.isEmpty {
                restoreLastVNCSnapshots()
            }
        }

        hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()
        guard hasScreenRecordingPermission else {
            return
        }
        await refreshShareableContent(userInitiated: false)
    }

    private func fetchPrimaryDisplayFilterSilently() async -> (SCContentFilter, CGSize)? {
        guard CGPreflightScreenCaptureAccess() else { return nil }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let screen = NSScreen.main ?? NSScreen.screens.first
            let screenID = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            let parking = SourceWindowParking.shared.displayIDs
            let displays = content.displays.filter { !parking.contains($0.displayID) }
            guard let display = displays.first(where: { $0.displayID == screenID }) ?? displays.first else {
                return nil
            }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let size = CGSize(width: CGFloat(display.width), height: CGFloat(display.height))
            return (filter, size)
        } catch {
            return nil
        }
    }

    func refreshPermissionStatus() {
        hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()
        if !hasScreenRecordingPermission {
            availableWindows = []
            availableDisplays = []
        }
        _ = InteractionForwarder.shared.checkAccessibilityPermission()
    }

    func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - 4. 实时区域画中画 (⌘⇧R)

    func startInteractiveRegionCapture() {
        Task {
            if let displayFilter = cachedAuthorizedDisplayFilter {
                presentRegionOverlayForLivePiP(using: displayFilter, displaySize: cachedAuthorizedDisplaySize)
                return
            }

            if CGPreflightScreenCaptureAccess() {
                if let (filter, size) = await fetchPrimaryDisplayFilterSilently() {
                    self.cachedAuthorizedDisplayFilter = filter
                    self.cachedAuthorizedDisplaySize = size
                    presentRegionOverlayForLivePiP(using: filter, displaySize: size)
                    return
                }
            }

            currentPickerIntent = .liveRegionCrop
            let picker = SCContentSharingPicker.shared
            var config = SCContentSharingPickerConfiguration()
            config.allowedPickerModes = [.singleDisplay, .singleWindow]
            picker.defaultConfiguration = config
            picker.isActive = true
            picker.present()
            statusMessage = "请点击屏幕完成单次免权限授权，随后即可自由拖拽框选实时画中画区域..."
        }
    }

    private func presentRegionOverlayForLivePiP(using displayFilter: SCContentFilter, displaySize: CGSize) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let selector = RegionSelectionWindow(screen: screen)
        selector.onRegionSelected = { [weak self] cropRect, _ in
            Task { @MainActor in
                guard let self = self else { return }
                self.regionSelectorWindow = nil
                await self.launchSession(
                    with: .pickerFilter(
                        displayFilter,
                        contentSize: cropRect.size,
                        title: "区域画中画 (\(Int(cropRect.width))×\(Int(cropRect.height)))",
                        cropRect: cropRect
                    )
                )
            }
        }
        selector.onCancelled = { [weak self] in
            Task { @MainActor in
                self?.statusMessage = "已取消实时区域框选"
                self?.regionSelectorWindow = nil
            }
        }
        self.regionSelectorWindow = selector
        selector.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        statusMessage = "请拖拽鼠标框选需要开启实时视频画中画的屏幕区域..."
    }

    // MARK: - 5. 刷新窗口与屏幕列表

    func refreshShareableContent(userInitiated: Bool = true) async {
        hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()

        if !hasScreenRecordingPermission {
            if userInitiated {
                statusMessage = "当前处于「免全局录屏权限模式」：请直接使用 VNC 主机库或上方功能卡片（零权限弹窗）！"
            }
            return
        }

        isRefreshingSources = true
        defer { isRefreshingSources = false }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            let currentPID = ProcessInfo.processInfo.processIdentifier

            self.hasScreenRecordingPermission = true
            let parking = SourceWindowParking.shared.displayIDs
            self.availableDisplays = content.displays.filter { !parking.contains($0.displayID) }
            if let firstDisplay = availableDisplays.first {
                self.cachedAuthorizedDisplayFilter = SCContentFilter(display: firstDisplay, excludingWindows: [])
                self.cachedAuthorizedDisplaySize = CGSize(width: CGFloat(firstDisplay.width), height: CGFloat(firstDisplay.height))
            }
            let filtered = content.windows.filter { window in
                guard let app = window.owningApplication else { return false }
                guard app.processID != currentPID else { return false }
                guard window.frame.width >= 160 && window.frame.height >= 100 else { return false }
                guard window.windowLayer == 0 else { return false }
                let title = window.title ?? ""
                return !title.isEmpty || !app.applicationName.isEmpty
            }
            self.availableWindows = filtered.sorted { lhs, rhs in
                let lRemote = isRemoteOrVNCWindow(lhs)
                let rRemote = isRemoteOrVNCWindow(rhs)
                if lRemote != rRemote { return lRemote }
                return (lhs.owningApplication?.applicationName ?? "") < (rhs.owningApplication?.applicationName ?? "")
            }
            statusMessage = "已加载 \(availableWindows.count) 个窗口，\(availableDisplays.count) 个屏幕"
        } catch {
            self.hasScreenRecordingPermission = false
            statusMessage = "已自动切换至免全局权限模式：请直接使用 VNC 主机库或上方功能卡片。"
        }
    }

    // MARK: - 6. 创建与管理多个画中画 / VNC / 截屏贴图窗口

    private func vncWindowSizeKey(_ config: VNCConnectionConfig) -> String {
        if savedVNCProfiles.contains(where: { $0.id == config.id }) {
            return "vnc.profile.\(config.id.uuidString)"
        }
        let host = config.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "vnc.endpoint.\(config.port).\(host)"
    }

    private func windowSizeKey(for descriptor: CaptureSourceDescriptor) -> String? {
        let sourceWindow: SCWindow
        switch descriptor {
        case .vnc(let config):
            return vncWindowSizeKey(config)
        case .window(let window):
            sourceWindow = window
        case .windowRegion(let window, _):
            guard let bundleID = window.owningApplication?.bundleIdentifier else { return nil }
            return "app.region.\(bundleID)"
        case .pickerFilter(let filter, _, _, nil):
            guard #available(macOS 15.2, *), filter.style == .window,
                  filter.includedWindows.count == 1, let window = filter.includedWindows.first else { return nil }
            sourceWindow = window
        default:
            return nil
        }
        guard let bundleID = sourceWindow.owningApplication?.bundleIdentifier,
              !bundleID.isEmpty else { return nil }
        return "app.\(bundleID)"
    }

    private func rememberUserResizes(of window: PiPWindow, key: String?) {
        guard let key else { return }
        let store = pipSizeStore
        window.onUserResize = { size in store.save(size, for: key) }
    }

    private func frameWithinScreen(_ frame: NSRect, visibleFrame: NSRect) -> NSRect {
        var result = frame
        result.origin.x = max(visibleFrame.minX, min(frame.minX, visibleFrame.maxX - frame.width))
        result.origin.y = max(visibleFrame.minY, min(frame.minY, visibleFrame.maxY - frame.height))
        return result
    }

    func launchWindowPiP(_ window: SCWindow) async {
        await launchSession(with: .window(window))
    }

    func launchDisplayPiP(_ display: SCDisplay) async {
        await launchSession(with: .display(display, cropRect: nil))
    }

    @discardableResult
    func launchSession(with descriptor: CaptureSourceDescriptor, layoutEntry: FloatLayout.Entry? = nil) async -> CaptureSessionModel {
        let session = CaptureSessionModel(descriptor: descriptor)
        session.keepsSourceRendering = keepsSourceRendering
        let pipWindow = PiPWindow(session: session)
        pipWindow.hoverPreviewEnabled = hoverPreviewEnabled

        if case .staticImage(let img, _) = descriptor {
            let maxW: CGFloat = 520
            let maxH: CGFloat = 480
            let scale = min(min(maxW / max(img.size.width, 1), maxH / max(img.size.height, 1)), 1.0)
            let targetW = max(round(img.size.width * scale), 200)
            let targetH = max(round(img.size.height * scale), 120)
            var frame = pipWindow.frame
            frame.size = NSSize(width: targetW, height: targetH)
            pipWindow.setFrame(frame, display: true)
        }

        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 100, y: 100, width: 1440, height: 900)
        var frame = pipWindow.frame
        let sizeKey = windowSizeKey(for: descriptor)
        let rememberedSize = sizeKey.flatMap { pipSizeStore.size(for: $0) }
        if let rememberedSize {
            frame.size = PiPSizeStore.fittedSize(rememberedSize, minimum: pipWindow.minSize, available: screenFrame.size)
        }
        let index = sessions.count
        let col = (index / 3) % 3
        let row = index % 3
        frame.origin.x = max(screenFrame.maxX - frame.width - 28 - CGFloat(col) * (frame.width * 0.55), screenFrame.minX + 20)
        frame.origin.y = max(screenFrame.maxY - frame.height - 40 - CGFloat(row) * (frame.height * 0.65), screenFrame.minY + 28)
        pipWindow.setFrame(FloatLayout.Placement.fit(frame, in: screenFrame, minimum: pipWindow.minSize), display: true)
        rememberUserResizes(of: pipWindow, key: sizeKey)
        if let layoutEntry {
            restoredFloatIDs[layoutEntry.id] = session.id
            applyLayoutEntry(layoutEntry, to: pipWindow)
        }
        if let source = FloatLayout.Source(descriptor: descriptor) { layoutSources[session.id] = source }

        session.onCloseRequested = { [weak self, weak session] in
            guard let self = self, let session = session else { return }
            self.closeSession(session.id)
        }

        session.onFreezeFrameToPinRequested = { [weak self, weak session] frozenImage in
            guard let self = self else { return }
            let baseTitle = session?.title ?? "画中画"
            Task { @MainActor in
                await self.launchSession(with: .staticImage(frozenImage, title: "定格 · \(baseTitle)"))
            }
        }

        sessions.append(session)
        pipWindows[session.id] = pipWindow
        if case .vnc(let vncCfg) = descriptor {
            vncSessionConfigs[session.id] = vncCfg
        }
        orderNewFloat(pipWindow)

        await session.startCapture()
        if autoParksNewSourceWindows, session.supportsSourceParking, sessions.contains(where: { $0.id == session.id }) {
            session.toggleSourceParking()
        }
        if session.isVNCSession {
            captureActiveVNCSnapshots()
        }
        statusMessage = "已开启悬浮窗：\(session.title)（当前共 \(sessions.count) 个并发悬浮窗）"
        return session
    }

    func closeSession(_ id: UUID) {
        var wasVNC = false
        if let index = sessions.firstIndex(where: { $0.id == id }) {
            let session = sessions.remove(at: index)
            wasVNC = session.isVNCSession
            session.stopCapture()
        }
        restoredFloatIDs = restoredFloatIDs.filter { $0.value != id }
        layoutSources.removeValue(forKey: id)
        temporarilyHiddenIDs.remove(id)
        vncSessionConfigs.removeValue(forKey: id)
        if let window = pipWindows.removeValue(forKey: id) {
            window.close()
        }
        if wasVNC {
            captureActiveVNCSnapshots()
        }
        if sessions.filter({ !$0.isStaticScreenshot && !$0.isVNCSession }).isEmpty {
            SCContentSharingPicker.shared.isActive = false
        }
        statusMessage = "已关闭悬浮窗（剩余 \(sessions.count) 个悬浮窗）"
    }

    func closeAllSessions() {
        let allIDs = sessions.map(\.id)
        for id in allIDs {
            closeSession(id)
        }
    }

    func toggleAllClickThrough() {
        guard !sessions.isEmpty else { return }
        let anyClickThrough = sessions.contains(where: \.isClickThrough)
        let targetState = !anyClickThrough
        for session in sessions {
            session.isClickThrough = targetState
        }
        statusMessage = targetState
            ? "已对所有悬浮窗开启「鼠标穿透」（按 \(shortcutLabel(.clickThrough)) 或在主面板点击恢复）"
            : "已恢复所有悬浮窗的鼠标交互"
    }

    // MARK: - 快捷键监听

    func shortcutLabel(_ action: AppShortcut) -> String {
        chord(for: action).label
    }

    private func chord(for action: AppShortcut) -> AppKeyChord {
        shortcutOverrides[action.rawValue] ?? action.defaultChord
    }

    func beginShortcutRecording(_ action: AppShortcut) {
        recordingShortcut = action
        shortcutError = nil
    }

    func cancelShortcutRecording() {
        recordingShortcut = nil
        shortcutError = nil
    }

    func resetShortcuts() {
        cancelShortcutRecording()
        shortcutOverrides = [:]
        UserDefaults.standard.removeObject(forKey: Self.shortcutsKey)
    }

    private func recordShortcut(_ event: NSEvent, for action: AppShortcut) {
        guard !event.isARepeat else { return }
        if event.keyCode == 53 { cancelShortcutRecording(); return }
        guard let chord = AppKeyChord(event: event),
              chord.hasTwoModifiers || (action == .closeFloat && chord == .closeWindow) else {
            shortcutError = "请使用至少两个修饰键，再按一个字母或数字。"
            return
        }
        if let conflict = AppShortcut.allCases.first(where: { $0 != action && self.chord(for: $0) == chord }) {
            shortcutError = "\(chord.label) 已用于「\(conflict.title)」。"
            return
        }
        shortcutOverrides[action.rawValue] = chord == action.defaultChord ? nil : chord
        if let data = try? JSONEncoder().encode(shortcutOverrides) {
            UserDefaults.standard.set(data, forKey: Self.shortcutsKey)
        }
        cancelShortcutRecording()
    }

    func showVNCConnection() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first { $0.contentView != nil && !$0.isSheet && $0.canBecomeMain && !($0 is RegionSelectionWindow) }?
            .makeKeyAndOrderFront(nil)
        isShowingVNCConnectSheet = true
    }

    private func setupKeyboardShortcuts() {
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            if event.type != .keyDown { return self.handleHoldRelease(event) ? nil : event }
            if let action = self.recordingShortcut {
                self.recordShortcut(event, for: action)
                return nil
            }
            return self.handleShortcut(event, isLocal: true) ? nil : event
        }

        globalReleaseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyUp, .flagsChanged]) { [weak self] event in
            Task { @MainActor in _ = self?.handleHoldRelease(event) }
        }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            Task { @MainActor in
                _ = self?.handleShortcut(event, isLocal: false)
            }
        }
    }

    private func handleShortcut(_ event: NSEvent, isLocal: Bool) -> Bool {
        guard recordingShortcut == nil, let chord = AppKeyChord(event: event),
              let action = AppShortcut.allCases.first(where: { self.chord(for: $0) == chord }) else { return false }
        if action == .closeFloat {
            guard isLocal else { return false }
            if event.isARepeat { return consumedClosePress }
            consumedClosePress = false
            guard let window = (event.window ?? NSApp.keyWindow) as? PiPWindow,
                  window.isKeyWindow, pipWindows[window.session.id] === window else { return false }
            // A held key must not close the next window if focus changes after closing this one.
            consumedClosePress = true
            closeSession(window.session.id)
            return true
        }
        guard !event.isARepeat else { return isLocal }
        switch action {
        case .closeFloat: break
        case .screenshot: startInteractiveScreenshotPin()
        case .clipboard: pinFromClipboard()
        case .vnc: showVNCConnection()
        case .clickThrough: toggleAllClickThrough()
        case .liveRegion: startInteractiveRegionCapture()
        case .frontWindow: floatFrontWindow()
        case .hideWhileHeld: beginTemporaryHide(keyCode: event.keyCode)
        }
        return true
    }

}

extension PiPManager: SCContentSharingPickerObserver {
    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in
            self.statusMessage = "已取消选择"
        }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        Task { @MainActor in
            if let stream {
                // A system sharing control may update an existing stream rather than start a new capture.
                if let session = self.sessions.first(where: { $0.ownsStream(stream) }) {
                    await session.updateWithPickerFilter(filter)
                    if self.sessions.contains(where: { $0.id == session.id }) {
                        self.layoutSources[session.id] = session.layoutSourceAfterPickerUpdate
                    }
                }
                return
            }
            let rect = filter.contentRect
            let size = (rect.width > 10 && rect.height > 10) ? rect.size : (NSScreen.main?.frame.size ?? CGSize(width: 1440, height: 900))

            if filter.style == .display {
                self.cachedAuthorizedDisplayFilter = filter
                self.cachedAuthorizedDisplaySize = size
            }

            switch self.currentPickerIntent {
            case .screenshotPin:
                if filter.style == .display {
                    self.presentRegionOverlayForScreenshot(using: filter, displaySize: size)
                } else {
                    self.statusMessage = "正在捕获所选窗口生成悬浮贴图..."
                    if let image = await ScreenshotPinService.shared.captureSingleFrame(
                        filter: filter,
                        cropRect: nil,
                        baseSize: size
                    ) {
                        let pinIndex = self.sessions.filter(\.isStaticScreenshot).count + 1
                        await self.launchSession(with: .staticImage(image, title: "窗口贴图 #\(pinIndex)"))
                    } else {
                        self.statusMessage = "窗口截屏未完成，请重试"
                    }
                }

            case .liveRegionCrop:
                self.cachedAuthorizedDisplayFilter = filter
                self.cachedAuthorizedDisplaySize = size
                self.presentRegionOverlayForLivePiP(using: filter, displaySize: size)

            case .livePiP:
                let index = self.sessions.count + 1
                await self.launchSession(
                    with: .pickerFilter(
                        filter,
                        contentSize: size,
                        title: "精选画中画 #\(index)",
                        cropRect: nil
                    )
                )
            }
        }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor in
            self.statusMessage = "系统选择器启动失败: \(error.localizedDescription)"
        }
    }
}

extension PiPManager {
    @objc nonisolated private func frontAppChanged(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        let pid = app.processIdentifier
        guard pid != ProcessInfo.processInfo.processIdentifier else { return }
        Task { @MainActor [weak self] in
            self?.lastExternalPID = pid
            SourceWindowParking.shared.restore(pid: pid)
        }
    }

    func floatFrontWindow() {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let pid = frontPID == ownPID ? lastExternalPID : (frontPID ?? lastExternalPID)
        guard let pid, pid != ownPID, CGPreflightScreenCaptureAccess() else {
            presentSystemWindowPicker(windowOnly: true)
            return
        }
        // WindowServer returns these windows in front-to-back order. Snapshot before awaiting the picker list.
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let orderedIDs = info.compactMap { entry -> CGWindowID? in
            guard (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (entry[kCGWindowLayer as String] as? NSNumber)?.intValue == 0 else { return nil }
            return (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value
        }
        Task {
            let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            let candidates = content?.windows.filter { $0.owningApplication?.processID == pid && $0.frame.width >= 100 && $0.frame.height >= 60 } ?? []
            let byID = Dictionary(candidates.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
            guard let window = orderedIDs.lazy.compactMap({ byID[$0] }).first else {
                self.presentSystemWindowPicker(windowOnly: true)
                return
            }
            await self.launchWindowPiP(window)
        }
    }

    private func floatWindowFromCorner(id: CGWindowID, pid: pid_t) {
        guard !isOpeningCornerWindow else { return }
        guard CGPreflightScreenCaptureAccess() else {
            statusMessage = "未授予全局录屏权限，请在系统选择器中选择要悬浮的窗口。"
            presentSystemWindowPicker(windowOnly: true)
            return
        }
        isOpeningCornerWindow = true
        Task {
            defer { self.isOpeningCornerWindow = false }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                guard self.windowCornerTriggerEnabled else { return }
                guard let window = content.windows.first(where: {
                    $0.windowID == id && $0.owningApplication?.processID == pid
                }) else {
                    self.statusMessage = "该窗口已移开、关闭或暂不可捕获，请重新悬停后再试。"
                    return
                }
                await self.launchWindowPiP(window)
            } catch {
                self.statusMessage = "读取窗口失败：\(error.localizedDescription)"
            }
        }
    }

    private func orderNewFloat(_ window: PiPWindow) {
        if temporaryHideKey == nil { window.orderFrontRegardless() }
        else { temporarilyHiddenIDs.insert(window.session.id) }
    }

    private func beginTemporaryHide(keyCode: UInt16) {
        guard temporaryHideKey == nil, !pipWindows.isEmpty else { return }
        temporaryHideKey = keyCode
        for (id, window) in pipWindows where window.isVisible {
            temporarilyHiddenIDs.insert(id)
            window.dismissPreview(suppressHover: false)
            window.session.isHovering = false
            window.orderOut(nil)
        }
        // Poll physical key state as a fallback if key-up is swallowed by another application.
        let timer = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.temporaryHideKey == keyCode else { return }
                if !CGEventSource.keyState(.combinedSessionState, key: keyCode) { self.endTemporaryHide() }
            }
        }
        temporaryHideTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func handleHoldRelease(_ event: NSEvent) -> Bool {
        guard let key = temporaryHideKey else { return false }
        if event.type == .keyUp, event.keyCode == key {
            endTemporaryHide()
            return true
        }
        if event.type == .flagsChanged {
            let required = NSEvent.ModifierFlags(rawValue: chord(for: .hideWhileHeld).modifiers)
            if !event.modifierFlags.contains(required) { endTemporaryHide() }
        }
        return false
    }

    private func endTemporaryHide() {
        temporaryHideKey = nil
        temporaryHideTimer?.invalidate()
        temporaryHideTimer = nil
        let ids = temporarilyHiddenIDs
        temporarilyHiddenIDs.removeAll()
        for session in sessions where ids.contains(session.id) { pipWindows[session.id]?.orderFrontRegardless() }
    }

    @objc nonisolated private func displayLayoutChanged(_ notification: Notification) {
        Task { @MainActor [weak self] in
            SourceWindowParking.shared.reconcileDisplays()
            self?.recoverOffscreenFloats()
        }
    }

    func recoverOffscreenFloats() {
        guard let defaultScreen = NSScreen.main ?? NSScreen.screens.first else { return }
        for window in pipWindows.values {
            let base = window.persistentFrame
            let screen = FloatLayout.Placement.screen(containing: base) ?? defaultScreen
            let fit = FloatLayout.Placement.fit(base, in: screen.visibleFrame, minimum: window.minSize)
            guard base != fit else { continue }
            window.dismissPreview()
            window.setFrame(fit, display: true)
        }
    }

    func startWindowRegionCapture(_ window: SCWindow) {
        guard regionSelectorWindow == nil else { return }
        let quartzFrame = InteractionForwarder.shared.currentWindowBounds(windowID: window.windowID) ?? window.frame
        guard quartzFrame.width > 1, quartzFrame.height > 1,
              let screen = NSScreen.screens.max(by: { a, b in
                  Self.intersectionArea(quartzFrame, screen: a) < Self.intersectionArea(quartzFrame, screen: b)
              }), let displayID = FloatLayout.Placement.displayID(for: screen),
              Self.intersectionArea(quartzFrame, screen: screen) > 0 else {
            statusMessage = "请先将源窗口移到可见区域再框选。"
            return
        }
        let screenQuartz = CGDisplayBounds(displayID)
        let allowed = quartzFrame.intersection(screenQuartz).offsetBy(dx: -screenQuartz.minX, dy: -screenQuartz.minY)
        let selector = RegionSelectionWindow(screen: screen,
                                            prompt: "在源窗口内拖拽框选 · 选区将跟随窗口移动 · Esc 取消",
                                            allowedTopLeftRect: allowed)
        selector.onRegionSelected = { [weak self] crop, _ in
            guard let self else { return }
            self.regionSelectorWindow = nil
            let currentFrame = InteractionForwarder.shared.currentWindowBounds(windowID: window.windowID) ?? quartzFrame
            guard currentFrame.width > 0, currentFrame.height > 0 else { return }
            let selected = crop.offsetBy(dx: screenQuartz.minX, dy: screenQuartz.minY).intersection(currentFrame)
            guard !selected.isNull, selected.width >= 40, selected.height >= 40 else {
                self.statusMessage = "请在源窗口内框选至少 40 × 40 的区域。"
                return
            }
            let normalized = CGRect(x: (selected.minX - currentFrame.minX) / currentFrame.width,
                                    y: (selected.minY - currentFrame.minY) / currentFrame.height,
                                    width: selected.width / currentFrame.width, height: selected.height / currentFrame.height)
            Task { await self.launchSession(with: .windowRegion(window, normalized: normalized)) }
        }
        selector.onCancelled = { [weak self] in self?.regionSelectorWindow = nil }
        regionSelectorWindow = selector
        if let pid = window.owningApplication?.processID { InteractionForwarder.shared.activateSourceApp(pid: pid) }
        selector.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private static func intersectionArea(_ frame: CGRect, screen: NSScreen) -> CGFloat {
        guard let id = FloatLayout.Placement.displayID(for: screen) else { return 0 }
        let overlap = frame.intersection(CGDisplayBounds(id))
        return overlap.isNull ? 0 : overlap.width * overlap.height
    }

    func promptToSaveLayout() {
        guard !sessions.isEmpty else { return }
        NSApp.activate(ignoringOtherApps: true)
        let prompt = NSAlert()
        prompt.messageText = "保存浮窗布局"
        prompt.informativeText = "保存窗口位置和设置。贴图会保存在本机，VNC 仅记录已保存主机的引用。"
        let input = NSTextField(frame: CGRect(x: 0, y: 0, width: 250, height: 24))
        input.placeholderString = "例如：开发监控"
        prompt.accessoryView = input
        prompt.window.initialFirstResponder = input
        prompt.addButton(withTitle: "保存")
        prompt.addButton(withTitle: "取消")
        guard prompt.runModal() == .alertFirstButtonReturn else { return }
        saveCurrentLayout(named: input.stringValue)
    }

    private func saveCurrentLayout(named name: String) {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { statusMessage = "请输入布局名称。"; return }
        let entries = sessions.compactMap { session -> FloatLayout.Entry? in
            guard let window = pipWindows[session.id] else { return nil }
            let source: FloatLayout.Source
            if session.isStaticScreenshot, let frame = session.renderView.capturePresentedFrame(),
               let data = NSBitmapImageRep(cgImage: frame).representation(using: .png, properties: [:]), data.count <= 16 * 1_024 * 1_024 {
                source = .pin(data)
            } else if let stored = layoutSources[session.id] {
                if case .vnc(let id) = stored, !savedVNCProfiles.contains(where: { $0.id == id }) { return nil }
                source = stored
            } else { return nil }
            return .init(title: session.title, source: source, placement: .init(frame: window.persistentFrame),
                         fps: session.fps, opacity: session.opacity, aboveFullScreen: session.floatAboveFullScreen,
                         clickThrough: session.isClickThrough)
        }
        guard !entries.isEmpty else { statusMessage = "当前没有可保存的来源；请从本地窗口列表创建，或先保存 VNC 主机。"; return }
        let layout = FloatLayout(name: String(cleanName.prefix(80)), entries: entries)
        let updated = layouts.filter { $0.name != layout.name } + [layout]
        do {
            try FloatLayoutStore.save(updated)
            layouts = updated
            let skipped = sessions.count - entries.count
            statusMessage = "已保存「\(layout.name)」：\(entries.count) 个浮窗" + (skipped > 0 ? "，跳过 \(skipped) 个不支持保存的来源" : "")
        } catch { statusMessage = "保存布局失败：\(error.localizedDescription)" }
    }

    func removeLayout(_ layout: FloatLayout) {
        let updated = layouts.filter { $0.id != layout.id }
        do { try FloatLayoutStore.save(updated); layouts = updated }
        catch { statusMessage = "删除布局失败：\(error.localizedDescription)" }
    }

    func restoreLayout(_ layout: FloatLayout) {
        restoreLayoutEntries(layout.entries)
    }

    func retryMissingLayoutSources() { restoreLayoutEntries(pendingLayoutEntries) }

    private func applyLayoutEntry(_ entry: FloatLayout.Entry, to window: PiPWindow) {
        window.dismissPreview()
        window.setFrame(entry.placement.restoredFrame(minimum: window.minSize), display: true)
        window.session.fps = [1, 5, 15, 30, 60].contains(entry.fps) ? entry.fps : 30
        window.session.opacity = entry.opacity.isFinite ? min(1, max(0.25, entry.opacity)) : 1
        window.session.floatAboveFullScreen = entry.aboveFullScreen
        window.session.isClickThrough = entry.clickThrough
    }

    private func restoreLayoutEntries(_ entries: [FloatLayout.Entry]) {
        guard !entries.isEmpty, !isRestoringLayout else { return }
        isRestoringLayout = true
        Task {
            defer { isRestoringLayout = false }
            let needsLocalSources = entries.contains { entry in
                switch entry.source { case .window, .display: true; default: false }
            }
            let content = needsLocalSources && CGPreflightScreenCaptureAccess()
                ? try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) : nil
            var missing: [FloatLayout.Entry] = []
            var restored = 0
            for entry in entries {
                if let liveID = restoredFloatIDs[entry.id], let window = pipWindows[liveID] {
                    applyLayoutEntry(entry, to: window)
                    orderNewFloat(window)
                    restored += 1
                    continue
                }
                guard let descriptor = entry.source.descriptor(in: content, profiles: savedVNCProfiles, title: entry.title) else {
                    missing.append(entry)
                    continue
                }
                await launchSession(with: descriptor, layoutEntry: entry)
                restored += 1
            }
            pendingLayoutEntries = missing
            statusMessage = "已恢复 \(restored) 个浮窗" + (missing.isEmpty ? "" : "；\(missing.count) 个来源未找到，可打开原窗口后重试。")
        }
    }

    func rebindLayoutWindow(_ entry: FloatLayout.Entry, to window: SCWindow) {
        guard !isRestoringLayout, pendingLayoutEntries.contains(where: { $0.id == entry.id }),
              case let .window(bundleID, _, _, _, crop) = entry.source,
              window.owningApplication?.bundleIdentifier == bundleID else { return }
        guard let newSource = FloatLayout.Source(window: window, crop: crop) else { return }
        var rebound = entry
        rebound.source = newSource
        let updated = layouts.map { layout in
            var layout = layout
            if let index = layout.entries.firstIndex(where: { $0.id == entry.id }) { layout.entries[index] = rebound }
            return layout
        }
        do { try FloatLayoutStore.save(updated); layouts = updated }
        catch { statusMessage = "保存重新绑定失败：\(error.localizedDescription)"; return }
        pendingLayoutEntries.removeAll { $0.id == entry.id }
        Task {
            await launchSession(with: crop.map { .windowRegion(window, normalized: $0) } ?? .window(window), layoutEntry: rebound)
        }
    }
}
