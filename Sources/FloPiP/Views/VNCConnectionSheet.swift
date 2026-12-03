import SwiftUI

struct VNCConnectionSheet: View {
    let profiles: [VNCConnectionConfig]
    let results: [UUID: VNCConnectionTestResult]
    @Binding var restoreOnLaunch: Bool
    let onClose: (VNCConnectionConfig?) -> Void
    let onSave: (VNCConnectionConfig) -> VNCConnectionConfig
    let onConnect: (VNCConnectionConfig) -> Void
    let onOpenScreenSharing: (VNCConnectionConfig) -> Void
    let onTest: (VNCConnectionConfig) async -> (VNCConnectionConfig, VNCConnectionTestResult)

    @State private var draft: VNCConnectionConfig
    @State private var portText: String
    @State private var isTesting = false
    @State private var latestTest: VNCConnectionTestResult?
    @State private var testedConnection: VNCConnectionConfig?
    @State private var showTestDetails = false
    @State private var lastManualSave: VNCConnectionConfig?
    @FocusState private var focusedField: Field?

    private enum Field: Hashable { case host, port }

    init(initial: VNCConnectionConfig, profiles: [VNCConnectionConfig], results: [UUID: VNCConnectionTestResult],
         restoreOnLaunch: Binding<Bool>, onClose: @escaping (VNCConnectionConfig?) -> Void,
         onSave: @escaping (VNCConnectionConfig) -> VNCConnectionConfig,
         onConnect: @escaping (VNCConnectionConfig) -> Void,
         onOpenScreenSharing: @escaping (VNCConnectionConfig) -> Void,
         onTest: @escaping (VNCConnectionConfig) async -> (VNCConnectionConfig, VNCConnectionTestResult)) {
        self.profiles = profiles
        self.results = results
        self._restoreOnLaunch = restoreOnLaunch
        self.onClose = onClose
        self.onSave = onSave
        self.onConnect = onConnect
        self.onOpenScreenSharing = onOpenScreenSharing
        self.onTest = onTest
        self._draft = State(initialValue: initial)
        self._portText = State(initialValue: String(initial.port))
        self._latestTest = State(initialValue: results[initial.id])
        self._testedConnection = State(initialValue: initial)
    }

    private var parsedPort: UInt16? {
        let value = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return 5900 }
        guard let port = UInt16(value), port > 0 else { return nil }
        return port
    }

    private var configuration: VNCConnectionConfig? {
        var config = draft
        config.host = config.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !config.host.isEmpty, let port = parsedPort else { return nil }
        config.port = port
        return config
    }

    private var activeResult: VNCConnectionTestResult? {
        guard let config = configuration, let testedConnection,
              config.id == testedConnection.id, config.host == testedConnection.host,
              config.port == testedConnection.port, config.authMode == testedConnection.authMode,
              (config.authMode != .registeredUser || config.username == testedConnection.username),
              (config.authMode == .none || config.password == testedConnection.password) else { return nil }
        return latestTest
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                profileSidebar
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        hostFields
                        Divider()
                        authenticationFields
                        diagnostics
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 19)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Divider()
            footer
        }
        .frame(width: 744, height: 520)
        .background(Color(nsColor: .windowBackgroundColor))
        .interactiveDismissDisabled(isTesting)
        .onAppear {
            if configuration == nil { focusedField = .host }
        }
    }

    private var header: some View {
        HStack(spacing: 13) {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 21, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 43, height: 43)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("连接 VNC").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text("连接远程桌面，并显示为置顶小窗。")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 23)
        .padding(.vertical, 16)
    }

    private var profileSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Text("已保存主机").font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text(profiles.count.formatted()).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .accessibilityLabel("\(profiles.count) 台")
                Spacer()
            }
            .padding(.horizontal, 15)
            .padding(.top, 16)
            .padding(.bottom, 8)

            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    if profiles.isEmpty {
                        Text("还没有保存的主机。连接后可在这里快速重连。")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 6).padding(.vertical, 8)
                    }
                    ForEach(profiles) { profile in profileRow(profile) }
                }
                .padding(.horizontal, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .disabled(isTesting)

            Button {
                load(VNCConnectionConfig(host: ""))
                focusedField = .host
            } label: {
                Label("新建主机", systemImage: "plus")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.borderless)
            .disabled(isTesting)
            .padding(.horizontal, 15).padding(.vertical, 11)

            Divider().padding(.horizontal, 13)
            VStack(alignment: .leading, spacing: 4) {
                Toggle("启动时恢复浮窗", isOn: $restoreOnLaunch)
                    .toggleStyle(.checkbox)
                    .font(.subheadline)
                Text("恢复上次退出时仍打开的 VNC 浮窗。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 15).padding(.vertical, 13)
        }
        .frame(width: 213)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(Color.primary.opacity(0.035))
    }

    private func profileRow(_ profile: VNCConnectionConfig) -> some View {
        let selected = profile.id == draft.id
        let endpoint = "\(profile.host):\(profile.port)"
        let title = profile.alias.isEmpty ? profile.host : profile.alias
        return Button {
            load(profile)
            focusedField = nil
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "display")
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.subheadline.weight(.medium)).lineLimit(1)
                    Text(endpoint).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                if selected {
                    Image(systemName: "checkmark").font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 7).padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Color.accentColor.opacity(0.13) : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("\(title)，\(endpoint)"))
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .help(profile.title)
    }

    private var hostFields: some View {
        VStack(alignment: .leading, spacing: 9) {
            sectionTitle("主机信息", icon: "server.rack")
            HStack(alignment: .top, spacing: 12) {
                field("主机地址") {
                    TextField("例如 mac-mini.local", text: $draft.host)
                        .focused($focusedField, equals: .host)
                }
                field("端口") {
                    TextField("5900", text: $portText)
                        .focused($focusedField, equals: .port)
                }
                .frame(width: 86)
            }
            if parsedPort == nil {
                Text("端口请输入 1–65535 之间的整数，留空使用 5900。")
                    .font(.caption).foregroundStyle(.red)
            }
            field("主机名称（选填）") {
                TextField("例如：办公室 Mac", text: $draft.alias)
            }
        }
        .disabled(isTesting)
    }

    private var authenticationFields: some View {
        VStack(alignment: .leading, spacing: 9) {
            sectionTitle("身份验证", icon: "lock")
            Picker("身份验证方式", selection: $draft.authMode) {
                Text("Mac 账户").tag(VNCAuthMode.registeredUser)
                Text("VNC 密码").tag(VNCAuthMode.vncPassword)
                Text("免密").tag(VNCAuthMode.none)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: .infinity, alignment: .leading)
            switch draft.authMode {
            case .registeredUser:
                HStack(spacing: 12) {
                    field("账户名") { TextField("远程 Mac 的账户名", text: $draft.username) }
                    field("账户密码") { SecureField("远程 Mac 的登录密码", text: $draft.password) }
                }
            case .vncPassword:
                field("VNC 密码") { SecureField("服务器设置的 VNC 密码", text: $draft.password) }
            case .none:
                Text("仅适用于允许免密连接的 VNC 服务器。")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .frame(minHeight: 43, alignment: .topLeading)
            }
        }
        .disabled(isTesting)
    }

    private var diagnostics: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 15, weight: .medium)).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("连接诊断").font(.subheadline.weight(.semibold))
                    Text("测试网络与身份验证，并保存主机。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 5)
                if isTesting {
                    ProgressView().controlSize(.small).accessibilityLabel("正在测试连接")
                }
                Button(isTesting ? "正在测试…" : "测试连接", action: testConnection)
                    .disabled(isTesting || configuration == nil)
            }
            if let result = activeResult, !isTesting {
                Label(result.summary, systemImage: result.success ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(result.success ? Color(nsColor: .systemGreen) : Color(nsColor: .systemRed))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.updatesFrequently)
                if !result.details.isEmpty {
                    DisclosureGroup("查看测试详情", isExpanded: $showTestDetails) {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(result.details.enumerated()), id: \.offset) { item in
                                Text(item.element).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(.top, 4)
                    }
                    .font(.subheadline)
                }
            }
        }
        .padding(11)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor).opacity(0.35)) }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Menu {
                Button("用系统屏幕共享打开") {
                    if let config = configuration { onOpenScreenSharing(config) }
                }
            } label: {
                Label("更多连接方式", systemImage: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(isTesting || configuration == nil)
            if let lastManualSave, configuration == lastManualSave, !isTesting {
                Label("已保存", systemImage: "checkmark.circle")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("关闭") { onClose(configuration) }
                .keyboardShortcut(.cancelAction)
                .disabled(isTesting)
            Button("仅保存") {
                if let config = configuration {
                    let saved = onSave(config)
                    lastManualSave = saved
                    draft = saved
                    portText = String(saved.port)
                }
            }
            .disabled(isTesting || configuration == nil)
            Button {
                if let config = configuration { onConnect(config) }
            } label: {
                Label("保存并连接", systemImage: "pip.enter")
            }
            .buttonStyle(.borderedProminent)
            .tint(Color.accentColor)
            .keyboardShortcut(.defaultAction)
            .disabled(isTesting || configuration == nil)
        }
        .padding(.horizontal, 19).padding(.vertical, 13)
    }

    private func sectionTitle(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.system(size: 14, weight: .semibold))
            .accessibilityAddTraits(.isHeader)
    }

    private func field<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.weight(.medium)).accessibilityHidden(true)
            content().textFieldStyle(.roundedBorder).controlSize(.large).accessibilityLabel(Text(title))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func load(_ profile: VNCConnectionConfig) {
        lastManualSave = nil
        draft = profile
        portText = String(profile.port)
        latestTest = results[profile.id]
        testedConnection = profile
        showTestDetails = false
    }

    private func testConnection() {
        guard !isTesting, let config = configuration else { return }
        isTesting = true
        showTestDetails = false
        Task {
            let (saved, result) = await onTest(config)
            draft = saved
            portText = String(saved.port)
            testedConnection = saved
            latestTest = result
            isTesting = false
        }
    }
}
