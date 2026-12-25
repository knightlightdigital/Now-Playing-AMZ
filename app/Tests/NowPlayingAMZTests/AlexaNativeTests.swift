import Foundation
import Testing
@testable import NowPlayingAMZ

@Suite("Alexa Native Client Tests")
struct AlexaNativeTests {

    @Test("Prepare OAuth session for US region")
    func prepareOAuthSessionUS() throws {
        let auth = AlexaAuthManager()
        let session = try auth.prepareOAuthSession(amazonPage: "amazon.com", preferredLocale: "en_US")

        #expect(session.amazonPage == "amazon.com")
        #expect(session.baseAmazonPage == "amazon.com")
        #expect(session.baseAmazonPageHandle == "")
        #expect(session.acceptLanguage == "en-US")
        #expect(session.proxyLanguage == "en_US")
        #expect(session.deviceId.hasSuffix("23413249564c5635564d32573831"))
        #expect(session.deviceSerial.count == 32)
        #expect(!session.codeVerifier.contains("="))
        #expect(!session.codeChallenge.contains("="))

        let components = try #require(URLComponents(url: session.signInURL, resolvingAgainstBaseURL: false))
        #expect(components.host == "www.amazon.com")
        #expect(components.path == "/ap/signin")
        let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(query["openid.oa2.response_type"] == "code")
        #expect(query["openid.oa2.code_challenge_method"] == "S256")
        #expect(query["openid.oa2.code_challenge"] == session.codeChallenge)
        #expect(query["openid.oa2.client_id"] == "device:\(session.deviceId)")
        #expect(query["openid.return_to"] == "https://www.amazon.com/ap/maplanding")
    }

    @Test("Prepare OAuth session for Japan region")
    func prepareOAuthSessionJapan() throws {
        let auth = AlexaAuthManager()
        let session = try auth.prepareOAuthSession(amazonPage: "amazon.co.jp", preferredLocale: "ja-JP")

        #expect(session.baseAmazonPage == "amazon.co.jp")
        #expect(session.baseAmazonPageHandle == "_jp")
        #expect(session.acceptLanguage == "ja-JP")
        #expect(session.proxyLanguage == "ja_JP")
        #expect(session.signInURL.host == "www.amazon.co.jp")
    }

    @Test("Cookie parsing and sanitization keeps only Amazon cookies")
    func cookieSanitizationAndParsing() {
        let raw = "session-id=123; csrf=abc; random_tracker=xyz; ubid-main=456; at-main=789"
        let parsed = AlexaAuthManager.parseCookieString(raw)
        let sanitized = AlexaAuthManager.sanitizeCookieMap(parsed)

        #expect(sanitized["session-id"] == "123")
        #expect(sanitized["csrf"] == "abc")
        #expect(sanitized["ubid-main"] == "456")
        #expect(sanitized["at-main"] == "789")
        #expect(sanitized["random_tracker"] == nil)
    }

    @Test("Normalize devices filters non-speakers and sorts online speakers before groups")
    func normalizeDevicesFiltersAndSorts() {
        let raw: [[String: Any]] = [
            [
                "serialNumber": "MOBILE1",
                "accountName": "iPhone",
                "deviceFamily": "VOX",
                "deviceType": "A2IVLV5VM2W81",
                "online": true,
                "capabilities": ["AUDIO_PLAYER"],
            ],
            [
                "serialNumber": "GROUP1",
                "accountName": "Everywhere",
                "deviceFamily": "WHA",
                "deviceType": "A3C9PE6TNYLTCH",
                "online": true,
                "capabilities": ["AUDIO_PLAYER"],
                "clusterMembers": ["ECHO1", "ECHO2"],
            ],
            [
                "serialNumber": "ECHO2",
                "accountName": "Kitchen",
                "deviceFamily": "ECHO",
                "deviceType": "A123",
                "online": false,
                "capabilities": ["AUDIO_PLAYER"],
            ],
            [
                "serialNumber": "ECHO1",
                "accountName": "Living Room",
                "deviceFamily": "ECHO",
                "deviceType": "A123",
                "online": true,
                "capabilities": ["AUDIO_PLAYER"],
                "deviceOwnerCustomerId": "CUST123",
            ],
        ]

        let devices = AlexaParser.normalizeDevices(raw)
        #expect(devices.map(\.serialNumber) == ["ECHO1", "GROUP1", "ECHO2"])
        #expect(devices[0].deviceOwnerCustomerId == "CUST123")
        #expect(devices[1].isGroup)
        #expect(devices[1].clusterMembers == ["ECHO1", "ECHO2"])
    }

    @Test("Parse player info ignores dummy volume 50 on WHA speaker groups")
    func parsePlayerInfoIgnoresWHADummyVolume() {
        let group = AlexaDevice(
            serialNumber: "GROUP1",
            name: "Stereo Pair",
            deviceFamily: "WHA",
            deviceType: "A3C9PE6TNYLTCH",
            online: true,
            isGroup: true,
            clusterMembers: ["E1", "E2"]
        )
        let raw: [String: Any] = [
            "playerInfo": [
                "state": "PLAYING",
                "infoText": [
                    "title": "Midnight City",
                    "subText1": "M83",
                    "subText2": "Hurry Up, We're Dreaming",
                ],
                "provider": ["providerDisplayName": "Amazon Music"],
                "mainArt": ["url": "https://example.com/art.jpg"],
                "volume": ["volume": 50, "muted": false],
                "progress": ["mediaProgress": 42, "mediaLength": 244],
                "transport": ["playPause": "ENABLED", "next": "ENABLED", "previous": "DISABLED"],
            ]
        ]

        let parsed = AlexaParser.parsePlayerInfo(raw, device: group)
        #expect(parsed.state == .playing)
        #expect(parsed.title == "Midnight City")
        #expect(parsed.artist == "M83")
        #expect(parsed.provider == "Amazon Music")
        #expect(parsed.volume == nil)
        #expect(parsed.progressSeconds == 42)
        #expect(parsed.durationSeconds == 244)
        #expect(parsed.canPlayPause)
        #expect(parsed.canNext)
        #expect(!parsed.canPrevious)
    }

    @Test("Parse allDeviceVolumes skips errored entries")
    func parseAllDeviceVolumes() {
        let raw: [String: Any] = [
            "volumes": [
                ["dsn": "E1", "speakerVolume": 35, "speakerMuted": false],
                ["dsn": "E2", "speakerVolume": 0, "speakerMuted": true],
                ["dsn": "E3", "speakerVolume": 50, "error": "DEVICE_OFFLINE"],
            ]
        ]

        let volumes = AlexaParser.parseAllDeviceVolumes(raw)
        #expect(volumes.count == 2)
        #expect(volumes["E1"]?.volume == 35)
        #expect(volumes["E1"]?.muted == false)
        #expect(volumes["E2"]?.volume == 0)
        #expect(volumes["E2"]?.muted == true)
        #expect(volumes["E3"] == nil)
    }

    // MARK: - Real-Time Push (WS-MQTT)

    @Test("WS-MQTT A:F and A:H register frame checksums match alexa-remote2 reference")
    func pushRegisterFrameChecksums() {
        let regAF = AlexaPushClient.encodeGWRegisterAF(messageId: 0x0e414e46)
        #expect(regAF.count == 228)
        let checksumAF = (UInt32(regAF[16]) << 24)
            | (UInt32(regAF[17]) << 16)
            | (UInt32(regAF[18]) << 8)
            | UInt32(regAF[19])
        #expect(checksumAF == 0xa555677d)

        let regAH = AlexaPushClient.encodeGWRegisterAH(messageId: 0x0e414e46)
        #expect(regAH.count == 265)
        let checksumAH = String(data: regAH.subdata(in: 39..<49), encoding: .ascii)
        #expect(checksumAH == "0xf904b9f5")
    }

    @Test("WS-MQTT TUNE and PON frames parse cleanly")
    func pushTuneAndPongParsing() {
        let tuneFrame = Data(#"0xfe88bc52 0x0000009c {"protocolName":"A:F","parameters":{}}TUNE"#.utf8)
        let parsedTune = AlexaPushClient.parseIncomingMessage(tuneFrame, variant: .af)
        #expect(parsedTune.service == "TUNE")
        #expect(parsedTune.protocolName == "A:F")

        // Build a synthetic A:F PON frame by replacing "PIN" with "PON" in an encoded ping
        var ping = AlexaPushClient.encodePing(variant: .af, messageId: 42, timestampMs: 1_700_000_000_000)
        #expect(ping.count == 0x3d)
        ping.replaceSubrange(24..<27, with: Data("PON".utf8))
        let parsedPon = AlexaPushClient.parseIncomingMessage(ping, variant: .af)
        #expect(parsedPon.service == "FABE")
        #expect(parsedPon.isPong)
    }

    @Test("WS-MQTT GWM push command parses nested JSON payload and maps events")
    func pushGWMCommandParsingAndMapping() {
        let innerPayload = #"{"destinationUserId":"U1","dopplerId":{"deviceSerialNumber":"ECHO1","deviceType":"A123"},"volumeSetting":62,"isMuted":false}"#
        let outerJSON = #"{"command":"PUSH_VOLUME_CHANGE","payload":"\#(innerPayload.replacingOccurrences(of: "\"", with: "\\\""))"}"#
        let destUrn = "urn:tcomm-endpoint:device:deviceType:0:deviceSerialNumber:0"
        let svcUrn = "urn:tcomm-endpoint:service:serviceName:DeeWebsiteMessagingService"
        let bodyStr = "GWM MSG 0x0000b479 \(AlexaPushClient.encodeHex(UInt64(destUrn.utf8.count))) \(destUrn) \(AlexaPushClient.encodeHex(UInt64(svcUrn.utf8.count))) \(svcUrn) \(outerJSON)FABE"
        let body = Data(bodyStr.utf8)

        var frame = Data()
        frame.append(contentsOf: "MSG".utf8)
        var channel = UInt32(0x00000362).bigEndian
        var msgId = UInt32(100).bigEndian
        var seq = UInt32(1).bigEndian
        var zero = UInt32(0).bigEndian
        var totalLen = UInt32(24 + body.count).bigEndian
        withUnsafeBytes(of: &channel) { frame.append(contentsOf: $0) }
        withUnsafeBytes(of: &msgId) { frame.append(contentsOf: $0) }
        frame.append(UInt8(ascii: "f"))
        withUnsafeBytes(of: &seq) { frame.append(contentsOf: $0) }
        withUnsafeBytes(of: &zero) { frame.append(contentsOf: $0) }
        withUnsafeBytes(of: &totalLen) { frame.append(contentsOf: $0) }
        frame.append(body)

        let parsed = AlexaPushClient.parseIncomingMessage(frame, variant: .af)
        #expect(parsed.command == "PUSH_VOLUME_CHANGE")
        let event = AlexaPushClient.mapCommandToEvent(command: parsed.command ?? "", payload: parsed.payload ?? [:])
        #expect(event == .volumeChange(serialNumber: "ECHO1", volume: 62, isMuted: false))

        let stateEvent = AlexaPushClient.mapCommandToEvent(
            command: "PUSH_AUDIO_PLAYER_STATE",
            payload: [
                "dopplerId": ["deviceSerialNumber": "ECHO1"],
                "audioPlayerState": "PLAYING",
            ]
        )
        #expect(stateEvent == .audioPlayerStateChange(serialNumber: "ECHO1", state: "PLAYING"))

        let progressEvent = AlexaPushClient.mapCommandToEvent(
            command: "PUSH_MEDIA_PROGRESS_CHANGE",
            payload: [
                "dopplerId": ["deviceSerialNumber": "ECHO1"],
                "progress": ["mediaProgress": 45000, "mediaLength": 210000],
            ]
        )
        #expect(progressEvent == .mediaProgressChange(serialNumber: "ECHO1", progressMs: 45000, lengthMs: 210000))
    }

    @Test("RSA-SHA256 request signing produces valid base64:timestamp signature")
    func pushRSARequestSignature() throws {
        let keyParams: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048,
        ]
        var err: Unmanaged<CFError>?
        let privateKey = try #require(SecKeyCreateRandomKey(keyParams as CFDictionary, &err))
        let derData = try #require(SecKeyCopyExternalRepresentation(privateKey, &err) as Data?)

        let sig = try AlexaPushClient.createRequestSignature(
            method: "GET",
            path: "/tcomm/",
            body: "",
            adpToken: "test-adp-token",
            privateKeyBase64: derData.base64EncodedString()
        )
        let parts = sig.split(separator: ":", maxSplits: 1)
        #expect(parts.count == 2)
        #expect(Data(base64Encoded: String(parts[0])) != nil)
        #expect(String(parts[1]).hasSuffix("Z"))
    }
}
