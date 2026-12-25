import AppKit
import Foundation
import SwiftUI

@MainActor
final class AlexaBridgeClient: ObservableObject {
    @Published var status: ConnectionStatus = .bridgeStarting
    @Published var errorMessage: String?
    @Published var proxyUrl: String?
    @Published var wsConnected: Bool = false
    @Published var devices: [AlexaDevice] = []
    @Published var selectedSerial: String = "auto"
    @Published var nowPlaying: NowPlaying?
    @Published var displayProgressSeconds: Int = 0
    @Published var isBusy: Bool = false
    @Published var showSettings: Bool = false
    @Published var sliderVolume: Double = 50
    @Published var isDraggingVolume: Bool = false

    // User preferences persisted in UserDefaults
    @Published var selectedRegion: AmazonRegion {
        didSet { UserDefaults.standard.set(selectedRegion.rawValue, forKey: "selectedRegion") }
    }
    @Published var menuBarDisplayMode: MenuBarDisplayMode {
        didSet { UserDefaults.standard.set(menuBarDisplayMode.rawValue, forKey: "menuBarDisplayMode") }
    }
    @Published var maxMenuBarChars: Int {
        didSet { UserDefaults.standard.set(maxMenuBarChars, forKey: "maxMenuBarChars") }
    }

    private let processManager: BridgeProcessManager
    private var sseTask: Task<Void, Never>?
    private var progressTask: Task<Void, Never>?
    private var volumeDebounceTask: Task<Void, Never>?
    private var lastSentVolume: Int?
    private var lastVolumeDeviceSerial: String?
    private var volumeSyncHoldUntil: Date = .distantPast
    private var lastProgressSyncDate: Date = Date()
    private var syncedProgressSeconds: Int = 0

    init(port: Int = 48731) {
        self.processManager = BridgeProcessManager(port: port)

        let savedRegion = UserDefaults.standard.string(forKey: "selectedRegion")
            .flatMap(AmazonRegion.init(rawValue:)) ?? .us
        self.selectedRegion = savedRegion

        let savedMode = UserDefaults.standard.string(forKey: "menuBarDisplayMode")
            .flatMap(MenuBarDisplayMode.init(rawValue:)) ?? .artistAndTitle
        self.menuBarDisplayMode = savedMode

        let savedMax = UserDefaults.standard.integer(forKey: "maxMenuBarChars")
        self.maxMenuBarChars = savedMax >= 15 ? savedMax : 36
    }

    func start() {
        startProgressTimer()
        Task {
            status = .bridgeStarting
            errorMessage = nil
            let ready = await processManager.startIfNeeded()
            if !ready {
                status = .bridgeUnavailable
                errorMessage = processManager.lastError ?? "Could not start local Alexa bridge."
                return
            }
            await fetchState()
            startEventStream()
        }
    }

    func shutdown() {
        sseTask?.cancel()
        progressTask?.cancel()
        volumeDebounceTask?.cancel()
        processManager.stop()
    }

    // MARK: - Menu bar computed properties

    var menuBarSymbolName: String {
        switch status {
        case .connected:
            if nowPlaying?.state == .playing {
                return "music.note"
            }
            return "hifispeaker"
        case .authenticating, .connecting, .bridgeStarting:
            return "hifispeaker.badge.exclamationmark"
        case .unauthenticated, .error, .bridgeUnavailable:
            return "hifispeaker"
        }
    }

    var menuBarLabel: String? {
        guard menuBarDisplayMode != .iconOnly else { return nil }
        guard status == .connected, let np = nowPlaying else { return nil }
        guard np.state == .playing, let title = np.title, !title.isEmpty else { return nil }

        let raw: String
        switch menuBarDisplayMode {
        case .artistAndTitle:
            if let artist = np.artist, !artist.isEmpty {
                raw = "\(artist) – \(title)"
            } else {
                raw = title
            }
        case .titleOnly:
            raw = title
        case .iconOnly:
            return nil
        }

        if raw.count <= maxMenuBarChars {
            return raw
        }
        let endIndex = raw.index(raw.startIndex, offsetBy: max(10, maxMenuBarChars - 1))
        return String(raw[..<endIndex]).trimmingCharacters(in: .whitespaces) + "…"
    }

    // MARK: - Actions

    func startAmazonLogin() {
        Task {
            isBusy = true
            defer { isBusy = false }
            do {
                let preferredLocale = Locale.preferredLanguages.first ?? Locale.current.identifier
                let body: [String: Any] = [
                    "amazonPage": selectedRegion.rawValue,
                    "locale": preferredLocale,
                ]
                let data = try await post(path: "auth/start", body: body)
                let decoded = try JSONDecoder().decode(AuthStartResponse.self, from: data)
                if let snap = decoded.state {
                    applySnapshot(snap)
                }
                if let urlStr = decoded.proxyUrl ?? proxyUrl, let url = URL(string: urlStr) {
                    NSWorkspace.shared.open(url)
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func openLoginPage() {
        if let urlStr = proxyUrl, let url = URL(string: urlStr) {
            NSWorkspace.shared.open(url)
        }
    }

    func logout() {
        Task {
            isBusy = true
            defer { isBusy = false }
            do {
                _ = try await post(path: "auth/logout", body: [:])
                await fetchState()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func selectDevice(_ serialNumber: String) {
        selectedSerial = serialNumber
        Task {
            do {
                let data = try await post(path: "device/select", body: ["serialNumber": serialNumber])
                let snap = try JSONDecoder().decode(BridgeSnapshot.self, from: data)
                applySnapshot(snap)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func togglePlayPause() {
        let cmd = (nowPlaying?.state == .playing) ? "pause" : "play"
        sendPlaybackCommand(cmd)
    }

    func nextTrack() {
        sendPlaybackCommand("next")
    }

    func previousTrack() {
        sendPlaybackCommand("previous")
    }

    func setVolume(_ level: Double, immediate: Bool = false) {
        let clamped = max(0, min(100, Int(level.rounded())))
        let targetSerial = activeVolumeSerial
        volumeDebounceTask?.cancel()

        if immediate {
            if clamped == lastSentVolume && targetSerial == lastVolumeDeviceSerial {
                return
            }
            commitVolume(clamped, for: targetSerial)
            return
        }

        volumeSyncHoldUntil = Date().addingTimeInterval(2.5)
        volumeDebounceTask = Task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            if clamped == lastSentVolume && targetSerial == lastVolumeDeviceSerial {
                return
            }
            commitVolume(clamped, for: targetSerial)
        }
    }

    private var activeVolumeSerial: String? {
        if selectedSerial != "auto" {
            return selectedSerial
        }
        if let serial = nowPlaying?.deviceSerialNumber, !serial.isEmpty {
            return serial
        }
        return nil
    }

    private func commitVolume(_ clamped: Int, for serial: String?) {
        lastSentVolume = clamped
        lastVolumeDeviceSerial = serial
        volumeSyncHoldUntil = Date().addingTimeInterval(2.5)
        sendPlaybackCommand("volume", value: clamped)
    }

    func refreshNow() {
        Task {
            isBusy = true
            defer { isBusy = false }
            do {
                let data = try await post(path: "refresh", body: [:])
                let snap = try JSONDecoder().decode(BridgeSnapshot.self, from: data)
                applySnapshot(snap)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Networking

    private func sendPlaybackCommand(_ command: String, value: Int? = nil) {
        Task {
            var body: [String: Any] = ["command": command]
            if let value { body["value"] = value }
            if selectedSerial != "auto" {
                body["serialNumber"] = selectedSerial
            } else if let serial = nowPlaying?.deviceSerialNumber, !serial.isEmpty {
                body["serialNumber"] = serial
            }
            do {
                let data = try await post(path: "playback/command", body: body)
                let snap = try JSONDecoder().decode(BridgeSnapshot.self, from: data)
                applySnapshot(snap)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func fetchState() async {
        do {
            let url = processManager.baseURL.appendingPathComponent("state")
            let (data, _) = try await URLSession.shared.data(from: url)
            let snap = try JSONDecoder().decode(BridgeSnapshot.self, from: data)
            applySnapshot(snap)
        } catch {
            // Keep existing status if transient
        }
    }

    private func post(path: String, body: [String: Any]) async throws -> Data {
        var req = URLRequest(url: processManager.baseURL.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 15
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let errStr = obj["error"] as? String {
                throw NSError(domain: "NowPlayingAMZ", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: errStr])
            }
            throw NSError(domain: "NowPlayingAMZ", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "Bridge returned HTTP \(http.statusCode)"])
        }
        return data
    }

    private func startEventStream() {
        sseTask?.cancel()
        sseTask = Task { [weak self] in
            guard let self else { return }
            var backoffNs: UInt64 = 1_000_000_000
            while !Task.isCancelled {
                do {
                    var req = URLRequest(url: self.processManager.baseURL.appendingPathComponent("events"))
                    req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    req.timeoutInterval = 300

                    let (bytes, response) = try await URLSession.shared.bytes(for: req)
                    guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                        throw URLError(.badServerResponse)
                    }

                    backoffNs = 1_000_000_000

                    for try await line in bytes.lines {
                        if Task.isCancelled { break }
                        if line.hasPrefix("data: ") {
                            let jsonStr = String(line.dropFirst(6))
                            if let data = jsonStr.data(using: .utf8),
                               let snap = try? JSONDecoder().decode(BridgeSnapshot.self, from: data) {
                                self.applySnapshot(snap)
                            }
                        }
                    }
                } catch {
                    if Task.isCancelled { break }
                    try? await Task.sleep(nanoseconds: backoffNs)
                    backoffNs = min(backoffNs * 2, 10_000_000_000)
                }
            }
        }
    }

    private func startProgressTimer() {
        progressTask?.cancel()
        progressTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { break }
                if let np = self.nowPlaying, np.state == .playing, np.durationSeconds > 0 {
                    let elapsed = Int(Date().timeIntervalSince(self.lastProgressSyncDate))
                    self.displayProgressSeconds = min(np.durationSeconds, self.syncedProgressSeconds + max(0, elapsed))
                }
            }
        }
    }

    private func applySnapshot(_ snap: BridgeSnapshot) {
        status = snap.status
        errorMessage = snap.error
        proxyUrl = snap.proxyUrl
        wsConnected = snap.wsConnected
        devices = snap.devices
        selectedSerial = snap.selectedSerial
        nowPlaying = snap.nowPlaying

        if let region = AmazonRegion(rawValue: snap.amazonPage) {
            selectedRegion = region
        }

        if let np = snap.nowPlaying {
            syncedProgressSeconds = np.progressSeconds
            displayProgressSeconds = np.progressSeconds
            lastProgressSyncDate = Date()

            let deviceChanged = np.deviceSerialNumber != lastVolumeDeviceSerial
            if deviceChanged {
                lastVolumeDeviceSerial = np.deviceSerialNumber
                lastSentVolume = nil
                volumeSyncHoldUntil = .distantPast
                if let vol = np.volume {
                    sliderVolume = Double(vol)
                }
            } else if !isDraggingVolume, let vol = np.volume {
                if Date() >= volumeSyncHoldUntil || vol == lastSentVolume {
                    sliderVolume = Double(vol)
                    if vol == lastSentVolume {
                        volumeSyncHoldUntil = .distantPast
                    }
                }
            }
        } else {
            syncedProgressSeconds = 0
            displayProgressSeconds = 0
            lastVolumeDeviceSerial = nil
            lastSentVolume = nil
            volumeSyncHoldUntil = .distantPast
        }
    }
}
