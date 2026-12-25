import CryptoKit
import Foundation
import Security

enum AlexaAuthError: LocalizedError {
    case invalidURL
    case cancelled
    case missingAuthorizationCode
    case invalidResponse(String)
    case missingTokens(String)
    case missingCSRF

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Could not construct Amazon sign-in URL."
        case .cancelled:
            return "Sign-in was cancelled."
        case .missingAuthorizationCode:
            return "Amazon did not return an authorization code."
        case .invalidResponse(let detail):
            return "Unexpected response from Amazon: \(detail)"
        case .missingTokens(let detail):
            return "Amazon registration failed: \(detail)"
        case .missingCSRF:
            return "Could not obtain Alexa CSRF token."
        }
    }
}

/// Holds transient PKCE + device identity parameters for one interactive OAuth login session.
struct AlexaOAuthSession {
    let amazonPage: String
    let baseAmazonPage: String
    let baseAmazonPageHandle: String
    let acceptLanguage: String
    let proxyLanguage: String
    let deviceId: String
    let deviceSerial: String
    let frc: String
    let mapMD: String
    let codeVerifier: String
    let codeChallenge: String
    let signInURL: URL
}

/// Implements Amazon's full OAuth PKCE + `/auth/register` + `/ap/exchangetoken/cookies` + CSRF flow natively in Swift.
final class AlexaAuthManager {
    static let apiCallVersion = "2.2.651540.0"
    static let apiCallUserAgent = "AmazonWebView/Amazon Alexa/2.2.651540.0/iOS/18.3.1/iPhone"
    static let webUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Safari/605.1.15"
    static let deviceAppName = "Now Playing AMZ"

    private static let csrfPaths = [
        "/api/language",
        "/spa/index.html",
        "/api/devices-v2/device?cached=false",
        "/templates/oobe/d-device-pick.handlebars",
        "/api/strings",
    ]

    private static let regionDefaultLanguage: [String: String] = [
        "amazon.com": "en-US",
        "amazon.co.uk": "en-GB",
        "amazon.de": "de-DE",
        "amazon.ca": "en-CA",
        "amazon.com.au": "en-AU",
        "amazon.co.jp": "ja-JP",
        "amazon.fr": "fr-FR",
        "amazon.it": "it-IT",
        "amazon.es": "es-ES",
        "amazon.in": "en-IN",
    ]

    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForRequest = 20
        self.session = URLSession(configuration: config)
    }

    // MARK: - Session Preparation

    func prepareOAuthSession(amazonPage: String, preferredLocale: String? = nil) throws -> AlexaOAuthSession {
        let baseAmazonPage = (amazonPage == "amazon.co.jp") ? "amazon.co.jp" : "amazon.com"
        let baseHandle = (baseAmazonPage == "amazon.co.jp") ? "_jp" : ""
        let (acceptLanguage, proxyLanguage) = Self.resolveLoginLanguage(
            requestedLocale: preferredLocale,
            amazonPage: amazonPage
        )

        let frc = Self.randomBytes(count: 313).base64EncodedString()
        let mapMDJSON = #"{"device_user_dictionary":[],"device_registration_data":{"software_version":"1"},"app_identifier":{"app_version":"\#(Self.apiCallVersion)","bundle_id":"com.amazon.echo"}}"#
        let mapMD = Data(mapMDJSON.utf8).base64EncodedString()

        // Match alexa-cookie2 deviceId format: hex(uppercaseHex(16 random bytes)) + hex("#A2IVLV5VM2W81")
        let randomHexUpper = Self.randomBytes(count: 16).map { String(format: "%02X", $0) }.joined()
        let hexOfHex = Data(randomHexUpper.utf8).map { String(format: "%02x", $0) }.joined()
        let deviceId = hexOfHex + "23413249564c5635564d32573831"

        let deviceSerial = Self.randomBytes(count: 16).map { String(format: "%02x", $0) }.joined()

        let codeVerifier = Self.base64URLEncode(Self.randomBytes(count: 32))
        let challengeDigest = SHA256.hash(data: Data(codeVerifier.utf8))
        let codeChallenge = Self.base64URLEncode(Data(challengeDigest))

        var components = URLComponents()
        components.scheme = "https"
        components.host = "www.\(baseAmazonPage)"
        components.path = "/ap/signin"
        components.queryItems = [
            URLQueryItem(name: "openid.return_to", value: "https://www.\(baseAmazonPage)/ap/maplanding"),
            URLQueryItem(name: "openid.assoc_handle", value: "amzn_dp_project_dee_ios\(baseHandle)"),
            URLQueryItem(name: "openid.identity", value: "http://specs.openid.net/auth/2.0/identifier_select"),
            URLQueryItem(name: "pageId", value: "amzn_dp_project_dee_ios\(baseHandle)"),
            URLQueryItem(name: "accountStatusPolicy", value: "P1"),
            URLQueryItem(name: "openid.claimed_id", value: "http://specs.openid.net/auth/2.0/identifier_select"),
            URLQueryItem(name: "openid.mode", value: "checkid_setup"),
            URLQueryItem(name: "openid.ns.oa2", value: "http://www.\(baseAmazonPage)/ap/ext/oauth/2"),
            URLQueryItem(name: "openid.oa2.client_id", value: "device:\(deviceId)"),
            URLQueryItem(name: "openid.ns.pape", value: "http://specs.openid.net/extensions/pape/1.0"),
            URLQueryItem(name: "openid.oa2.response_type", value: "code"),
            URLQueryItem(name: "openid.ns", value: "http://specs.openid.net/auth/2.0"),
            URLQueryItem(name: "openid.pape.max_auth_age", value: "0"),
            URLQueryItem(name: "openid.oa2.scope", value: "device_auth_access"),
            URLQueryItem(name: "openid.oa2.code_challenge_method", value: "S256"),
            URLQueryItem(name: "openid.oa2.code_challenge", value: codeChallenge),
            URLQueryItem(name: "language", value: proxyLanguage),
        ]

        guard let signInURL = components.url else {
            throw AlexaAuthError.invalidURL
        }

        return AlexaOAuthSession(
            amazonPage: amazonPage,
            baseAmazonPage: baseAmazonPage,
            baseAmazonPageHandle: baseHandle,
            acceptLanguage: acceptLanguage,
            proxyLanguage: proxyLanguage,
            deviceId: deviceId,
            deviceSerial: deviceSerial,
            frc: frc,
            mapMD: mapMD,
            codeVerifier: codeVerifier,
            codeChallenge: codeChallenge,
            signInURL: signInURL
        )
    }

    // MARK: - Complete OAuth Registration

    func completeAuthorization(
        authorizationCode: String,
        oauthSession: AlexaOAuthSession,
        webViewCookies: [HTTPCookie]
    ) async throws -> AlexaCredentials {
        var cookieMap: [String: String] = [
            "frc": oauthSession.frc,
            "map-md": oauthSession.mapMD,
        ]
        for cookie in webViewCookies {
            if Self.isAmazonCookieName(cookie.name) && !(cookie.name == "ap-fid" && cookie.value == "\"\"") {
                cookieMap[cookie.name] = cookie.value
            }
        }
        let loginCookie = Self.serializeCookies(cookieMap)

        // Step 1: Register virtual app device with Amazon to get refresh_token, access_token, mac_dms
        let websiteCookies: [[String: String]] = cookieMap.map { key, value in
            ["Name": key, "Value": value]
        }
        let registerPayload: [String: Any] = [
            "requested_extensions": ["device_info", "customer_info"],
            "cookies": [
                "website_cookies": websiteCookies,
                "domain": ".\(oauthSession.baseAmazonPage)",
            ],
            "registration_data": [
                "domain": "Device",
                "app_version": Self.apiCallVersion,
                "device_type": "A2IVLV5VM2W81",
                "device_name": "%FIRST_NAME%'s%DUPE_STRATEGY_1ST%\(Self.deviceAppName)",
                "os_version": "18.3.1",
                "device_serial": oauthSession.deviceSerial,
                "device_model": "iPhone",
                "app_name": Self.deviceAppName,
                "software_version": "1",
            ],
            "auth_data": [
                "client_id": oauthSession.deviceId,
                "authorization_code": authorizationCode,
                "code_verifier": oauthSession.codeVerifier,
                "code_algorithm": "SHA-256",
                "client_domain": "DeviceLegacy",
            ],
            "user_context_map": [
                "frc": oauthSession.frc,
            ],
            "requested_token_type": [
                "bearer",
                "mac_dms",
                "website_cookies",
            ],
        ]

        guard let registerURL = URL(string: "https://api.\(oauthSession.baseAmazonPage)/auth/register") else {
            throw AlexaAuthError.invalidURL
        }
        var registerReq = URLRequest(url: registerURL)
        registerReq.httpMethod = "POST"
        registerReq.httpBody = try JSONSerialization.data(withJSONObject: registerPayload)
        registerReq.setValue(Self.apiCallUserAgent, forHTTPHeaderField: "User-Agent")
        registerReq.setValue(oauthSession.acceptLanguage, forHTTPHeaderField: "Accept-Language")
        registerReq.setValue("utf-8", forHTTPHeaderField: "Accept-Charset")
        registerReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        registerReq.setValue("application/json", forHTTPHeaderField: "Accept")
        registerReq.setValue(loginCookie, forHTTPHeaderField: "Cookie")
        registerReq.setValue("api.\(oauthSession.baseAmazonPage)", forHTTPHeaderField: "x-amzn-identity-auth-domain")

        let (regData, regResp) = try await session.data(for: registerReq)
        guard let regHTTP = regResp as? HTTPURLResponse else {
            throw AlexaAuthError.invalidResponse("No HTTP response from /auth/register")
        }
        cookieMap = Self.mergeResponseCookies(into: cookieMap, response: regHTTP)

        guard let regJSON = try? JSONSerialization.jsonObject(with: regData) as? [String: Any],
              let responseObj = regJSON["response"] as? [String: Any],
              let successObj = responseObj["success"] as? [String: Any],
              let tokensObj = successObj["tokens"] as? [String: Any],
              let bearerObj = tokensObj["bearer"] as? [String: Any],
              let refreshToken = bearerObj["refresh_token"] as? String,
              let accessToken = bearerObj["access_token"] as? String
        else {
            let preview = String(data: regData, encoding: .utf8)?.prefix(300) ?? "HTTP \(regHTTP.statusCode)"
            throw AlexaAuthError.missingTokens(String(preview))
        }

        var macDms: MacDmsTokens?
        if let macObj = tokensObj["mac_dms"] as? [String: Any],
           let adpToken = macObj["adp_token"] as? String,
           let privateKey = macObj["device_private_key"] as? String {
            macDms = MacDmsTokens(adpToken: adpToken, devicePrivateKey: privateKey)
        }

        if let returnedCookies = tokensObj["website_cookies"] as? [[String: Any]] {
            for item in returnedCookies {
                if let name = item["Name"] as? String, let value = item["Value"] as? String {
                    cookieMap[name] = value
                }
            }
        }
        let updatedLoginCookie = Self.serializeCookies(cookieMap)

        // Step 2: Best-effort capability registration (used for push connections)
        await registerCapabilities(accessToken: accessToken, acceptLanguage: oauthSession.acceptLanguage)

        // Step 3: Detect marketplace domain from /api/users/me (fallback to user-selected region)
        var resolvedAmazonPage = oauthSession.amazonPage
        if let detected = await fetchMarketplaceDomain(
            baseAmazonPage: oauthSession.baseAmazonPage,
            cookie: updatedLoginCookie,
            acceptLanguage: oauthSession.acceptLanguage
        ) {
            resolvedAmazonPage = detected
        }

        // Step 4: Exchange refresh token for regional Alexa web cookies
        let localCookieRaw = try await exchangeRefreshTokenForCookies(
            amazonPage: resolvedAmazonPage,
            refreshToken: refreshToken,
            acceptLanguage: oauthSession.acceptLanguage
        )

        // Step 5: Obtain CSRF token cookie from alexa.<amazonPage>
        let (finalLocalCookie, csrf) = try await fetchCSRF(
            amazonPage: resolvedAmazonPage,
            initialCookie: localCookieRaw
        )

        return AlexaCredentials(
            amazonPage: resolvedAmazonPage,
            baseAmazonPage: oauthSession.baseAmazonPage,
            deviceId: oauthSession.deviceId,
            deviceSerial: oauthSession.deviceSerial,
            frc: oauthSession.frc,
            mapMD: oauthSession.mapMD,
            loginCookie: updatedLoginCookie,
            localCookie: finalLocalCookie,
            csrf: csrf,
            refreshToken: refreshToken,
            accessToken: accessToken,
            macDms: macDms,
            tokenDate: Date()
        )
    }

    // MARK: - Refresh Existing Session

    func refreshSession(_ credentials: AlexaCredentials) async throws -> AlexaCredentials {
        let (acceptLanguage, _) = Self.resolveLoginLanguage(
            requestedLocale: Locale.preferredLanguages.first,
            amazonPage: credentials.amazonPage
        )

        // Step 1: Refresh access_token via /auth/token
        guard let tokenURL = URL(string: "https://api.\(credentials.baseAmazonPage)/auth/token") else {
            throw AlexaAuthError.invalidURL
        }
        let formFields: [(String, String)] = [
            ("app_name", Self.deviceAppName),
            ("app_version", Self.apiCallVersion),
            ("di.sdk.version", "6.12.4"),
            ("source_token", credentials.refreshToken),
            ("package_name", "com.amazon.echo"),
            ("di.hw.version", "iPhone"),
            ("platform", "iOS"),
            ("requested_token_type", "access_token"),
            ("source_token_type", "refresh_token"),
            ("di.os.name", "iOS"),
            ("di.os.version", "16.6"),
            ("current_version", "6.12.4"),
        ]

        var tokenReq = URLRequest(url: tokenURL)
        tokenReq.httpMethod = "POST"
        tokenReq.httpBody = Data(Self.formURLEncoded(formFields).utf8)
        tokenReq.setValue(Self.apiCallUserAgent, forHTTPHeaderField: "User-Agent")
        tokenReq.setValue(acceptLanguage, forHTTPHeaderField: "Accept-Language")
        tokenReq.setValue("utf-8", forHTTPHeaderField: "Accept-Charset")
        tokenReq.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        tokenReq.setValue("application/json", forHTTPHeaderField: "Accept")
        tokenReq.setValue(credentials.loginCookie, forHTTPHeaderField: "Cookie")
        tokenReq.setValue("api.\(credentials.baseAmazonPage)", forHTTPHeaderField: "x-amzn-identity-auth-domain")

        let (tokenData, tokenResp) = try await session.data(for: tokenReq)
        guard let tokenHTTP = tokenResp as? HTTPURLResponse,
              let tokenJSON = try? JSONSerialization.jsonObject(with: tokenData) as? [String: Any],
              let newAccessToken = tokenJSON["access_token"] as? String
        else {
            throw AlexaAuthError.missingTokens("Could not refresh access token.")
        }

        // Step 2: Refresh base domain cookies (preserving frc and map-md)
        let baseCookiesRaw = try await exchangeRefreshTokenForCookies(
            amazonPage: credentials.baseAmazonPage,
            refreshToken: credentials.refreshToken,
            acceptLanguage: acceptLanguage
        )
        var baseMap = Self.parseCookieString(baseCookiesRaw)
        baseMap["frc"] = credentials.frc
        baseMap["map-md"] = credentials.mapMD
        baseMap = Self.mergeResponseCookies(into: baseMap, response: tokenHTTP)
        let refreshedLoginCookie = Self.serializeCookies(Self.sanitizeCookieMap(baseMap))

        // Step 3: Best-effort capability refresh
        await registerCapabilities(accessToken: newAccessToken, acceptLanguage: acceptLanguage)

        // Step 4: Exchange refresh token for regional local cookies + CSRF
        let localCookieRaw = try await exchangeRefreshTokenForCookies(
            amazonPage: credentials.amazonPage,
            refreshToken: credentials.refreshToken,
            acceptLanguage: acceptLanguage
        )
        let (finalLocalCookie, csrf) = try await fetchCSRF(
            amazonPage: credentials.amazonPage,
            initialCookie: localCookieRaw
        )

        var updated = credentials
        updated.accessToken = newAccessToken
        updated.loginCookie = refreshedLoginCookie
        updated.localCookie = finalLocalCookie
        updated.csrf = csrf
        updated.tokenDate = Date()
        return updated
    }

    // MARK: - Internal Network Steps

    private func exchangeRefreshTokenForCookies(
        amazonPage: String,
        refreshToken: String,
        acceptLanguage: String
    ) async throws -> String {
        guard let url = URL(string: "https://www.\(amazonPage)/ap/exchangetoken/cookies") else {
            throw AlexaAuthError.invalidURL
        }

        let params: [(String, String)] = [
            ("di.os.name", "iOS"),
            ("app_version", Self.apiCallVersion),
            ("domain", ".\(amazonPage)"),
            ("source_token", refreshToken),
            ("requested_token_type", "auth_cookies"),
            ("source_token_type", "refresh_token"),
            ("di.hw.version", "iPhone"),
            ("di.sdk.version", "6.12.4"),
            ("app_name", Self.deviceAppName),
            ("di.os.version", "16.6"),
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = Data(Self.formURLEncoded(params).utf8)
        req.setValue(Self.apiCallUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(acceptLanguage, forHTTPHeaderField: "Accept-Language")
        req.setValue("utf-8", forHTTPHeaderField: "Accept-Charset")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        req.setValue("api.\(amazonPage)", forHTTPHeaderField: "x-amzn-identity-auth-domain")

        let (data, resp) = try await session.data(for: req)
        guard let httpResp = resp as? HTTPURLResponse,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let responseObj = json["response"] as? [String: Any],
              let tokensObj = responseObj["tokens"] as? [String: Any],
              let cookiesByDomain = tokensObj["cookies"] as? [String: Any],
              let domainCookies = cookiesByDomain[".\(amazonPage)"] as? [[String: Any]]
        else {
            throw AlexaAuthError.missingTokens("No cookies returned for \(amazonPage).")
        }

        var map = Self.mergeResponseCookies(into: [:], response: httpResp)
        for item in domainCookies {
            if let name = item["Name"] as? String, let value = item["Value"] as? String {
                map[name] = value
            }
        }
        return Self.serializeCookies(map)
    }

    private func fetchCSRF(amazonPage: String, initialCookie: String) async throws -> (String, String) {
        var cookieMap = Self.parseCookieString(initialCookie)

        for path in Self.csrfPaths {
            guard let url = URL(string: "https://alexa.\(amazonPage)\(path)") else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.setValue("1", forHTTPHeaderField: "DNT")
            req.setValue(Self.webUserAgent, forHTTPHeaderField: "User-Agent")
            req.setValue("https://alexa.\(amazonPage)/spa/index.html", forHTTPHeaderField: "Referer")
            req.setValue("https://alexa.\(amazonPage)", forHTTPHeaderField: "Origin")
            req.setValue("*/*", forHTTPHeaderField: "Accept")
            req.setValue(Self.serializeCookies(cookieMap), forHTTPHeaderField: "Cookie")

            do {
                let (_, resp) = try await session.data(for: req)
                if let httpResp = resp as? HTTPURLResponse {
                    cookieMap = Self.mergeResponseCookies(into: cookieMap, response: httpResp)
                    if let csrf = cookieMap["csrf"], !csrf.isEmpty {
                        return (Self.serializeCookies(cookieMap), csrf)
                    }
                }
            } catch {
                continue
            }
        }

        if let csrf = cookieMap["csrf"], !csrf.isEmpty {
            return (Self.serializeCookies(cookieMap), csrf)
        }
        throw AlexaAuthError.missingCSRF
    }

    private func fetchMarketplaceDomain(
        baseAmazonPage: String,
        cookie: String,
        acceptLanguage: String
    ) async -> String? {
        guard let url = URL(string: "https://alexa.\(baseAmazonPage)/api/users/me?platform=ios&version=\(Self.apiCallVersion)") else {
            return nil
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue(Self.apiCallUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(acceptLanguage, forHTTPHeaderField: "Accept-Language")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(cookie, forHTTPHeaderField: "Cookie")

        guard let (data, resp) = try? await session.data(for: req),
              let httpResp = resp as? HTTPURLResponse,
              (200..<300).contains(httpResp.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let domain = json["marketPlaceDomainName"] as? String,
              let dotIndex = domain.firstIndex(of: ".")
        else {
            return nil
        }
        let stripped = String(domain[domain.index(after: dotIndex)...])
        return stripped.isEmpty ? nil : stripped
    }

    private func registerCapabilities(accessToken: String, acceptLanguage: String) async {
        guard let url = URL(string: "https://api.amazonalexa.com/v1/devices/@self/capabilities") else {
            return
        }
        let body = #"{"envelopeVersion":"20160207","legacyFlags":{"SUPPORTS_TARGET_PLATFORM":"TABLET","SUPPORTS_SECURE_LOCKSCREEN":false,"SUPPORTS_DATAMART_NAMESPACE":"Vox","AXON_SUPPORT":true,"SUPPORTS_COMMS":true,"SCREEN_WIDTH":1170,"FRIENDLY_NAME_TEMPLATE":"VOX","SUPPORTS_PFM_CHANGED":true,"SUPPORTS_SCRUBBING":true},"capabilities":[{"type":"AlexaInterface","interface":"AudioPlayer","version":"1.3"},{"version":"1.0","type":"AlexaInterface","interface":"Settings"},{"interface":"System","type":"AlexaInterface","version":"1.0"},{"type":"AlexaInterface","interface":"AudioActivityTracker","version":"1.0"},{"interface":"Speaker","type":"AlexaInterface","version":"1.0"},{"interface":"PlaybackController","type":"AlexaInterface","version":"1.0"},{"version":"1.0","type":"AlexaInterface","interface":"Alexa.Mobile.Push"}]}"#
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.httpBody = Data(body.utf8)
        req.setValue(Self.apiCallUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(acceptLanguage, forHTTPHeaderField: "Accept-Language")
        req.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "authorization")
        _ = try? await session.data(for: req)
    }

    // MARK: - Helpers

    static func resolveLoginLanguage(requestedLocale: String?, amazonPage: String) -> (acceptLanguage: String, proxyLanguage: String) {
        let fallback = regionDefaultLanguage[amazonPage] ?? "en-US"
        let candidates: [String?] = [requestedLocale, Locale.preferredLanguages.first, fallback]

        for raw in candidates {
            guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                continue
            }
            let cleaned = raw
                .components(separatedBy: CharacterSet(charactersIn: "@."))
                .first?
                .replacingOccurrences(of: "_", with: "-") ?? ""
            if cleaned.isEmpty || cleaned.uppercased() == "C" || cleaned.uppercased() == "POSIX" {
                continue
            }
            let parts = cleaned.split(separator: "-")
            guard let lang = parts.first?.lowercased(), lang.count >= 2 else { continue }
            var region: String?
            if parts.count >= 2 {
                let candidateRegion = String(parts.last!).uppercased()
                if candidateRegion.count == 2 && candidateRegion.allSatisfy({ $0.isASCII && $0.isLetter }) {
                    region = candidateRegion
                }
            }
            let finalRegion = region ?? (fallback.split(separator: "-").last.map(String.init) ?? "US")
            return ("\(lang)-\(finalRegion)", "\(lang)_\(finalRegion)")
        }
        return ("en-US", "en_US")
    }

    static func randomBytes(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        if status != errSecSuccess {
            for i in 0..<count {
                bytes[i] = UInt8.random(in: 0...255)
            }
        }
        return Data(bytes)
    }

    static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func isAmazonCookieName(_ name: String) -> Bool {
        let prefixes = ["ubid-", "lc-", "x-", "at-", "sess-at-"]
        if prefixes.contains(where: { name.hasPrefix($0) }) {
            return true
        }
        switch name {
        case "session-id", "session-id-time", "session-token", "frc", "map-md",
             "csrf", "sid", "csm-hit", "i18n-prefs", "sp-cdn", "skin":
            return true
        default:
            return false
        }
    }

    static func parseCookieString(_ raw: String) -> [String: String] {
        var result: [String: String] = [:]
        for pair in raw.split(separator: ";") {
            let trimmed = pair.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let name = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if !name.isEmpty {
                result[name] = value
            }
        }
        return result
    }

    static func sanitizeCookieMap(_ map: [String: String]) -> [String: String] {
        map.filter { isAmazonCookieName($0.key) }
    }

    static func serializeCookies(_ map: [String: String]) -> String {
        map.keys.sorted().map { "\($0)=\(map[$0]!)" }.joined(separator: "; ")
    }

    static func mergeResponseCookies(into existing: [String: String], response: HTTPURLResponse) -> [String: String] {
        guard let url = response.url else { return existing }
        var headerFields: [String: String] = [:]
        for (k, v) in response.allHeaderFields {
            if let ks = k as? String, let vs = v as? String {
                headerFields[ks] = vs
            }
        }
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: headerFields, for: url)
        var merged = existing
        for cookie in cookies {
            if cookie.name == "ap-fid" && cookie.value == "\"\"" { continue }
            merged[cookie.name] = cookie.value
        }
        return merged
    }

    static func formURLEncoded(_ pairs: [(String, String)]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return pairs.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
    }
}
