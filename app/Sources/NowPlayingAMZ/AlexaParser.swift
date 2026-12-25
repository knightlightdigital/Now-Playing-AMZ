import Foundation

/// Pure parsing and normalization helpers for Alexa devices, player info, and volumes.
enum AlexaParser {
    private static let excludedDeviceFamilies: Set<String> = [
        "VOX",         // Alexa mobile app
        "REAVER",      // Alexa web/app
        "FIRE_TABLET",
    ]

    private static let speakerCapabilities: Set<String> = [
        "AUDIO_PLAYER",
        "VOLUME_SETTING",
        "MUSIC_SKILL",
    ]

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func isoNow() -> String {
        isoFormatter.string(from: Date())
    }

    static func normalizeDevices(_ rawDevices: [[String: Any]]) -> [AlexaDevice] {
        var devices: [AlexaDevice] = []

        for d in rawDevices {
            guard let serialNumber = d["serialNumber"] as? String, !serialNumber.isEmpty,
                  let accountName = d["accountName"] as? String, !accountName.isEmpty
            else {
                continue
            }
            if accountName == "This Device" { continue }

            let deviceFamily = (d["deviceFamily"] as? String) ?? "ECHO"
            if excludedDeviceFamilies.contains(deviceFamily) { continue }

            let deviceType = (d["deviceType"] as? String) ?? ""
            let caps = (d["capabilities"] as? [String]) ?? []
            let isGroup = deviceFamily == "WHA" || deviceType == "A3C9PE6TNYLTCH"
            let hasAudioCap = caps.contains(where: { speakerCapabilities.contains($0) })

            if !isGroup && !hasAudioCap { continue }

            let clusterMembers = ((d["clusterMembers"] as? [String]) ?? []).filter { !$0.isEmpty }
            let online = (d["online"] as? Bool) ?? false
            let ownerCustomerId = d["deviceOwnerCustomerId"] as? String

            devices.append(
                AlexaDevice(
                    serialNumber: serialNumber,
                    name: accountName,
                    deviceFamily: deviceFamily,
                    deviceType: deviceType,
                    online: online,
                    isGroup: isGroup,
                    clusterMembers: clusterMembers,
                    deviceOwnerCustomerId: ownerCustomerId
                )
            )
        }

        // Sort: online first, then speaker groups after individual speakers, then alphabetical
        devices.sort { a, b in
            if a.online != b.online { return a.online && !b.online }
            if a.isGroup != b.isGroup { return !a.isGroup && b.isGroup }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }

        return devices
    }

    static func parsePlayerInfo(_ raw: [String: Any]?, device: AlexaDevice?) -> NowPlaying {
        let serial = device?.serialNumber ?? ""
        let name = device?.name ?? "Alexa"
        let nowStr = isoNow()

        let baseIdle = NowPlaying(
            deviceSerialNumber: serial,
            deviceName: name,
            state: .idle,
            title: nil,
            artist: nil,
            album: nil,
            provider: nil,
            artUrl: nil,
            volume: nil,
            muted: false,
            progressSeconds: 0,
            durationSeconds: 0,
            canPlayPause: false,
            canNext: false,
            canPrevious: false,
            updatedAt: nowStr
        )

        guard let info = (raw?["playerInfo"] as? [String: Any]) ?? raw else {
            return baseIdle
        }

        let rawState = ((info["state"] as? String) ?? "IDLE").uppercased()
        let state: PlaybackState
        switch rawState {
        case "PLAYING": state = .playing
        case "PAUSED": state = .paused
        default: state = .idle
        }

        let infoText = (info["infoText"] as? [String: Any]) ?? [:]
        let title = cleanString(infoText["title"])
        let artist = cleanString(infoText["subText1"])
        let album = cleanString(infoText["subText2"])

        let providerObj = info["provider"] as? [String: Any]
        let provider = cleanString(providerObj?["providerDisplayName"])
            ?? cleanString(providerObj?["providerName"])

        let mainArt = info["mainArt"] as? [String: Any]
        let miniArt = info["miniArt"] as? [String: Any]
        let artUrl = cleanURL(mainArt?["url"]) ?? cleanURL(miniArt?["url"])

        // Ignore dummy midpoint volume (50) reported by /api/np/player for WHA groups
        let trustPlayerVolume = !(device?.isGroup ?? false)
        let volumeObj = info["volume"] as? [String: Any]
        let volumeVal: Int?
        if trustPlayerVolume, let num = asDouble(volumeObj?["volume"]) {
            volumeVal = max(0, min(100, Int(num.rounded())))
        } else {
            volumeVal = nil
        }
        let muted = trustPlayerVolume ? ((volumeObj?["muted"] as? Bool) ?? false) : false

        let progressObj = info["progress"] as? [String: Any]
        let progressSeconds: Int
        if let p = asDouble(progressObj?["mediaProgress"]), p >= 0 {
            progressSeconds = Int(p.rounded())
        } else {
            progressSeconds = 0
        }
        let durationSeconds: Int
        if let d = asDouble(progressObj?["mediaLength"]), d >= 0 {
            durationSeconds = Int(d.rounded())
        } else {
            durationSeconds = 0
        }

        let transport = (info["transport"] as? [String: Any]) ?? [:]
        let canPlayPause = (transport["playPause"] as? String) == "ENABLED"
            || state == .playing
            || state == .paused
        let canNext = (transport["next"] as? String) == "ENABLED"
        let canPrevious = (transport["previous"] as? String) == "ENABLED"

        if state == .idle && title == nil {
            return NowPlaying(
                deviceSerialNumber: serial,
                deviceName: name,
                state: .idle,
                title: nil,
                artist: nil,
                album: nil,
                provider: nil,
                artUrl: nil,
                volume: volumeVal,
                muted: muted,
                progressSeconds: 0,
                durationSeconds: 0,
                canPlayPause: false,
                canNext: false,
                canPrevious: false,
                updatedAt: nowStr
            )
        }

        return NowPlaying(
            deviceSerialNumber: serial,
            deviceName: name,
            state: state,
            title: title,
            artist: artist,
            album: album,
            provider: provider,
            artUrl: artUrl,
            volume: volumeVal,
            muted: muted,
            progressSeconds: progressSeconds,
            durationSeconds: durationSeconds,
            canPlayPause: canPlayPause,
            canNext: canNext,
            canPrevious: canPrevious,
            updatedAt: nowStr
        )
    }

    static func parseAllDeviceVolumes(_ raw: [String: Any]?) -> [String: DeviceVolume] {
        guard let list = raw?["volumes"] as? [[String: Any]] else {
            return [:]
        }
        let now = Date()
        var result: [String: DeviceVolume] = [:]
        for item in list {
            guard let dsn = item["dsn"] as? String, !dsn.isEmpty else { continue }
            if item["error"] != nil && !(item["error"] is NSNull) { continue }
            guard let vol = asDouble(item["speakerVolume"]), !vol.isNaN else { continue }
            let clamped = max(0, min(100, Int(vol.rounded())))
            let muted = (item["speakerMuted"] as? Bool) ?? false
            result[dsn] = DeviceVolume(volume: clamped, muted: muted, updatedAt: now)
        }
        return result
    }

    static func selectActiveNowPlaying(
        playerBySerial: [String: NowPlaying],
        devices: [AlexaDevice],
        preferredSerial: String?,
        lastActiveSerial: String?
    ) -> NowPlaying? {
        if let preferred = preferredSerial, !preferred.isEmpty, preferred != "auto" {
            if let selected = playerBySerial[preferred] {
                return selected
            }
            if let dev = devices.first(where: { $0.serialNumber == preferred }) {
                return parsePlayerInfo(nil, device: dev)
            }
            return nil
        }

        let allStates = Array(playerBySerial.values)

        // 1. Any actively PLAYING device
        let playing = allStates.filter { $0.state == .playing }
        if !playing.isEmpty {
            if let last = lastActiveSerial, let matchLast = playing.first(where: { $0.deviceSerialNumber == last }) {
                return matchLast
            }
            if let withTitle = playing.first(where: { !($0.title ?? "").isEmpty }) {
                return withTitle
            }
            return playing.first
        }

        // 2. Any PAUSED device with a title
        let pausedWithTitle = allStates.filter { $0.state == .paused && !($0.title ?? "").isEmpty }
        if !pausedWithTitle.isEmpty {
            if let last = lastActiveSerial, let matchLast = pausedWithTitle.first(where: { $0.deviceSerialNumber == last }) {
                return matchLast
            }
            return pausedWithTitle.first
        }

        // 3. Last active device
        if let last = lastActiveSerial, let cached = playerBySerial[last] {
            return cached
        }

        // 4. First online device
        if let firstOnline = devices.first(where: \.online) {
            return playerBySerial[firstOnline.serialNumber] ?? parsePlayerInfo(nil, device: firstOnline)
        }

        return nil
    }

    // MARK: - Private helpers

    private static func cleanString(_ value: Any?) -> String? {
        guard let str = value as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func cleanURL(_ value: Any?) -> String? {
        guard let str = cleanString(value) else { return nil }
        if str.hasPrefix("https://") || str.hasPrefix("http://") {
            return str
        }
        return nil
    }

    private static func asDouble(_ value: Any?) -> Double? {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let n = value as? NSNumber { return n.doubleValue }
        return nil
    }
}
