import AppKit
import CommonCrypto
import CoreGraphics
import CryptoKit
import Foundation
import Network
import Security
import zlib

/// VNC 认证模式
enum VNCAuthMode: String, Codable, CaseIterable, Identifiable {
    case registeredUser = "注册用户 (用户名 + 密码)"
    case vncPassword = "标准 VNC 密码 (仅密码)"
    case none = "免密连接"

    var id: String { rawValue }
}

/// VNC 连接配置参数（支持 Codable 持久化存储多台 VNC 主机配置及窗口上次位置）
struct VNCConnectionConfig: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var alias: String = ""
    var host: String
    var port: UInt16 = 5900
    var authMode: VNCAuthMode = .registeredUser
    var username: String = NSUserName()
    var password: String = ""
    var lastUpdated: Date = Date()

    var title: String {
        let trimmedAlias = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedAlias.isEmpty {
            return "\(trimmedAlias) (\(host):\(port))"
        }
        return "\(host):\(port)"
    }
}

/// 记录应用关闭前正在运行的 VNC 悬浮窗状态（用于下次启动时一键或自动恢复）
struct SavedVNCSessionSnapshot: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var config: VNCConnectionConfig
    var windowX: CGFloat
    var windowY: CGFloat
    var windowWidth: CGFloat
    var windowHeight: CGFloat
    var fps: Int
    var opacity: Double
    var floatAboveFullScreen: Bool
}

/// 持久化在 ~/Library/Application Support/OpenFloatMac/vnc_storage.json 中的完整数据结构
struct VNCPersistentStoreData: Codable {
    var profiles: [VNCConnectionConfig]
    var lastDraft: VNCConnectionConfig?
    var activeSnapshots: [SavedVNCSessionSnapshot]
    var autoRestoreOnLaunch: Bool
}

/// VNC 连通性与认证测试结果
struct VNCConnectionTestResult: Sendable {
    let success: Bool
    let summary: String
    let details: [String]
    let remoteDesktopName: String?
    let remoteResolution: CGSize?
}

private final class OnceCompletionFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false

    func tryClaim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if completed { return false }
        completed = true
        return true
    }
}

/// 纯 Swift 实现的原生 RFB (VNC 003.008 / 003.889 / 003.007 / 003.003) 协议直连客户端引擎
/// - 完整支持 macOS「注册用户」登录 (RFB Security Type 30: Apple Remote Desktop Diffie-Hellman + MD5 + AES-128-ECB)
/// - 完整支持标准 VNC 密码认证 (RFB Security Type 2: DES Challenge-Response) 与免密认证 (Type 1)
/// - 支持 Zlib (Encoding 6) 高速压缩帧、CopyRect (1)、Raw (0) 与 DesktopSize (-223)
/// - 支持连通性与身份认证独立诊断测试 (testConnection)
final class VNCStreamClient: @unchecked Sendable {
    private let config: VNCConnectionConfig
    private var connection: NWConnection?
    private let queue = DispatchQueue(label: "com.openfloatmac.vnc.\(UUID().uuidString)", qos: .userInteractive)

    var onFrameUpdated: (@Sendable (NSImage, CGSize) -> Void)?
    var onStatusChanged: (@Sendable (String) -> Void)?
    var onServerNameReceived: (@Sendable (String) -> Void)?

    /// 若为连通性测试模式，握手拿到 ServerInit 后直接回调测试结果并断开
    private var testCompletion: (@Sendable (VNCConnectionTestResult) -> Void)?
    private var testLogs: [String] = []
    private var connectStartTime: DispatchTime = .now()

    private var rxBuffer = Data()
    private var isStopped = false
    private var isPaused = false
    private var targetFPS: Int = 30

    private var fbWidth: Int = 0
    private var fbHeight: Int = 0
    private var framebuffer: [UInt8] = [] // 32-bit BGRA (4 bytes per pixel)
    private var pendingUpdateRequest = false

    // Zlib 解压流上下文 (RFB Zlib Encoding 6 使用单个持续的 z_stream)
    private var zStream = z_stream()
    private var isZStreamInitialized = false

    private enum HandshakeState {
        case waitingServerVersion
        case waitingSecurityTypes
        case waitingVNCAuthChallenge
        case waitingARDAuthChallenge
        case waitingSecurityResult
        case waitingServerInit
        case streaming
    }

    private var state: HandshakeState = .waitingServerVersion
    private var minorVersion: Int = 8
    private var negotiatedSecurityType: UInt8 = 0

    init(config: VNCConnectionConfig) {
        self.config = config
    }

    deinit {
        if isZStreamInitialized {
            inflateEnd(&zStream)
        }
    }

    // MARK: - 一键测试 VNC 连通性与注册用户/密码认证

    static func testConnection(config: VNCConnectionConfig) async -> VNCConnectionTestResult {
        let trimmedHost = config.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            return VNCConnectionTestResult(
                success: false,
                summary: "请输入有效的 VNC 主机 IP 或域名",
                details: ["主机地址为空"],
                remoteDesktopName: nil,
                remoteResolution: nil
            )
        }

        var cleanConfig = config
        cleanConfig.host = trimmedHost

        return await withCheckedContinuation { continuation in
            let client = VNCStreamClient(config: cleanConfig)
            let onceFlag = OnceCompletionFlag()

            let finish: @Sendable (VNCConnectionTestResult) -> Void = { result in
                guard onceFlag.tryClaim() else { return }
                client.stop()
                continuation.resume(returning: result)
            }

            client.testCompletion = finish
            client.start()

            // 6 秒超时保护
            DispatchQueue.global().asyncAfter(deadline: .now() + 6.0) {
                finish(
                    VNCConnectionTestResult(
                        success: false,
                        summary: "连接或认证超时 (6秒)",
                        details: client.testLogs + ["❌ 超时：请检查目标 IP (\(cleanConfig.host):\(cleanConfig.port)) 是否开启了屏幕共享/VNC 服务，以及防火墙设置。"],
                        remoteDesktopName: nil,
                        remoteResolution: nil
                    )
                )
            }
        }
    }

    private func logTest(_ message: String) {
        testLogs.append(message)
        onStatusChanged?(message)
    }

    private func failConnection(_ message: String) {
        logTest("❌ \(message)")
        if let complete = testCompletion {
            complete(
                VNCConnectionTestResult(
                    success: false,
                    summary: message,
                    details: testLogs,
                    remoteDesktopName: nil,
                    remoteResolution: nil
                )
            )
        }
        stop()
    }

    // MARK: - 启动与停止连接

    func start() {
        isStopped = false
        connectStartTime = .now()
        let trimmedHost = config.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpointHost = NWEndpoint.Host(trimmedHost)
        guard let endpointPort = NWEndpoint.Port(rawValue: config.port) else {
            failConnection("VNC 端口号无效: \(config.port)")
            return
        }

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.connectionTimeout = 5
        let params = NWParameters(tls: nil, tcp: tcpOptions)

        let conn = NWConnection(host: endpointHost, port: endpointPort, using: params)
        self.connection = conn

        conn.stateUpdateHandler = { [weak self] newState in
            guard let self = self, !self.isStopped else { return }
            switch newState {
            case .preparing:
                self.logTest("正在连接 TCP \(trimmedHost):\(self.config.port)...")
            case .ready:
                let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - self.connectStartTime.uptimeNanoseconds) / 1_000_000)
                self.logTest("✅ TCP 端口连通成功 (\(trimmedHost):\(self.config.port), 耗时 \(max(elapsedMs, 1))ms)")
                self.receiveLoop()
            case .failed(let error):
                self.failConnection("TCP 连接失败: \(error.localizedDescription)")
            case .waiting(let error):
                self.failConnection("网络不可达或端口被拒绝: \(error.localizedDescription)")
            case .cancelled:
                break
            default:
                break
            }
        }

        conn.start(queue: queue)
    }

    func stop() {
        queue.async {
            self.isStopped = true
            self.connection?.cancel()
            self.connection = nil
            self.rxBuffer.removeAll()
        }
    }

    func setPaused(_ paused: Bool) {
        queue.async {
            let wasPaused = self.isPaused
            self.isPaused = paused
            if wasPaused && !paused && self.state == .streaming && !self.pendingUpdateRequest {
                self.sendFramebufferUpdateRequest(incremental: true)
            }
        }
    }

    func setFPS(_ fps: Int) {
        queue.async {
            self.targetFPS = max(min(fps, 60), 1)
        }
    }

    // MARK: - 网络接收与 RFB 协议状态机

    private func receiveLoop() {
        guard !isStopped, let conn = connection else { return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 524_288) { [weak self] data, _, isComplete, error in
            guard let self = self, !self.isStopped else { return }
            if let chunk = data, !chunk.isEmpty {
                self.rxBuffer.append(chunk)
                self.processBuffer()
            }
            if let err = error {
                if !self.isStopped {
                    self.failConnection("VNC 连接中断: \(err.localizedDescription)")
                }
                return
            }
            if isComplete {
                if !self.isStopped {
                    if self.state == .waitingSecurityResult {
                        self.failConnection("服务端关闭了连接：请检查注册用户名或密码是否正确")
                    } else {
                        self.failConnection("VNC 服务端已关闭连接")
                    }
                }
                return
            }
            self.receiveLoop()
        }
    }

    private func processBuffer() {
        var madeProgress = true
        while madeProgress && !isStopped {
            madeProgress = false

            switch state {
            case .waitingServerVersion:
                guard rxBuffer.count >= 12 else { return }
                let versionData = rxBuffer.prefix(12)
                rxBuffer.removeFirst(12)
                let rawVersion = (String(data: versionData, encoding: .ascii) ?? "RFB 003.008\n").trimmingCharacters(in: .whitespacesAndNewlines)
                logTest("✅ 收到服务端协议版本: \(rawVersion)")

                // 注意：macOS Screen Sharing 服务端会发送 "RFB 003.889\n"，客户端应回复 "RFB 003.008\n" 以启用标准 RFB 3.8 + Type 30 ARD 扩展
                if rawVersion.contains("003.003") {
                    minorVersion = 3
                    sendBytes(Array("RFB 003.003\n".utf8))
                } else if rawVersion.contains("003.007") {
                    minorVersion = 7
                    sendBytes(Array("RFB 003.007\n".utf8))
                } else {
                    minorVersion = 8
                    sendBytes(Array("RFB 003.008\n".utf8))
                }
                state = .waitingSecurityTypes
                madeProgress = true

            case .waitingSecurityTypes:
                if minorVersion == 3 {
                    guard rxBuffer.count >= 4 else { return }
                    let secType = readUInt32(at: 0)
                    rxBuffer.removeFirst(4)
                    handleRFB33SecurityType(secType)
                    madeProgress = true
                } else {
                    guard rxBuffer.count >= 1 else { return }
                    let count = Int(rxBuffer[rxBuffer.startIndex])
                    if count == 0 {
                        guard rxBuffer.count >= 5 else { return }
                        let reasonLen = Int(readUInt32(at: 1))
                        guard rxBuffer.count >= 5 + reasonLen else { return }
                        let reasonData = rxBuffer.subdata(in: (rxBuffer.startIndex + 5)..<(rxBuffer.startIndex + 5 + reasonLen))
                        let reason = String(data: reasonData, encoding: .utf8) ?? "未知原因"
                        failConnection("服务端拒绝握手: \(reason)")
                        return
                    }
                    guard rxBuffer.count >= 1 + count else { return }
                    var types: [UInt8] = []
                    for i in 0..<count {
                        types.append(rxBuffer[rxBuffer.startIndex + 1 + i])
                    }
                    rxBuffer.removeFirst(1 + count)
                    let desc = types.map { Self.describeSecurityType($0) }.joined(separator: ", ")
                    logTest("✅ 服务端支持的认证方式: [\(desc)]")
                    selectSecurityType(from: types)
                    madeProgress = true
                }

            case .waitingVNCAuthChallenge:
                // Security Type 2: 16 字节 DES Challenge
                guard rxBuffer.count >= 16 else { return }
                let challenge = Array(rxBuffer.prefix(16))
                rxBuffer.removeFirst(16)
                logTest("正在发送标准 VNC 密码挑战应答 (Type 2 DES)...")
                let response = encryptVNCChallenge(challenge: challenge, password: config.password)
                sendBytes(response)
                state = .waitingSecurityResult
                madeProgress = true

            case .waitingARDAuthChallenge:
                // Security Type 30 (macOS 注册用户 Apple Remote Desktop DH + AES-128-ECB 认证)
                // 前 4 字节: generator (2 bytes) + keyLength (2 bytes)
                guard rxBuffer.count >= 4 else { return }
                let generator = readUInt16(at: 0)
                let keyLen = Int(readUInt16(at: 2))
                guard keyLen > 0 && keyLen <= 1024 else {
                    failConnection("ARD DH 密钥长度异常: \(keyLen)")
                    return
                }
                // 需要收齐 4 + keyLen (prime) + keyLen (serverPublicKey) 字节
                guard rxBuffer.count >= 4 + keyLen * 2 else { return }

                let pStart = rxBuffer.startIndex + 4
                let pEnd = pStart + keyLen
                let sEnd = pEnd + keyLen
                let primeBytes = Array(rxBuffer[pStart..<pEnd])
                let serverPubBytes = Array(rxBuffer[pEnd..<sEnd])
                rxBuffer.removeFirst(4 + keyLen * 2)

                let user = config.username.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !user.isEmpty else {
                    failConnection("服务端要求「注册用户」认证 (Type 30)，请填写 macOS 用户名与密码")
                    return
                }

                logTest("正在执行 macOS 注册用户 DH 密钥协商与 AES-128 认证 (用户: \(user), DH-\(keyLen * 8)bit)...")
                guard let ardResponse = computeARDAuthResponse(
                    generator: generator,
                    keyLength: keyLen,
                    prime: primeBytes,
                    serverPublicKey: serverPubBytes,
                    username: user,
                    password: config.password
                ) else {
                    failConnection("生成 ARD 认证报文失败")
                    return
                }

                sendBytes(ardResponse)
                state = .waitingSecurityResult
                madeProgress = true

            case .waitingSecurityResult:
                guard rxBuffer.count >= 4 else { return }
                let status = readUInt32(at: 0)
                rxBuffer.removeFirst(4)
                if status == 0 {
                    logTest("✅ 身份认证通过！正在请求远程桌面信息...")
                    // 发送 ClientInit (shared = 1，允许多个客户端共享桌面)
                    sendBytes([1])
                    state = .waitingServerInit
                    madeProgress = true
                } else {
                    // RFB 3.8 在认证失败时可能会紧跟一个 4 字节长度的错误原因字符串
                    var errReason = "用户名或密码不正确（若连接的是本机或另一台 Mac，请确认使用的是该 Mac 的系统登录用户名与开机密码）"
                    if minorVersion >= 8 && rxBuffer.count >= 4 {
                        let rLen = Int(readUInt32(at: 0))
                        if rLen > 0 && rLen < 500 && rxBuffer.count >= 4 + rLen {
                            let rData = rxBuffer.subdata(in: (rxBuffer.startIndex + 4)..<(rxBuffer.startIndex + 4 + rLen))
                            if let str = String(data: rData, encoding: .utf8), !str.isEmpty {
                                errReason = str
                            }
                        }
                    }
                    failConnection("认证被拒绝: \(errReason)")
                    return
                }

            case .waitingServerInit:
                guard rxBuffer.count >= 24 else { return }
                let width = Int(readUInt16(at: 0))
                let height = Int(readUInt16(at: 2))
                let nameLen = Int(readUInt32(at: 20))
                guard nameLen >= 0 && nameLen < 4096 else {
                    failConnection("ServerInit 桌面名称长度异常: \(nameLen)")
                    return
                }
                guard rxBuffer.count >= 24 + nameLen else { return }

                let nameData = rxBuffer.subdata(in: (rxBuffer.startIndex + 24)..<(rxBuffer.startIndex + 24 + nameLen))
                let desktopName = String(data: nameData, encoding: .utf8) ?? "\(config.host):\(config.port)"
                rxBuffer.removeFirst(24 + nameLen)

                self.fbWidth = max(width, 1)
                self.fbHeight = max(height, 1)
                self.framebuffer = [UInt8](repeating: 0, count: self.fbWidth * self.fbHeight * 4)

                logTest("🎉 远程桌面握手成功: \"\(desktopName)\" (分辨率 \(width)×\(height))")

                // 如果当前是点击了「测试连接」按钮，到此已 100% 验证连通性与账号密码，直接返回成功报告！
                if let complete = testCompletion {
                    complete(
                        VNCConnectionTestResult(
                            success: true,
                            summary: "连接与认证成功！远程桌面：\(desktopName) (\(width)×\(height))",
                            details: testLogs,
                            remoteDesktopName: desktopName,
                            remoteResolution: CGSize(width: width, height: height)
                        )
                    )
                    stop()
                    return
                }

                onServerNameReceived?(desktopName)
                onStatusChanged?("已连接 \(desktopName) (\(width)×\(height))")

                sendSetPixelFormat32BGRA()
                sendSetEncodings()
                state = .streaming
                sendFramebufferUpdateRequest(incremental: false)
                madeProgress = true

            case .streaming:
                madeProgress = processStreamingMessage()
            }
        }
    }

    private static func describeSecurityType(_ type: UInt8) -> String {
        switch type {
        case 1:  return "Type 1 (免密)"
        case 2:  return "Type 2 (标准 VNC 密码)"
        case 30: return "Type 30 (macOS 注册用户 ARD)"
        case 33: return "Type 33 (Apple 加密连接)"
        case 35: return "Type 35 (Apple 扩展认证)"
        case 36: return "Type 36 (Apple SRP 认证)"
        default: return "Type \(type)"
        }
    }

    private func handleRFB33SecurityType(_ secType: UInt32) {
        if secType == 1 {
            negotiatedSecurityType = 1
            sendBytes([1])
            state = .waitingServerInit
        } else if secType == 2 {
            negotiatedSecurityType = 2
            state = .waitingVNCAuthChallenge
        } else {
            failConnection("不支持的 RFB 3.3 安全类型: \(secType)")
        }
    }

    /// 根据用户选择的登录方式与服务端支持列表智能协商安全类型
    private func selectSecurityType(from types: [UInt8]) {
        // 1. 若用户选择了「注册用户 (用户名 + 密码)」或填写了用户名，且服务端支持 Type 30 (macOS ARD)
        if (config.authMode == .registeredUser || !config.username.isEmpty) && types.contains(30) {
            negotiatedSecurityType = 30
            sendBytes([30])
            state = .waitingARDAuthChallenge
            return
        }

        // 2. 若用户选择了「标准 VNC 密码」且服务端支持 Type 2
        if config.authMode == .vncPassword && types.contains(2) {
            negotiatedSecurityType = 2
            sendBytes([2])
            state = .waitingVNCAuthChallenge
            return
        }

        // 3. 若用户选择了「免密连接」且服务端支持 Type 1
        if config.authMode == .none && types.contains(1) {
            negotiatedSecurityType = 1
            sendBytes([1])
            state = (minorVersion >= 8) ? .waitingSecurityResult : .waitingServerInit
            if minorVersion < 8 { sendBytes([1]) }
            return
        }

        // 4. 智能回退：按服务端支持列表自动匹配
        if types.contains(30) {
            negotiatedSecurityType = 30
            sendBytes([30])
            state = .waitingARDAuthChallenge
        } else if types.contains(2) {
            negotiatedSecurityType = 2
            sendBytes([2])
            state = .waitingVNCAuthChallenge
        } else if types.contains(1) {
            negotiatedSecurityType = 1
            sendBytes([1])
            state = (minorVersion >= 8) ? .waitingSecurityResult : .waitingServerInit
            if minorVersion < 8 { sendBytes([1]) }
        } else {
            failConnection("服务端仅支持安全类型 \(types)，请尝试使用「调用系统屏幕共享打开」")
        }
    }

    // MARK: - macOS 注册用户认证 (RFB Security Type 30: Diffie-Hellman + MD5 + AES-128-ECB)

    private func computeARDAuthResponse(
        generator: UInt16,
        keyLength: Int,
        prime: [UInt8],
        serverPublicKey: [UInt8],
        username: String,
        password: String
    ) -> [UInt8]? {
        // 1. 生成 keyLength 字节的随机客户端私钥 a
        var privateKey = [UInt8](repeating: 0, count: keyLength)
        _ = SecRandomCopyBytes(kSecRandomDefault, keyLength, &privateKey)
        // 确保最高位非 0 且小于 prime
        privateKey[0] &= 0x7F
        privateKey[0] |= 0x01

        let gBytes: [UInt8] = [UInt8((generator >> 8) & 0xFF), UInt8(generator & 0xFF)]

        // 2. 计算 clientPublicKey = g^a mod p 与 sharedSecret = serverPublicKey^a mod p
        let clientPub = BigModMath.modPow(base: gBytes, exponent: privateKey, modulus: prime, outputLength: keyLength)
        let sharedSecret = BigModMath.modPow(base: serverPublicKey, exponent: privateKey, modulus: prime, outputLength: keyLength)

        // 3. 计算 aesKey = MD5(sharedSecret) (16 bytes)
        let aesKey = Array(Insecure.MD5.hash(data: Data(sharedSecret)))

        // 4. 构造 128 字节凭证块：前 64 字节为 username\0 + 随机填充，后 64 字节为 password\0 + 随机填充
        var credentialsBlock = [UInt8](repeating: 0, count: 128)
        _ = SecRandomCopyBytes(kSecRandomDefault, 128, &credentialsBlock)

        let userBytes = Array(username.utf8.prefix(63))
        for i in 0..<userBytes.count {
            credentialsBlock[i] = userBytes[i]
        }
        credentialsBlock[userBytes.count] = 0 // C-String '\0' 结尾

        let passBytes = Array(password.utf8.prefix(63))
        for i in 0..<passBytes.count {
            credentialsBlock[64 + i] = passBytes[i]
        }
        credentialsBlock[64 + passBytes.count] = 0 // C-String '\0' 结尾

        // 5. 使用 AES-128-ECB 加密 128 字节凭证块
        var encryptedCredentials = [UInt8](repeating: 0, count: 128)
        var numBytesEncrypted: size_t = 0
        let cryptStatus = credentialsBlock.withUnsafeBytes { inPtr in
            aesKey.withUnsafeBytes { keyPtr in
                encryptedCredentials.withUnsafeMutableBytes { outPtr in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES128),
                        CCOptions(kCCOptionECBMode),
                        keyPtr.baseAddress,
                        kCCKeySizeAES128,
                        nil,
                        inPtr.baseAddress,
                        128,
                        outPtr.baseAddress,
                        128,
                        &numBytesEncrypted
                    )
                }
            }
        }

        guard cryptStatus == kCCSuccess, numBytesEncrypted == 128 else {
            return nil
        }

        // 6. 返回 128 字节密文 + keyLength 字节客户端公钥
        var packet = encryptedCredentials
        packet.append(contentsOf: clientPub)
        return packet
    }

    // MARK: - 标准 VNC DES 挑战应答加密 (RFB Security Type 2)

    private func encryptVNCChallenge(challenge: [UInt8], password: String) -> [UInt8] {
        var keyBytes = [UInt8](repeating: 0, count: 8)
        let pwdBytes = Array(password.utf8)
        for i in 0..<min(8, pwdBytes.count) {
            keyBytes[i] = reverseBits(pwdBytes[i])
        }

        var encrypted = [UInt8](repeating: 0, count: 16)
        var numBytesEncrypted: size_t = 0

        for blockOffset in [0, 8] {
            let status = challenge.withUnsafeBytes { challengePtr in
                keyBytes.withUnsafeBytes { keyPtr in
                    encrypted.withUnsafeMutableBytes { outPtr in
                        CCCrypt(
                            CCOperation(kCCEncrypt),
                            CCAlgorithm(kCCAlgorithmDES),
                            CCOptions(kCCOptionECBMode),
                            keyPtr.baseAddress,
                            kCCKeySizeDES,
                            nil,
                            challengePtr.baseAddress!.advanced(by: blockOffset),
                            8,
                            outPtr.baseAddress!.advanced(by: blockOffset),
                            8,
                            &numBytesEncrypted
                        )
                    }
                }
            }
            if status != kCCSuccess {
                break
            }
        }
        return encrypted
    }

    private func reverseBits(_ byte: UInt8) -> UInt8 {
        var b = byte
        var r: UInt8 = 0
        for _ in 0..<8 {
            r = (r << 1) | (b & 1)
            b >>= 1
        }
        return r
    }

    // MARK: - 发送像素格式、编码与帧请求

    private func sendSetPixelFormat32BGRA() {
        let msg: [UInt8] = [
            0, 0, 0, 0,
            32, 24, 0, 1,
            0, 255, 0, 255, 0, 255,
            16, 8, 0,
            0, 0, 0
        ]
        sendBytes(msg)
    }

    private func sendSetEncodings() {
        // 支持 Zlib (6), CopyRect (1), Raw (0), DesktopSize (-223)
        var msg: [UInt8] = [2, 0, 0, 4]
        msg.append(contentsOf: [0, 0, 0, 6])             // Zlib = 6 (高压缩比低延迟，macOS Screen Sharing 原生支持)
        msg.append(contentsOf: [0, 0, 0, 1])             // CopyRect = 1
        msg.append(contentsOf: [0, 0, 0, 0])             // Raw = 0
        msg.append(contentsOf: [0xFF, 0xFF, 0xFF, 0x21]) // DesktopSize = -223
        sendBytes(msg)
    }

    private func sendFramebufferUpdateRequest(incremental: Bool) {
        guard !isStopped, state == .streaming else { return }
        pendingUpdateRequest = true
        let inc: UInt8 = incremental ? 1 : 0
        let wHi = UInt8((fbWidth >> 8) & 0xFF)
        let wLo = UInt8(fbWidth & 0xFF)
        let hHi = UInt8((fbHeight >> 8) & 0xFF)
        let hLo = UInt8(fbHeight & 0xFF)
        let msg: [UInt8] = [3, inc, 0, 0, 0, 0, wHi, wLo, hHi, hLo]
        sendBytes(msg)
    }

    // MARK: - 解析服务端流消息 (支持 Raw / CopyRect / Zlib / DesktopSize)

    private func processStreamingMessage() -> Bool {
        guard !rxBuffer.isEmpty else { return false }
        let msgType = rxBuffer[rxBuffer.startIndex]

        switch msgType {
        case 0: // FramebufferUpdate
            guard rxBuffer.count >= 4 else { return false }
            let numRects = Int(readUInt16(at: 2))
            var offset = 4

            // 第一遍：预检 rxBuffer 是否已收齐本帧所有矩形块
            for _ in 0..<numRects {
                guard rxBuffer.count >= offset + 12 else { return false }
                let rw = Int(readUInt16(at: offset + 4))
                let rh = Int(readUInt16(at: offset + 6))
                let encoding = Int32(bitPattern: readUInt32(at: offset + 8))
                offset += 12

                if encoding == 0 { // Raw
                    let byteCount = rw * rh * 4
                    guard rxBuffer.count >= offset + byteCount else { return false }
                    offset += byteCount
                } else if encoding == 1 { // CopyRect
                    guard rxBuffer.count >= offset + 4 else { return false }
                    offset += 4
                } else if encoding == 6 { // Zlib
                    guard rxBuffer.count >= offset + 4 else { return false }
                    let zLen = Int(readUInt32(at: offset))
                    guard rxBuffer.count >= offset + 4 + zLen else { return false }
                    offset += 4 + zLen
                } else if encoding == -223 { // DesktopSize
                    // 0 bytes
                } else {
                    return false
                }
            }

            // 第二遍：将收齐的所有矩形块渲染至 framebuffer
            var applyOffset = 4
            for _ in 0..<numRects {
                let rx = Int(readUInt16(at: applyOffset))
                let ry = Int(readUInt16(at: applyOffset + 2))
                let rw = Int(readUInt16(at: applyOffset + 4))
                let rh = Int(readUInt16(at: applyOffset + 6))
                let encoding = Int32(bitPattern: readUInt32(at: applyOffset + 8))
                applyOffset += 12

                if encoding == 0 {
                    applyRawRect(x: rx, y: ry, w: rw, h: rh, dataOffset: applyOffset)
                    applyOffset += rw * rh * 4
                } else if encoding == 1 {
                    let srcX = Int(readUInt16(at: applyOffset))
                    let srcY = Int(readUInt16(at: applyOffset + 2))
                    applyCopyRect(x: rx, y: ry, w: rw, h: rh, srcX: srcX, srcY: srcY)
                    applyOffset += 4
                } else if encoding == 6 {
                    let zLen = Int(readUInt32(at: applyOffset))
                    applyZlibRect(x: rx, y: ry, w: rw, h: rh, compressedOffset: applyOffset + 4, compressedLength: zLen)
                    applyOffset += 4 + zLen
                } else if encoding == -223 {
                    if rw > 0 && rh > 0 && (rw != fbWidth || rh != fbHeight) {
                        fbWidth = rw
                        fbHeight = rh
                        framebuffer = [UInt8](repeating: 0, count: fbWidth * fbHeight * 4)
                    }
                }
            }

            rxBuffer.removeFirst(applyOffset)
            pendingUpdateRequest = false
            emitCurrentFrameImage()

            let interval = 1.0 / Double(max(targetFPS, 1))
            queue.asyncAfter(deadline: .now() + interval) { [weak self] in
                guard let self = self, !self.isStopped, !self.isPaused else { return }
                self.sendFramebufferUpdateRequest(incremental: true)
            }
            return true

        case 1: // SetColourMapEntries
            guard rxBuffer.count >= 6 else { return false }
            let numColors = Int(readUInt16(at: 4))
            let totalLen = 6 + numColors * 6
            guard rxBuffer.count >= totalLen else { return false }
            rxBuffer.removeFirst(totalLen)
            return true

        case 2: // Bell
            rxBuffer.removeFirst(1)
            return true

        case 3: // ServerCutText
            guard rxBuffer.count >= 8 else { return false }
            let textLen = Int(readUInt32(at: 4))
            guard rxBuffer.count >= 8 + textLen else { return false }
            rxBuffer.removeFirst(8 + textLen)
            return true

        default:
            return false
        }
    }

    private func applyRawRect(x: Int, y: Int, w: Int, h: Int, dataOffset: Int) {
        guard w > 0, h > 0, fbWidth > 0, fbHeight > 0 else { return }
        let rowBytes = w * 4

        rxBuffer.withUnsafeBytes { rawBuf in
            guard let basePtr = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            writePixelsToFramebuffer(srcPtr: basePtr.advanced(by: dataOffset), x: x, y: y, w: w, h: h, srcRowBytes: rowBytes)
        }
    }

    private func applyZlibRect(x: Int, y: Int, w: Int, h: Int, compressedOffset: Int, compressedLength: Int) {
        guard w > 0, h > 0, compressedLength > 0, fbWidth > 0, fbHeight > 0 else { return }
        if !isZStreamInitialized {
            memset(&zStream, 0, MemoryLayout<z_stream>.size)
            let initRes = inflateInit_(&zStream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
            guard initRes == Z_OK else { return }
            isZStreamInitialized = true
        }

        let expectedBytes = w * h * 4
        var decompressed = [UInt8](repeating: 0, count: expectedBytes)

        rxBuffer.withUnsafeBytes { rawBuf in
            guard let basePtr = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let compressedPtr = UnsafeMutablePointer<Bytef>(mutating: basePtr.advanced(by: compressedOffset))

            decompressed.withUnsafeMutableBufferPointer { outBuf in
                guard let outBase = outBuf.baseAddress else { return }
                zStream.next_in = compressedPtr
                zStream.avail_in = uInt(compressedLength)
                zStream.next_out = outBase
                zStream.avail_out = uInt(expectedBytes)

                _ = inflate(&zStream, Z_SYNC_FLUSH)
            }
        }

        decompressed.withUnsafeBufferPointer { decPtr in
            guard let srcBase = decPtr.baseAddress else { return }
            writePixelsToFramebuffer(srcPtr: srcBase, x: x, y: y, w: w, h: h, srcRowBytes: w * 4)
        }
    }

    private func writePixelsToFramebuffer(srcPtr: UnsafePointer<UInt8>, x: Int, y: Int, w: Int, h: Int, srcRowBytes: Int) {
        framebuffer.withUnsafeMutableBufferPointer { fbPtr in
            guard let dstBase = fbPtr.baseAddress else { return }
            for row in 0..<h {
                let dstY = y + row
                guard dstY >= 0 && dstY < fbHeight else { continue }
                let clampedW = min(w, fbWidth - x)
                guard x >= 0 && clampedW > 0 else { continue }

                let srcRowPtr = srcPtr.advanced(by: row * srcRowBytes)
                let dstRowPtr = dstBase.advanced(by: (dstY * fbWidth + x) * 4)
                memcpy(dstRowPtr, srcRowPtr, clampedW * 4)
                for col in 0..<clampedW {
                    dstRowPtr[col * 4 + 3] = 255
                }
            }
        }
    }

    private func applyCopyRect(x: Int, y: Int, w: Int, h: Int, srcX: Int, srcY: Int) {
        guard w > 0, h > 0, fbWidth > 0, fbHeight > 0 else { return }
        let copyBuf = framebuffer
        copyBuf.withUnsafeBufferPointer { srcPtr in
            framebuffer.withUnsafeMutableBufferPointer { dstPtr in
                guard let sBase = srcPtr.baseAddress, let dBase = dstPtr.baseAddress else { return }
                for row in 0..<h {
                    let sy = srcY + row
                    let dy = y + row
                    guard sy >= 0, sy < fbHeight, dy >= 0, dy < fbHeight else { continue }
                    let clampedW = min(w, min(fbWidth - x, fbWidth - srcX))
                    guard x >= 0, srcX >= 0, clampedW > 0 else { continue }
                    memcpy(
                        dBase.advanced(by: (dy * fbWidth + x) * 4),
                        sBase.advanced(by: (sy * fbWidth + srcX) * 4),
                        clampedW * 4
                    )
                }
            }
        }
    }

    private func emitCurrentFrameImage() {
        let w = fbWidth
        let h = fbHeight
        guard w > 0, h > 0, framebuffer.count == w * h * 4 else { return }

        let data = Data(framebuffer)
        guard let provider = CGDataProvider(data: data as CFData) else { return }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue

        guard let cgImage = CGImage(
            width: w,
            height: h,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else { return }

        let size = CGSize(width: w, height: h)
        let image = NSImage(cgImage: cgImage, size: size)
        onFrameUpdated?(image, size)
    }

    // MARK: - 反向交互：向远程 VNC 服务端发送鼠标点击、移动、滚轮与键盘事件

    func sendMouseClick(normalizedPoint: CGPoint, isRightClick: Bool, clickCount: Int) {
        queue.async {
            guard self.state == .streaming, self.fbWidth > 0, self.fbHeight > 0 else { return }
            let x = UInt16(min(max(normalizedPoint.x, 0.0), 1.0) * CGFloat(self.fbWidth - 1))
            let y = UInt16(min(max(normalizedPoint.y, 0.0), 1.0) * CGFloat(self.fbHeight - 1))
            let buttonBit: UInt8 = isRightClick ? 0x04 : 0x01

            let loops = max(clickCount, 1)
            for _ in 0..<loops {
                self.sendPointerPacket(buttonMask: buttonBit, x: x, y: y)
                self.sendPointerPacket(buttonMask: 0, x: x, y: y)
            }
        }
    }

    func sendMouseScroll(normalizedPoint: CGPoint, deltaX: Int32, deltaY: Int32) {
        queue.async {
            guard self.state == .streaming, self.fbWidth > 0, self.fbHeight > 0 else { return }
            let x = UInt16(min(max(normalizedPoint.x, 0.0), 1.0) * CGFloat(self.fbWidth - 1))
            let y = UInt16(min(max(normalizedPoint.y, 0.0), 1.0) * CGFloat(self.fbHeight - 1))

            if deltaY != 0 {
                let mask: UInt8 = deltaY > 0 ? 0x08 : 0x10
                self.sendPointerPacket(buttonMask: mask, x: x, y: y)
                self.sendPointerPacket(buttonMask: 0, x: x, y: y)
            }
            if deltaX != 0 {
                let mask: UInt8 = deltaX > 0 ? 0x20 : 0x40
                self.sendPointerPacket(buttonMask: mask, x: x, y: y)
                self.sendPointerPacket(buttonMask: 0, x: x, y: y)
            }
        }
    }

    func sendKeyEvent(keyCode: UInt16, characters: String?, isDown: Bool) {
        queue.async {
            guard self.state == .streaming else { return }
            let keysym = Self.x11Keysym(forKeyCode: keyCode, characters: characters)
            guard keysym > 0 else { return }
            let downFlag: UInt8 = isDown ? 1 : 0
            let k3 = UInt8((keysym >> 24) & 0xFF)
            let k2 = UInt8((keysym >> 16) & 0xFF)
            let k1 = UInt8((keysym >> 8) & 0xFF)
            let k0 = UInt8(keysym & 0xFF)
            self.sendBytes([4, downFlag, 0, 0, k3, k2, k1, k0])
        }
    }

    private func sendPointerPacket(buttonMask: UInt8, x: UInt16, y: UInt16) {
        let xHi = UInt8((x >> 8) & 0xFF)
        let xLo = UInt8(x & 0xFF)
        let yHi = UInt8((y >> 8) & 0xFF)
        let yLo = UInt8(y & 0xFF)
        sendBytes([5, buttonMask, xHi, xLo, yHi, yLo])
    }

    private static func x11Keysym(forKeyCode keyCode: UInt16, characters: String?) -> UInt32 {
        switch keyCode {
        case 36, 76: return 0xFF0D
        case 51:     return 0xFF08
        case 48:     return 0xFF09
        case 53:     return 0xFF1B
        case 123:    return 0xFF51
        case 126:    return 0xFF52
        case 124:    return 0xFF53
        case 125:    return 0xFF54
        case 117:    return 0xFFFF
        default:
            if let scalar = characters?.unicodeScalars.first, scalar.value >= 0x20 && scalar.value <= 0x7E {
                return scalar.value
            }
            return 0
        }
    }

    private func sendBytes(_ bytes: [UInt8]) {
        connection?.send(content: Data(bytes), completion: .contentProcessed { _ in })
    }

    private func readUInt16(at offset: Int) -> UInt16 {
        let idx = rxBuffer.startIndex + offset
        let b0 = UInt16(rxBuffer[idx])
        let b1 = UInt16(rxBuffer[idx + 1])
        return (b0 << 8) | b1
    }

    private func readUInt32(at offset: Int) -> UInt32 {
        let idx = rxBuffer.startIndex + offset
        let b0 = UInt32(rxBuffer[idx])
        let b1 = UInt32(rxBuffer[idx + 1])
        let b2 = UInt32(rxBuffer[idx + 2])
        let b3 = UInt32(rxBuffer[idx + 3])
        return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
    }
}

// MARK: - 纯 Swift 高精度大整数模幂运算器 (用于 macOS ARD Security Type 30 1024-bit Diffie-Hellman 密钥交换)

enum BigModMath {
    /// 计算 (base ^ exponent) mod modulus，使用小端序 32-bit 肢 (Limb) 数组，并以固定字节长度的大端序字节数组输出
    static func modPow(base: [UInt8], exponent: [UInt8], modulus: [UInt8], outputLength: Int) -> [UInt8] {
        let modLimbs = trim(bytesToLimbs(modulus))
        guard !modLimbs.isEmpty, !(modLimbs.count == 1 && modLimbs[0] == 0) else {
            return [UInt8](repeating: 0, count: outputLength)
        }

        var result: [UInt32] = [1]
        var b = rem(bytesToLimbs(base), modLimbs)

        // 从指数的最低比特位向最高比特位扫描 (Right-to-Left Binary Exponentiation)
        for byteIndex in stride(from: exponent.count - 1, through: 0, by: -1) {
            let byte = exponent[byteIndex]
            for bit in 0..<8 {
                if ((byte >> bit) & 1) == 1 {
                    result = mulMod(result, b, modLimbs)
                }
                b = mulMod(b, b, modLimbs)
            }
        }

        return limbsToBytes(result, fixedLength: outputLength)
    }

    private static func bytesToLimbs(_ bytes: [UInt8]) -> [UInt32] {
        var limbs: [UInt32] = []
        var i = bytes.count
        while i > 0 {
            let start = max(0, i - 4)
            var limb: UInt32 = 0
            for j in start..<i {
                limb = (limb << 8) | UInt32(bytes[j])
            }
            limbs.append(limb)
            i = start
        }
        return trim(limbs)
    }

    private static func limbsToBytes(_ limbs: [UInt32], fixedLength: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: fixedLength)
        for byteIdx in 0..<fixedLength {
            let limbIdx = byteIdx / 4
            let shift = (byteIdx % 4) * 8
            if limbIdx < limbs.count {
                out[fixedLength - 1 - byteIdx] = UInt8((limbs[limbIdx] >> shift) & 0xFF)
            }
        }
        return out
    }

    private static func trim(_ a: [UInt32]) -> [UInt32] {
        var res = a
        while res.count > 1 && res.last == 0 {
            res.removeLast()
        }
        return res.isEmpty ? [0] : res
    }

    private static func compare(_ a: [UInt32], _ b: [UInt32]) -> Int {
        let ta = trim(a)
        let tb = trim(b)
        if ta.count != tb.count {
            return ta.count > tb.count ? 1 : -1
        }
        for i in stride(from: ta.count - 1, through: 0, by: -1) {
            if ta[i] != tb[i] {
                return ta[i] > tb[i] ? 1 : -1
            }
        }
        return 0
    }

    private static func sub(_ a: [UInt32], _ b: [UInt32]) -> [UInt32] {
        var res = [UInt32](repeating: 0, count: a.count)
        var borrow: Int64 = 0
        for i in 0..<a.count {
            let av = Int64(a[i])
            let bv = i < b.count ? Int64(b[i]) : 0
            var diff = av - bv - borrow
            if diff < 0 {
                diff += (1 << 32)
                borrow = 1
            } else {
                borrow = 0
            }
            res[i] = UInt32(diff & 0xFFFF_FFFF)
        }
        return trim(res)
    }

    private static func mulMod(_ a: [UInt32], _ b: [UInt32], _ m: [UInt32]) -> [UInt32] {
        if (a.count == 1 && a[0] == 0) || (b.count == 1 && b[0] == 0) {
            return [0]
        }
        var prod = [UInt32](repeating: 0, count: a.count + b.count)
        for i in 0..<a.count {
            var carry: UInt64 = 0
            let ai = UInt64(a[i])
            for j in 0..<b.count {
                let cur = UInt64(prod[i + j]) + ai * UInt64(b[j]) + carry
                prod[i + j] = UInt32(cur & 0xFFFF_FFFF)
                carry = cur >> 32
            }
            prod[i + b.count] = UInt32(carry & 0xFFFF_FFFF)
        }
        return rem(trim(prod), m)
    }

    /// 二进制位移减法求余 (Bitwise Shift-Subtract Modulo)
    private static func rem(_ a: [UInt32], _ m: [UInt32]) -> [UInt32] {
        let ta = trim(a)
        let tm = trim(m)
        if compare(ta, tm) < 0 {
            return ta
        }

        let totalBits = ta.count * 32
        var r: [UInt32] = [0]

        for bitPos in stride(from: totalBits - 1, through: 0, by: -1) {
            let limbIdx = bitPos / 32
            let bitOff = bitPos % 32
            let bit = (ta[limbIdx] >> bitOff) & 1

            // r = (r << 1) | bit
            var carry: UInt32 = bit
            for i in 0..<r.count {
                let nextCarry = r[i] >> 31
                r[i] = (r[i] << 1) | carry
                carry = nextCarry
            }
            if carry != 0 {
                r.append(carry)
            }
            if r.count > 1 && r.last == 0 {
                r.removeLast()
            }

            if compare(r, tm) >= 0 {
                r = sub(r, tm)
            }
        }
        return trim(r)
    }
}
