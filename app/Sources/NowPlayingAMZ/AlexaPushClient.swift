import Foundation
import Security

enum AlexaPushEvent: Equatable {
    case connected
    case disconnected(willRetry: Bool, reason: String?)
    case audioPlayerStateChange(serialNumber: String, state: String)
    case mediaChange(serialNumber: String)
    case mediaQueueChange(serialNumber: String)
    case mediaProgressChange(serialNumber: String, progressMs: Int, lengthMs: Int?)
    case volumeChange(serialNumber: String, volume: Int, isMuted: Bool)
    case contentFocusChange(serialNumber: String)
}

/// Native Swift implementation of Amazon's Alexa WS-MQTT (`dp-gw-na`) real-time push protocol.
/// Supports both `A:F` (binary header, signed with `mac_dms` RSA-SHA256) and `A:H` (ASCII header) framing.
final class AlexaPushClient: NSObject, URLSessionWebSocketDelegate {
    enum ProtocolVariant: String {
        case af = "A:F"
        case ah = "A:H"
    }

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private var session: URLSession!
    private var webSocketTask: URLSessionWebSocketTask?
    private var credentials: AlexaCredentials?
    private var onEvent: ((AlexaPushEvent) -> Void)?

    private var protocolVariant: ProtocolVariant = .af
    private var messageId: UInt32 = UInt32.random(in: 1_000_000...999_999_999)
    private var msgCounter = 0
    private var isStopped = true
    private var isConnectionActive = false
    private var errorRetryCounter = 0

    private var receiveTask: Task<Void, Never>?
    private var initTimeoutTask: Task<Void, Never>?
    private var pingLoopTask: Task<Void, Never>?
    private var pongTimeoutTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?

    private var isDebugEnabled: Bool {
        ProcessInfo.processInfo.environment["DEBUG_ALEXA_PUSH"] == "1"
    }

    private func debugLog(_ message: String) {
        if isDebugEnabled {
            fputs("[AlexaPush] \(message)\n", stderr)
        }
    }

    override init() {
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        self.session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func start(credentials: AlexaCredentials, onEvent: @escaping (AlexaPushEvent) -> Void) {
        stop()
        self.credentials = credentials
        self.onEvent = onEvent
        self.isStopped = false
        self.errorRetryCounter = 0
        connectNow()
    }

    func stop() {
        isStopped = true
        isConnectionActive = false
        cancelTimers()
        receiveTask?.cancel()
        receiveTask = nil
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
    }

    // MARK: - Connection Lifecycle

    private func connectNow() {
        guard !isStopped, let creds = credentials else { return }
        cancelTimers()
        receiveTask?.cancel()
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil

        msgCounter = 0
        isConnectionActive = false

        let request: URLRequest
        do {
            if let macDms = creds.macDms, !macDms.adpToken.isEmpty, !macDms.devicePrivateKey.isEmpty {
                protocolVariant = .af
                request = try buildType2Request(credentials: creds, macDms: macDms)
            } else {
                protocolVariant = .ah
                request = try buildType1Request(credentials: creds)
            }
        } catch {
            scheduleReconnect(reason: "Failed to build push request: \(error.localizedDescription)")
            return
        }

        let task = session.webSocketTask(with: request)
        self.webSocketTask = task
        task.resume()

        // Timeout if handshake + initial PON doesn't complete within 30s
        initTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard !Task.isCancelled, let self, !self.isConnectionActive else { return }
            self.handleDisconnect(reason: "Initialization timeout")
        }

        startReceiveLoop(for: task)
    }

    private func buildType2Request(credentials: AlexaCredentials, macDms: MacDmsTokens) throws -> URLRequest {
        let hostSuffix = (credentials.amazonPage == "amazon.com") ? "-js.amazon.com" : ".\(credentials.amazonPage)"
        guard let url = URL(string: "wss://dp-gw-na\(hostSuffix)/tcomm/") else {
            throw AlexaAPIError.invalidURL
        }

        let signature = try Self.createRequestSignature(
            method: "GET",
            path: "/tcomm/",
            body: "",
            adpToken: macDms.adpToken,
            privateKeyBase64: macDms.devicePrivateKey
        )

        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("https://alexa.\(credentials.amazonPage)", forHTTPHeaderField: "Origin")
        req.setValue("no-cache", forHTTPHeaderField: "Pragma")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        req.setValue(credentials.localCookie, forHTTPHeaderField: "Cookie")
        req.setValue("A:F;A:H", forHTTPHeaderField: "x-dp-comm-tuning")
        req.setValue("ClientInitiated;1", forHTTPHeaderField: "x-dp-reason")
        req.setValue("Regular", forHTTPHeaderField: "x-dp-tcomm-purpose")
        req.setValue("-2019514039", forHTTPHeaderField: "x-dp-obfuscatedBssid")
        req.setValue("2.2.443692.0", forHTTPHeaderField: "x-dp-tcomm-versionName")
        req.setValue(signature, forHTTPHeaderField: "x-adp-signature")
        req.setValue(macDms.adpToken, forHTTPHeaderField: "x-adp-token")
        req.setValue("SHA256WithRSA:1.0", forHTTPHeaderField: "x-adp-alg")
        return req
    }

    private func buildType1Request(credentials: AlexaCredentials) throws -> URLRequest {
        let cookieMap = AlexaAuthManager.parseCookieString(credentials.localCookie)
        let ubid = cookieMap.first(where: { $0.key.hasPrefix("ubid-") })?.value ?? credentials.deviceSerial
        let urlTime = Int(Date().timeIntervalSince1970 * 1000)
        let hostSuffix = (credentials.amazonPage == "amazon.com") ? "-js.amazon.com" : ".\(credentials.amazonPage)"
        guard let url = URL(string: "wss://dp-gw-na\(hostSuffix)/?x-amz-device-type=ALEGCNGL9K0HM&x-amz-device-serial=\(ubid)-\(urlTime)") else {
            throw AlexaAPIError.invalidURL
        }

        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("https://alexa.\(credentials.amazonPage)", forHTTPHeaderField: "Origin")
        req.setValue("no-cache", forHTTPHeaderField: "Pragma")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        req.setValue(credentials.localCookie, forHTTPHeaderField: "Cookie")
        return req
    }

    // MARK: - URLSessionWebSocketDelegate

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        guard webSocketTask === self.webSocketTask, !isStopped else { return }
        if credentials?.macDms == nil {
            let initMsg = Data("0x99d4f71a 0x0000001d A:HTUNE".utf8)
            Task { [weak self] in
                await self?.sendBinary(initMsg, on: webSocketTask)
            }
        }
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        guard webSocketTask === self.webSocketTask else { return }
        let reasonText = reason.flatMap { String(data: $0, encoding: .utf8) }
        if closeCode.rawValue == 4001 {
            isStopped = true
            isConnectionActive = false
            cancelTimers()
            onEvent?(.disconnected(willRetry: false, reason: reasonText ?? "Cookie invalid"))
            return
        }
        handleDisconnect(reason: reasonText)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard task === self.webSocketTask else { return }
        if let error {
            handleDisconnect(reason: error.localizedDescription)
        }
    }

    // MARK: - Receive & Handshake Loop

    private func startReceiveLoop(for task: URLSessionWebSocketTask) {
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    guard let self, !self.isStopped, task === self.webSocketTask else { break }
                    let rawData: Data
                    switch message {
                    case .data(let d):
                        rawData = d
                    case .string(let s):
                        rawData = Data(s.utf8)
                    @unknown default:
                        continue
                    }
                    await self.handleIncomingFrame(rawData, on: task)
                } catch {
                    guard let self, !self.isStopped, task === self.webSocketTask else { break }
                    self.handleDisconnect(reason: error.localizedDescription)
                    break
                }
            }
        }
    }

    private func handleIncomingFrame(_ data: Data, on task: URLSessionWebSocketTask) async {
        let parsed = Self.parseIncomingMessage(data, variant: protocolVariant)
        debugLog("frame(\(msgCounter)) bytes=\(data.count) service=\(parsed.service) proto=\(parsed.protocolName ?? "-") pong=\(parsed.isPong) cmd=\(parsed.command ?? "-")")

        if msgCounter == 0 {
            if let detected = parsed.protocolName, let variant = ProtocolVariant(rawValue: detected) {
                protocolVariant = variant
            } else {
                protocolVariant = (credentials?.macDms != nil) ? .af : .ah
            }

            if protocolVariant == .af {
                let tuneMsg = Data(#"0xfe88bc52 0x0000009c {"protocolName":"A:F","parameters":{"AlphaProtocolHandler.receiveWindowSize":"16","AlphaProtocolHandler.maxFragmentSize":"16000"}}TUNE"#.utf8)
                await sendBinary(tuneMsg, on: task)
                try? await Task.sleep(nanoseconds: 50_000_000)

                messageId &+= 1
                let regMsg = Self.encodeGWRegisterAF(messageId: messageId)
                await sendBinary(regMsg, on: task)
                msgCounter += 1
            } else {
                let tuneMsg = Data(#"0xa6f6a951 0x0000009c {"protocolName":"A:H","parameters":{"AlphaProtocolHandler.receiveWindowSize":"16","AlphaProtocolHandler.maxFragmentSize":"16000"}}TUNE"#.utf8)
                await sendBinary(tuneMsg, on: task)
                try? await Task.sleep(nanoseconds: 50_000_000)

                messageId &+= 1
                let handshakeMsg = Self.encodeGWHandshakeAH(messageId: messageId)
                await sendBinary(handshakeMsg, on: task)
            }
        }

        if msgCounter == 1 {
            if protocolVariant == .ah {
                messageId &+= 1
                let regMsg = Self.encodeGWRegisterAH(messageId: messageId)
                await sendBinary(regMsg, on: task)
            }
            startPingLoop(on: task)
        }

        msgCounter += 1
        guard msgCounter >= 3 else { return }

        if parsed.isPong {
            initTimeoutTask?.cancel()
            initTimeoutTask = nil
            pongTimeoutTask?.cancel()
            pongTimeoutTask = nil
            errorRetryCounter = 0

            if !isConnectionActive {
                isConnectionActive = true
                onEvent?(.connected)
            }
            return
        }

        if let command = parsed.command, let payload = parsed.payload {
            if let event = Self.mapCommandToEvent(command: command, payload: payload) {
                onEvent?(event)
            }
        }
    }

    private func startPingLoop(on task: URLSessionWebSocketTask) {
        pingLoopTask?.cancel()
        pingLoopTask = Task { [weak self] in
            // Initial ping after 100ms to complete handshake
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard !Task.isCancelled, let self, task === self.webSocketTask else { return }

            self.messageId &+= 1
            let firstPing = Self.encodePing(variant: self.protocolVariant, messageId: self.messageId)
            await self.sendBinary(firstPing, on: task)

            // Subsequent keepalive pings every 180s
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 180_000_000_000)
                guard !Task.isCancelled, task === self.webSocketTask else { break }

                self.messageId &+= 1
                let ping = Self.encodePing(variant: self.protocolVariant, messageId: self.messageId)
                await self.sendBinary(ping, on: task)

                self.pongTimeoutTask?.cancel()
                self.pongTimeoutTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                    guard !Task.isCancelled, let self else { return }
                    self.handleDisconnect(reason: "Pong timeout")
                }
            }
        }
    }

    private func sendBinary(_ data: Data, on task: URLSessionWebSocketTask) async {
        do {
            try await task.send(.data(data))
            debugLog("sent bytes=\(data.count)")
        } catch {
            debugLog("send error: \(error.localizedDescription)")
            if task === self.webSocketTask {
                handleDisconnect(reason: error.localizedDescription)
            }
        }
    }

    private func handleDisconnect(reason: String?) {
        debugLog("disconnect: \(reason ?? "none")")
        let wasActive = isConnectionActive
        isConnectionActive = false
        cancelTimers()
        receiveTask?.cancel()
        receiveTask = nil
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil

        guard !isStopped else { return }
        scheduleReconnect(reason: reason, wasActive: wasActive)
    }

    private func scheduleReconnect(reason: String?, wasActive: Bool = false) {
        guard !isStopped else { return }
        if errorRetryCounter > 50 {
            onEvent?(.disconnected(willRetry: false, reason: reason ?? "Too many retries"))
            return
        }
        errorRetryCounter += 1
        let delaySeconds = min(60, errorRetryCounter * 5 + 5)
        if wasActive || errorRetryCounter == 1 {
            onEvent?(.disconnected(willRetry: true, reason: reason))
        }
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds) * 1_000_000_000)
            guard !Task.isCancelled, let self, !self.isStopped else { return }
            self.connectNow()
        }
    }

    private func cancelTimers() {
        initTimeoutTask?.cancel()
        initTimeoutTask = nil
        pingLoopTask?.cancel()
        pingLoopTask = nil
        pongTimeoutTask?.cancel()
        pongTimeoutTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
    }

    // MARK: - RSA-SHA256 Signing

    static func createRequestSignature(
        method: String,
        path: String,
        body: String,
        adpToken: String,
        privateKeyBase64: String,
        date: Date = Date()
    ) throws -> String {
        let cleanBase64 = privateKeyBase64
            .replacingOccurrences(of: "-----BEGIN PRIVATE KEY-----", with: "")
            .replacingOccurrences(of: "-----END PRIVATE KEY-----", with: "")
            .replacingOccurrences(of: "-----BEGIN RSA PRIVATE KEY-----", with: "")
            .replacingOccurrences(of: "-----END RSA PRIVATE KEY-----", with: "")
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()

        guard let keyDER = Data(base64Encoded: cleanBase64) else {
            throw AlexaAuthError.invalidResponse("Invalid mac_dms private key base64")
        }

        let secKey = try importRSAPrivateKey(from: keyDER)
        let now = isoFormatter.string(from: date)
        let message = "\(method)\n\(path)\n\(now)\n\(body)\n\(adpToken)"
        let messageData = Data(message.utf8)

        var signError: Unmanaged<CFError>?
        guard let sigData = SecKeyCreateSignature(
            secKey,
            .rsaSignatureMessagePKCS1v15SHA256,
            messageData as CFData,
            &signError
        ) as Data? else {
            let desc = signError?.takeRetainedValue().localizedDescription ?? "Unknown signing error"
            throw AlexaAuthError.invalidResponse("RSA signing failed: \(desc)")
        }

        return "\(sigData.base64EncodedString()):\(now)"
    }

    private static func importRSAPrivateKey(from der: Data) throws -> SecKey {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
        ]

        var error: Unmanaged<CFError>?
        if let key = SecKeyCreateWithData(der as CFData, attributes as CFDictionary, &error) {
            return key
        }

        // Unwrap PKCS#8 PrivateKeyInfo -> inner PKCS#1 RSAPrivateKey OCTET STRING
        if let pkcs1 = unwrapPKCS8RSAPrivateKey(der),
           let key = SecKeyCreateWithData(pkcs1 as CFData, attributes as CFDictionary, &error) {
            return key
        }

        let desc = error?.takeRetainedValue().localizedDescription ?? "Unsupported key format"
        throw AlexaAuthError.invalidResponse("Could not load RSA private key: \(desc)")
    }

    /// Extracts the inner PKCS#1 RSAPrivateKey bytes from a PKCS#8 PrivateKeyInfo DER blob.
    private static func unwrapPKCS8RSAPrivateKey(_ der: Data) -> Data? {
        var idx = 0
        let bytes = [UInt8](der)

        func readTagAndLength(_ expectedTag: UInt8) -> Int? {
            guard idx < bytes.count, bytes[idx] == expectedTag else { return nil }
            idx += 1
            guard idx < bytes.count else { return nil }
            let firstLen = bytes[idx]
            idx += 1
            if firstLen & 0x80 == 0 {
                return Int(firstLen)
            }
            let numOctets = Int(firstLen & 0x7F)
            guard numOctets > 0, numOctets <= 4, idx + numOctets <= bytes.count else { return nil }
            var length = 0
            for _ in 0..<numOctets {
                length = (length << 8) | Int(bytes[idx])
                idx += 1
            }
            return length
        }

        // Outer SEQUENCE
        guard readTagAndLength(0x30) != nil else { return nil }
        // Version INTEGER
        guard let versionLen = readTagAndLength(0x02), idx + versionLen <= bytes.count else { return nil }
        idx += versionLen
        // AlgorithmIdentifier SEQUENCE
        guard let algLen = readTagAndLength(0x30), idx + algLen <= bytes.count else { return nil }
        idx += algLen
        // PrivateKey OCTET STRING
        guard let keyLen = readTagAndLength(0x04), idx + keyLen <= bytes.count else { return nil }
        return Data(bytes[idx..<(idx + keyLen)])
    }

    // MARK: - Binary Framing & Checksum

    static func computeChecksum(_ data: Data, excludeStart: Int, excludeEnd: Int) -> UInt32 {
        var sum: UInt64 = 0
        var i = 0
        while i < data.count {
            if i == excludeStart {
                i = excludeEnd
                continue
            }
            let shift = UInt64(((i & 3) ^ 3) << 3)
            sum &+= UInt64(data[i]) << shift
            i += 1
        }
        while (sum >> 32) != 0 {
            sum = (sum & 0xFFFF_FFFF) &+ (sum >> 32)
        }
        return UInt32(sum & 0xFFFF_FFFF)
    }

    static func encodeHex(_ value: UInt64, digits: Int = 8) -> String {
        let hex = String(value, radix: 16)
        let pad = max(0, digits - hex.count)
        return "0x" + String(repeating: "0", count: pad) + hex
    }

    static func encodeGWHandshakeAH(messageId: UInt32, timestampMs: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000)) -> Data {
        let uuid = UUID().uuidString.lowercased()
        var prefix = "MSG 0x00000361 \(encodeHex(UInt64(messageId))) f 0x00000001 "
        let idx1 = prefix.utf8.count
        prefix += "0x00000000 "
        let idx2 = prefix.utf8.count
        prefix += "0x0000009b INI 0x00000003 1.0 0x00000024 \(uuid) \(encodeHex(timestampMs, digits: 16)) END FABE"

        var buffer = Data(prefix.utf8)
        let checksum = computeChecksum(buffer, excludeStart: idx1, excludeEnd: idx2)
        let checksumData = Data(encodeHex(UInt64(checksum)).utf8)
        buffer.replaceSubrange(idx1..<(idx1 + checksumData.count), with: checksumData)
        return buffer
    }

    static func encodeGWRegisterAH(messageId: UInt32) -> Data {
        var msg = "MSG 0x00000362 \(encodeHex(UInt64(messageId))) f 0x00000001 "
        let idx1 = msg.utf8.count
        msg += "0x00000000 "
        let idx2 = msg.utf8.count
        msg += #"0x00000109 GWM MSG 0x0000b479 0x0000003b urn:tcomm-endpoint:device:deviceType:0:deviceSerialNumber:0 0x00000041 urn:tcomm-endpoint:service:serviceName:DeeWebsiteMessagingService {"command":"REGISTER_CONNECTION"}FABE"#

        var buffer = Data(msg.utf8)
        let checksum = computeChecksum(buffer, excludeStart: idx1, excludeEnd: idx2)
        let checksumData = Data(encodeHex(UInt64(checksum)).utf8)
        buffer.replaceSubrange(idx1..<(idx1 + checksumData.count), with: checksumData)
        return buffer
    }

    static func encodeGWRegisterAF(messageId: UInt32) -> Data {
        let body = Data(#"GWM MSG 0x0000b479 0x0000003b urn:tcomm-endpoint:device:deviceType:0:deviceSerialNumber:0 0x00000041 urn:tcomm-endpoint:service:serviceName:DeeWebsiteMessagingService {"command":"REGISTER_CONNECTION"}FABE"#.utf8)
        let totalLen = UInt32(24 + body.count)
        var buffer = Data(capacity: Int(totalLen))
        buffer.append(contentsOf: "MSG".utf8)
        appendUInt32BE(&buffer, 0x00000362)
        appendUInt32BE(&buffer, messageId)
        buffer.append(UInt8(ascii: "f"))
        appendUInt32BE(&buffer, 0x00000001)
        appendUInt32BE(&buffer, 0x00000000) // checksum placeholder at offset 16..20
        appendUInt32BE(&buffer, totalLen)
        buffer.append(body)

        let checksum = computeChecksum(buffer, excludeStart: 16, excludeEnd: 20)
        writeUInt32BE(&buffer, checksum, at: 16)
        return buffer
    }

    static func encodePing(variant: ProtocolVariant, messageId: UInt32, timestampMs: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000)) -> Data {
        let pingBody = buildPingPayload(timestampMs: timestampMs)
        switch variant {
        case .af:
            let totalLen = UInt32(24 + pingBody.count + 4)
            var buffer = Data(capacity: Int(totalLen))
            buffer.append(contentsOf: "MSG".utf8)
            appendUInt32BE(&buffer, 0x00000065)
            appendUInt32BE(&buffer, messageId)
            buffer.append(UInt8(ascii: "f"))
            appendUInt32BE(&buffer, 0x00000001)
            appendUInt32BE(&buffer, 0x00000000)
            appendUInt32BE(&buffer, totalLen)
            buffer.append(pingBody)
            buffer.append(contentsOf: "FABE".utf8)

            let checksum = computeChecksum(buffer, excludeStart: 16, excludeEnd: 20)
            writeUInt32BE(&buffer, checksum, at: 16)
            return buffer

        case .ah:
            var header = "MSG 0x00000065 \(encodeHex(UInt64(messageId))) f 0x00000001 "
            let idx1 = header.utf8.count
            header += "0x00000000 "
            let idx2 = header.utf8.count
            header += "0x00000062 "

            var buffer = Data(header.utf8)
            buffer.append(pingBody)
            buffer.append(contentsOf: "FABE".utf8)

            let checksum = computeChecksum(buffer, excludeStart: idx1, excludeEnd: idx2)
            let checksumData = Data(encodeHex(UInt64(checksum)).utf8)
            buffer.replaceSubrange(idx1..<(idx1 + checksumData.count), with: checksumData)
            return buffer
        }
    }

    private static func buildPingPayload(timestampMs: UInt64) -> Data {
        let label = "Regular"
        var payload = Data(capacity: 3 + 4 + 8 + 4 + label.count * 2)
        payload.append(contentsOf: "PIN".utf8)
        appendUInt32BE(&payload, 0)
        appendUInt64BE(&payload, timestampMs)
        appendUInt32BE(&payload, UInt32(label.count))
        for scalar in label.unicodeScalars {
            payload.append(0)
            payload.append(UInt8(scalar.value & 0xFF))
        }
        return payload
    }

    // MARK: - Incoming Frame Parser

    struct ParsedFrame {
        var service: String = ""
        var protocolName: String?
        var isPong: Bool = false
        var command: String?
        var payload: [String: Any]?
    }

    static func parseIncomingMessage(_ data: Data, variant: ProtocolVariant) -> ParsedFrame {
        var result = ParsedFrame()
        guard data.count >= 4 else { return result }

        let service = String(data: data.subdata(in: (data.count - 4)..<data.count), encoding: .ascii) ?? ""
        result.service = service

        if service == "TUNE" {
            // Format: "0xXXXXXXXX 0xYYYYYYYY {json}TUNE"
            if data.count > 26 {
                let contentData = data.subdata(in: 22..<(data.count - 4))
                if let json = try? JSONSerialization.jsonObject(with: contentData) as? [String: Any],
                   let proto = json["protocolName"] as? String {
                    result.protocolName = proto
                }
            }
            return result
        }

        guard service == "FABE" else { return result }

        let channel: UInt32
        let messageType: String
        var idx: Int

        switch variant {
        case .af:
            guard data.count >= 28 else { return result }
            channel = readUInt32BE(data, at: 3)
            messageType = readASCII(data, at: 24, length: 3)
            idx = 28
        case .ah:
            guard data.count >= 75 else { return result }
            channel = readHexUInt32(data, at: 4, length: 10)
            messageType = readASCII(data, at: 71, length: 3)
            idx = 75
        }

        if channel == 0x65 && messageType == "PON" {
            // Check for UTF-16BE "Regular" marker in heartbeat payload
            let regularMarker = Data([0x00, 0x52, 0x00, 0x65, 0x00, 0x67, 0x00, 0x75, 0x00, 0x6C, 0x00, 0x61, 0x00, 0x72])
            if data.range(of: regularMarker) != nil {
                result.isPong = true
            }
            return result
        }

        if channel == 0x362 && messageType == "GWM" {
            // GWM MSG 0x0000b479 <len> <destUrn> <len> <deviceUrn> <json>FABE
            guard idx + 15 <= data.count - 4 else { return result }
            // skip subMessageType ("MSG ")
            idx += 4
            let subChannel = readHexUInt32(data, at: idx, length: 10)
            idx += 11

            guard subChannel == 0xb479 else { return result }

            // Skip destinationIdentityUrn
            guard idx + 11 <= data.count - 4 else { return result }
            let destLen = Int(readHexUInt32(data, at: idx, length: 10))
            idx += 11 + destLen + 1

            // Read deviceIdentityUrn (+ optional inline payload)
            guard idx + 11 <= data.count - 4 else { return result }
            let idLen = Int(readHexUInt32(data, at: idx, length: 10))
            idx += 11
            guard idx + idLen <= data.count - 4 else { return result }
            let idData = readASCII(data, at: idx, length: idLen)
            idx += idLen + 1

            var payloadString: String?
            if let spaceIdx = idData.firstIndex(of: " ") {
                payloadString = String(idData[idData.index(after: spaceIdx)...])
            } else if idx < data.count - 4 {
                payloadString = String(data: data.subdata(in: idx..<(data.count - 4)), encoding: .utf8)
            }

            if let payloadStr = payloadString?.trimmingCharacters(in: .whitespacesAndNewlines),
               let (cmd, inner) = extractCommandJSON(from: payloadStr) {
                result.command = cmd
                result.payload = inner
                return result
            }
        }

        // Resilient fallback: if a FABE frame carries a JSON command payload
        // with slightly different header/subchannel framing, locate the first '{' byte directly
        // (avoids UTF-8 decoding failures on binary header bytes and works with any JSON key order).
        if result.command == nil, data.count > 28 {
            let bodyEnd = data.count - 4
            let braceByte = UInt8(ascii: "{")
            if let braceIdx = data[24..<bodyEnd].firstIndex(of: braceByte) {
                let jsonData = data.subdata(in: braceIdx..<bodyEnd)
                if let candidate = String(data: jsonData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   let (cmd, inner) = extractCommandJSON(from: candidate) {
                    result.command = cmd
                    result.payload = inner
                }
            }
        }

        return result
    }

    private static func extractCommandJSON(from jsonString: String) -> (String, [String: Any])? {
        guard let outerData = jsonString.data(using: .utf8),
              let outerJSON = try? JSONSerialization.jsonObject(with: outerData) as? [String: Any],
              let cmd = outerJSON["command"] as? String
        else {
            return nil
        }
        if let innerDict = outerJSON["payload"] as? [String: Any] {
            return (cmd, innerDict)
        }
        if let innerStr = outerJSON["payload"] as? String,
           let innerData = innerStr.data(using: .utf8),
           let innerDict = try? JSONSerialization.jsonObject(with: innerData) as? [String: Any] {
            return (cmd, innerDict)
        }
        return nil
    }

    static func mapCommandToEvent(command: String, payload: [String: Any]) -> AlexaPushEvent? {
        let doppler = payload["dopplerId"] as? [String: Any]
        guard let serial = doppler?["deviceSerialNumber"] as? String, !serial.isEmpty else {
            return nil
        }

        switch command {
        case "PUSH_AUDIO_PLAYER_STATE":
            let state = (payload["audioPlayerState"] as? String) ?? ""
            return .audioPlayerStateChange(serialNumber: serial, state: state)

        case "PUSH_MEDIA_CHANGE":
            return .mediaChange(serialNumber: serial)

        case "PUSH_MEDIA_QUEUE_CHANGE":
            return .mediaQueueChange(serialNumber: serial)

        case "PUSH_MEDIA_PROGRESS_CHANGE":
            if let progress = payload["progress"] as? [String: Any],
               let mediaProgress = asInt(progress["mediaProgress"]) {
                let mediaLength = asInt(progress["mediaLength"])
                return .mediaProgressChange(
                    serialNumber: serial,
                    progressMs: mediaProgress,
                    lengthMs: mediaLength
                )
            }
            return nil

        case "PUSH_VOLUME_CHANGE":
            if let vol = asInt(payload["volumeSetting"]) {
                let clamped = max(0, min(100, vol))
                let muted = (payload["isMuted"] as? Bool) ?? false
                return .volumeChange(serialNumber: serial, volume: clamped, isMuted: muted)
            }
            return nil

        case "PUSH_CONTENT_FOCUS_CHANGE":
            return .contentFocusChange(serialNumber: serial)

        default:
            return nil
        }
    }

    // MARK: - Byte Helpers

    private static func appendUInt32BE(_ data: inout Data, _ value: UInt32) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    private static func appendUInt64BE(_ data: inout Data, _ value: UInt64) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    private static func writeUInt32BE(_ data: inout Data, _ value: UInt32, at offset: Int) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { raw in
            data.replaceSubrange(offset..<(offset + 4), with: raw)
        }
    }

    private static func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
        guard offset + 4 <= data.count else { return 0 }
        return (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    private static func readASCII(_ data: Data, at offset: Int, length: Int) -> String {
        guard offset >= 0, offset + length <= data.count else { return "" }
        return String(data: data.subdata(in: offset..<(offset + length)), encoding: .ascii) ?? ""
    }

    private static func readHexUInt32(_ data: Data, at offset: Int, length: Int) -> UInt32 {
        var str = readASCII(data, at: offset, length: length)
        if str.hasPrefix("0x") || str.hasPrefix("0X") {
            str = String(str.dropFirst(2))
        }
        return UInt32(str, radix: 16) ?? 0
    }

    private static func asInt(_ value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let d = value as? Double { return Int(d.rounded()) }
        if let n = value as? NSNumber { return n.intValue }
        return nil
    }
}
