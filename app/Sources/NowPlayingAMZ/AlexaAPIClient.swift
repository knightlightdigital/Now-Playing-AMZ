import Foundation

enum AlexaAPIError: LocalizedError {
    case notAuthenticated
    case unauthorized
    case rateLimited
    case invalidURL
    case httpError(Int, String)
    case invalidJSON

    var errorDescription: String? {
        switch self {
        case .notAuthenticated:
            return "Not connected to Alexa."
        case .unauthorized:
            return "Amazon session expired. Please sign in again."
        case .rateLimited:
            return "Amazon is temporarily rate-limiting requests. Try again in a moment."
        case .invalidURL:
            return "Invalid Alexa API URL."
        case .httpError(let code, let detail):
            return "Alexa API error (HTTP \(code)): \(detail)"
        case .invalidJSON:
            return "Alexa returned an unexpected response."
        }
    }
}

enum AlexaTransportCommand: String {
    case play = "PlayCommand"
    case pause = "PauseCommand"
    case next = "NextCommand"
    case previous = "PreviousCommand"
}

/// Native URLSession client for Amazon's Alexa REST endpoints (no Node.js bridge).
final class AlexaAPIClient {
    private static let userAgent = "AppleWebKit PitanguiBridge/2.2.595606.0-[HARDWARE=iPhone14_7][SOFTWARE=17.4.1][DEVICE=iPhone]"

    private let session: URLSession
    private var credentials: AlexaCredentials?
    private var acceptLanguage: String = "en-US"

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForRequest = 12
        self.session = URLSession(configuration: config)
    }

    func updateCredentials(_ credentials: AlexaCredentials?) {
        self.credentials = credentials
        if let page = credentials?.amazonPage {
            self.acceptLanguage = AlexaAuthManager.resolveLoginLanguage(
                requestedLocale: Locale.preferredLanguages.first,
                amazonPage: page
            ).acceptLanguage
        }
    }

    // MARK: - Endpoints

    func fetchDevices() async throws -> [AlexaDevice] {
        let ts = Int(Date().timeIntervalSince1970 * 1000)
        let json = try await requestJSON(path: "/api/devices-v2/device?cached=true&_=\(ts)")
        let rawDevices = (json?["devices"] as? [[String: Any]]) ?? []
        return AlexaParser.normalizeDevices(rawDevices)
    }

    func fetchPlayerInfo(for device: AlexaDevice) async throws -> NowPlaying {
        let ts = Int(Date().timeIntervalSince1970 * 1000)
        let serial = Self.urlQueryEncode(device.serialNumber)
        let type = Self.urlQueryEncode(device.deviceType)
        let path = "/api/np/player?deviceSerialNumber=\(serial)&deviceType=\(type)&screenWidth=1392&_=\(ts)"
        let json = try await requestJSON(path: path)
        return AlexaParser.parsePlayerInfo(json, device: device)
    }

    func fetchAllDeviceVolumes() async throws -> [String: DeviceVolume] {
        let json = try await requestJSON(path: "/api/devices/deviceType/dsn/audio/v1/allDeviceVolumes")
        return AlexaParser.parseAllDeviceVolumes(json)
    }

    func sendTransportCommand(_ command: AlexaTransportCommand, to device: AlexaDevice) async throws {
        let serial = Self.urlQueryEncode(device.serialNumber)
        let type = Self.urlQueryEncode(device.deviceType)
        let path = "/api/np/command?deviceSerialNumber=\(serial)&deviceType=\(type)"
        let payload: [String: Any] = [
            "contentFocusClientId": NSNull(),
            "type": command.rawValue,
        ]
        _ = try await requestJSON(path: path, method: "POST", body: payload)
    }

    /// Sends an absolute volume command via `/api/behaviors/preview` (`Alexa.DeviceControls.Volume`),
    /// which works accurately on WHA stereo pairs and multi-room speaker groups.
    /// Falls back to `/api/np/command` `VolumeLevelCommand` for individual speakers if needed.
    func sendAbsoluteVolume(_ volume: Int, to device: AlexaDevice) async throws {
        let clamped = max(0, min(100, volume))
        do {
            try await sendVolumeSequenceCommand(clamped, to: device)
        } catch {
            if device.isGroup {
                throw error
            }
            let serial = Self.urlQueryEncode(device.serialNumber)
            let type = Self.urlQueryEncode(device.deviceType)
            let path = "/api/np/command?deviceSerialNumber=\(serial)&deviceType=\(type)"
            let payload: [String: Any] = [
                "contentFocusClientId": NSNull(),
                "type": "VolumeLevelCommand",
                "volumeLevel": clamped,
            ]
            _ = try await requestJSON(path: path, method: "POST", body: payload)
        }
    }

    private func sendVolumeSequenceCommand(_ volume: Int, to device: AlexaDevice) async throws {
        var operationPayload: [String: Any] = [
            "deviceType": device.deviceType,
            "deviceSerialNumber": device.serialNumber,
            "locale": acceptLanguage,
            "value": volume,
        ]
        if let customerId = device.deviceOwnerCustomerId, !customerId.isEmpty {
            operationPayload["customerId"] = customerId
        }

        let startNode: [String: Any] = [
            "@type": "com.amazon.alexa.behaviors.model.OpaquePayloadOperationNode",
            "type": "Alexa.DeviceControls.Volume",
            "skillId": "amzn1.ask.1p.alexadevicecontrols",
            "operationPayload": operationPayload,
        ]

        let sequenceObj: [String: Any] = [
            "@type": "com.amazon.alexa.behaviors.model.Sequence",
            "startNode": startNode,
        ]

        let sequenceData = try JSONSerialization.data(withJSONObject: sequenceObj)
        let sequenceJson = String(data: sequenceData, encoding: .utf8) ?? "{}"

        let reqObj: [String: Any] = [
            "behaviorId": "PREVIEW",
            "sequenceJson": sequenceJson,
            "status": "ENABLED",
        ]

        _ = try await requestJSON(path: "/api/behaviors/preview", method: "POST", body: reqObj)
    }

    // MARK: - Core HTTP

    private func requestJSON(
        path: String,
        method: String = "GET",
        body: [String: Any]? = nil,
        isRetry: Bool = false
    ) async throws -> [String: Any]? {
        guard let creds = credentials else {
            throw AlexaAPIError.notAuthenticated
        }
        guard let url = URL(string: "https://alexa.\(creds.amazonPage)\(path)") else {
            throw AlexaAPIError.invalidURL
        }

        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Accept")
        req.setValue(acceptLanguage, forHTTPHeaderField: "Accept-Language")
        req.setValue("https://alexa.\(creds.amazonPage)/spa/index.html", forHTTPHeaderField: "Referer")
        req.setValue("https://alexa.\(creds.amazonPage)", forHTTPHeaderField: "Origin")
        req.setValue(creds.csrf, forHTTPHeaderField: "csrf")
        req.setValue(creds.localCookie, forHTTPHeaderField: "Cookie")

        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw AlexaAPIError.invalidJSON
        }

        if http.statusCode == 401 || http.statusCode == 403 {
            throw AlexaAPIError.unauthorized
        }

        if http.statusCode == 503 && !isRetry {
            try? await Task.sleep(nanoseconds: 700_000_000)
            return try await requestJSON(path: path, method: method, body: body, isRetry: true)
        }

        let bodyText = String(data: data, encoding: .utf8) ?? ""
        let isThrottled = http.statusCode == 429
            || bodyText.contains("ThrottlingException")
            || bodyText.contains("Rate exceeded")
            || bodyText.contains("Too many requests")

        if isThrottled {
            if !isRetry {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                return try await requestJSON(path: path, method: method, body: body, isRetry: true)
            }
            throw AlexaAPIError.rateLimited
        }

        if !(200..<300).contains(http.statusCode) {
            throw AlexaAPIError.httpError(http.statusCode, String(bodyText.prefix(200)))
        }

        if data.isEmpty {
            return nil
        }

        guard let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            // Some POST endpoints return empty/plain text on 200
            if method != "GET" { return nil }
            throw AlexaAPIError.invalidJSON
        }
        return parsed
    }

    private static func urlQueryEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}
