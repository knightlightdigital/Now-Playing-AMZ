import AppKit
import Foundation
import SwiftUI

/// Native in-process Alexa state store, auth coordinator, and adaptive poller.
/// (Keeps the `AlexaBridgeClient` symbol name for drop-in UI compatibility.)
@MainActor
final class AlexaBridgeClient: ObservableObject {
    @Published var status: ConnectionStatus = .connecting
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

    private let authStore: KeychainAuthStore
    private let authManager: AlexaAuthManager
    private let apiClient: AlexaAPIClient
    private let pushClient: AlexaPushClient
    private let loginWindowController: AmazonLoginWindowController

    private var credentials: AlexaCredentials?
    private var rawDevices: [AlexaDevice] = []
    private var playerBySerial: [String: NowPlaying] = [:]
    private var volumeBySerial: [String: DeviceVolume] = [:]
    private var volumeCommandHoldUntil: [String: Date] = [:]
    private var deviceRefreshTasks: [String: Task<Void, Never>] = [:]
    private var lastActiveSerial: String?

    private var pollTask: Task<Void, Never>?
    private var progressTask: Task<Void, Never>?
    private var volumeDebounceTask: Task<Void, Never>?
    private var volumeSendTask: Task<Void, Never>?
    private var volumeReconcileTask: Task<Void, Never>?
    private var isPollingPlayers = false
    private var isRefreshingSession = false

    private var lastSentVolume: Int?
    private var lastVolumeDeviceSerial: String?
    private var volumeSyncHoldUntil: Date = .distantPast
    private var lastProgressSyncDate: Date = Date()
    private var syncedProgressSeconds: Int = 0
    private var lastTrackEndRefreshKey: String?

    private static let cookieRefreshInterval: TimeInterval = 4 * 24 * 60 * 60

    init(
        authStore: KeychainAuthStore = KeychainAuthStore(),
        authManager: AlexaAuthManager = AlexaAuthManager(),
        apiClient: AlexaAPIClient = AlexaAPIClient(),
        pushClient: AlexaPushClient = AlexaPushClient()
    ) {
        self.authStore = authStore
        self.authManager = authManager
        self.apiClient = apiClient
        self.pushClient = pushClient
        self.loginWindowController = AmazonLoginWindowController()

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
            await bootFromKeychain()
        }
    }

    func shutdown() {
        pollTask?.cancel()
        progressTask?.cancel()
        volumeDebounceTask?.cancel()
        volumeSendTask?.cancel()
        volumeReconcileTask?.cancel()
        cancelDeviceRefreshTasks()
        pushClient.stop()
        loginWindowController.close()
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

    // MARK: - Authentication Actions

    func startAmazonLogin() {
        pollTask?.cancel()
        cancelDeviceRefreshTasks()
        pushClient.stop()
        wsConnected = false
        errorMessage = nil
        isBusy = true

        do {
            let preferredLocale = Locale.preferredLanguages.first ?? Locale.current.identifier
            let oauthSession = try authManager.prepareOAuthSession(
                amazonPage: selectedRegion.rawValue,
                preferredLocale: preferredLocale
            )
            status = .authenticating
            isBusy = false

            loginWindowController.present(oauthSession: oauthSession) { [weak self] result in
                guard let self else { return }
                Task { @MainActor in
                    await self.handleWebViewAuthResult(result, oauthSession: oauthSession)
                }
            }
        } catch {
            isBusy = false
            status = .error
            errorMessage = error.localizedDescription
        }
    }

    func openLoginPage() {
        loginWindowController.bringToFront()
    }

    func logout() {
        pollTask?.cancel()
        volumeDebounceTask?.cancel()
        volumeSendTask?.cancel()
        volumeReconcileTask?.cancel()
        cancelDeviceRefreshTasks()
        pushClient.stop()
        loginWindowController.close()

        authStore.clear()
        credentials = nil
        apiClient.updateCredentials(nil)

        rawDevices = []
        devices = []
        playerBySerial = [:]
        volumeBySerial = [:]
        volumeCommandHoldUntil = [:]
        selectedSerial = "auto"
        lastActiveSerial = nil
        nowPlaying = nil
        wsConnected = false
        proxyUrl = nil
        errorMessage = nil
        status = .unauthenticated
        syncProgressAndSlider(for: nil)
    }

    // MARK: - Playback & Device Actions

    func selectDevice(_ serialNumber: String) {
        selectedSerial = serialNumber.isEmpty ? "auto" : serialNumber
        publishState()

        guard status == .connected else { return }
        Task {
            if selectedSerial == "auto" {
                await pollPlayers()
            } else {
                await refreshSingleDevice(selectedSerial, emit: true)
            }
        }
    }

    func togglePlayPause() {
        let cmd: AlexaTransportCommand = (nowPlaying?.state == .playing) ? .pause : .play
        sendTransport(cmd)
    }

    func nextTrack() {
        sendTransport(.next)
    }

    func previousTrack() {
        sendTransport(.previous)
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
            // Keep drag debounce conservative so /api/behaviors/preview doesn't hit Amazon's rate limit
            try? await Task.sleep(nanoseconds: 750_000_000)
            guard !Task.isCancelled else { return }
            if clamped == lastSentVolume && targetSerial == lastVolumeDeviceSerial {
                return
            }
            commitVolume(clamped, for: targetSerial)
        }
    }

    func refreshNow() {
        guard status == .connected else { return }
        Task {
            isBusy = true
            defer { isBusy = false }
            await fetchDevices()
            await pollPlayers()
        }
    }

    // MARK: - Boot & Auth Helpers

    private func bootFromKeychain() async {
        guard let saved = authStore.load() else {
            status = .unauthenticated
            return
        }

        status = .connecting
        errorMessage = nil
        if let region = AmazonRegion(rawValue: saved.amazonPage) {
            selectedRegion = region
        }

        var activeCreds = saved
        if Date().timeIntervalSince(saved.tokenDate) >= Self.cookieRefreshInterval {
            do {
                activeCreds = try await authManager.refreshSession(saved)
                authStore.save(activeCreds)
            } catch {
                // Fall through and try existing cookies first; if 401 we'll prompt sign-in
            }
        }

        credentials = activeCreds
        apiClient.updateCredentials(activeCreds)

        do {
            try await connectAndLoadInitialState()
        } catch AlexaAPIError.unauthorized {
            if await attemptSessionRefresh() {
                do {
                    try await connectAndLoadInitialState()
                    return
                } catch {
                    handleExpiredSession()
                    return
                }
            }
            handleExpiredSession()
        } catch {
            status = .error
            errorMessage = error.localizedDescription
        }
    }

    private func handleWebViewAuthResult(
        _ result: Result<(code: String, cookies: [HTTPCookie]), Error>,
        oauthSession: AlexaOAuthSession
    ) async {
        switch result {
        case .failure(let error):
            if case AlexaAuthError.cancelled = error {
                status = .unauthenticated
                errorMessage = nil
            } else {
                status = .error
                errorMessage = error.localizedDescription
            }
        case .success(let payload):
            status = .connecting
            errorMessage = nil
            isBusy = true
            defer { isBusy = false }

            do {
                let creds = try await authManager.completeAuthorization(
                    authorizationCode: payload.code,
                    oauthSession: oauthSession,
                    webViewCookies: payload.cookies
                )
                authStore.save(creds)
                credentials = creds
                apiClient.updateCredentials(creds)
                if let region = AmazonRegion(rawValue: creds.amazonPage) {
                    selectedRegion = region
                }
                try await connectAndLoadInitialState()
            } catch {
                status = .error
                errorMessage = error.localizedDescription
            }
        }
    }

    private func connectAndLoadInitialState() async throws {
        let fetched = try await apiClient.fetchDevices()
        rawDevices = fetched
        status = .connected
        errorMessage = nil
        publishState()

        await pollPlayers()
        startPushConnection()
        startPollingLoop()
    }

    private func attemptSessionRefresh() async -> Bool {
        guard !isRefreshingSession, let current = credentials else { return false }
        isRefreshingSession = true
        defer { isRefreshingSession = false }

        do {
            let refreshed = try await authManager.refreshSession(current)
            authStore.save(refreshed)
            credentials = refreshed
            apiClient.updateCredentials(refreshed)
            if status == .connected {
                startPushConnection()
            }
            return true
        } catch {
            return false
        }
    }

    private func handleExpiredSession() {
        pollTask?.cancel()
        cancelDeviceRefreshTasks()
        pushClient.stop()
        wsConnected = false
        status = .unauthenticated
        errorMessage = "Amazon session expired. Please sign in again."
    }

    // MARK: - Real-Time Push

    private func startPushConnection() {
        guard let creds = credentials else { return }
        pushClient.start(credentials: creds) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handlePushEvent(event)
            }
        }
    }

    private func handlePushEvent(_ event: AlexaPushEvent) {
        guard status == .connected else { return }

        switch event {
        case .connected:
            wsConnected = true

        case .disconnected:
            wsConnected = false

        case .audioPlayerStateChange(let serial, let audioState):
            if audioState == "PLAYING" {
                lastActiveSerial = serial
            }
            // Optimistically update PLAYING / INTERRUPTED immediately; for FINISHED, let the
            // short refresh confirm whether playback stopped or transitioned to the next track
            // so the menu bar doesn't flicker blank between songs.
            if audioState != "FINISHED", let existing = playerBySerial[serial] {
                let mappedState: PlaybackState
                switch audioState {
                case "PLAYING": mappedState = .playing
                case "INTERRUPTED": mappedState = .paused
                default: mappedState = existing.state
                }
                playerBySerial[serial] = NowPlaying(
                    deviceSerialNumber: existing.deviceSerialNumber,
                    deviceName: existing.deviceName,
                    state: mappedState,
                    title: existing.title,
                    artist: existing.artist,
                    album: existing.album,
                    provider: existing.provider,
                    artUrl: existing.artUrl,
                    volume: existing.volume,
                    muted: existing.muted,
                    progressSeconds: existing.progressSeconds,
                    durationSeconds: existing.durationSeconds,
                    canPlayPause: existing.canPlayPause,
                    canNext: existing.canNext,
                    canPrevious: existing.canPrevious,
                    updatedAt: AlexaParser.isoNow()
                )
                publishState()
            }
            scheduleDeviceAndParentGroupRefresh(serial, delayMs: 500, followUpDelayMs: 2000)

        case .mediaChange(let serial):
            lastActiveSerial = serial
            scheduleDeviceAndParentGroupRefresh(serial, delayMs: 400, followUpDelayMs: 1600)

        case .mediaQueueChange(let serial):
            scheduleDeviceAndParentGroupRefresh(serial, delayMs: 500, followUpDelayMs: 1600)

        case .mediaProgressChange(let serial, let progressMs, let lengthMs):
            if let existing = playerBySerial[serial] {
                let progressSec = max(0, Int((Double(progressMs) / 1000.0).rounded()))
                let durationSec: Int
                if let len = lengthMs, len > 0 {
                    durationSec = Int((Double(len) / 1000.0).rounded())
                } else {
                    durationSec = existing.durationSeconds
                }
                let trackLikelyChanged = (existing.progressSeconds > 5 && progressSec <= 3)
                    || (durationSec > 0 && existing.durationSeconds > 0 && durationSec != existing.durationSeconds)
                playerBySerial[serial] = NowPlaying(
                    deviceSerialNumber: existing.deviceSerialNumber,
                    deviceName: existing.deviceName,
                    state: existing.state,
                    title: existing.title,
                    artist: existing.artist,
                    album: existing.album,
                    provider: existing.provider,
                    artUrl: existing.artUrl,
                    volume: existing.volume,
                    muted: existing.muted,
                    progressSeconds: progressSec,
                    durationSeconds: durationSec,
                    canPlayPause: existing.canPlayPause,
                    canNext: existing.canNext,
                    canPrevious: existing.canPrevious,
                    updatedAt: AlexaParser.isoNow()
                )
                publishState()
                if trackLikelyChanged {
                    scheduleDeviceAndParentGroupRefresh(serial, delayMs: 300, followUpDelayMs: 1500)
                }
            }

        case .contentFocusChange(let serial):
            lastActiveSerial = serial
            scheduleDeviceAndParentGroupRefresh(serial, delayMs: 400, followUpDelayMs: 1600)

        case .volumeChange(let serial, let vol, let muted):
            let now = Date()
            let isoNow = AlexaParser.isoNow()

            func applyIfAllowed(to targetSerial: String) -> Bool {
                let holdUntil = volumeCommandHoldUntil[targetSerial] ?? .distantPast
                if now < holdUntil, let cached = volumeBySerial[targetSerial], cached.volume != vol {
                    return false
                }
                volumeBySerial[targetSerial] = DeviceVolume(volume: vol, muted: muted, updatedAt: now)
                if let existing = playerBySerial[targetSerial] {
                    playerBySerial[targetSerial] = NowPlaying(
                        deviceSerialNumber: existing.deviceSerialNumber,
                        deviceName: existing.deviceName,
                        state: existing.state,
                        title: existing.title,
                        artist: existing.artist,
                        album: existing.album,
                        provider: existing.provider,
                        artUrl: existing.artUrl,
                        volume: vol,
                        muted: muted,
                        progressSeconds: existing.progressSeconds,
                        durationSeconds: existing.durationSeconds,
                        canPlayPause: existing.canPlayPause,
                        canNext: existing.canNext,
                        canPrevious: existing.canPrevious,
                        updatedAt: isoNow
                    )
                }
                return true
            }

            var changed = applyIfAllowed(to: serial)
            for dev in rawDevices where dev.isGroup && dev.clusterMembers.contains(serial) {
                if applyIfAllowed(to: dev.serialNumber) {
                    changed = true
                }
            }
            if changed {
                publishState()
            }
        }
    }

    private func scheduleDeviceAndParentGroupRefresh(
        _ serialNumber: String,
        delayMs: UInt64,
        followUpDelayMs: UInt64? = nil
    ) {
        scheduleDeviceRefresh(serialNumber, delayMs: delayMs, followUpDelayMs: followUpDelayMs)
        for dev in rawDevices where dev.isGroup && dev.clusterMembers.contains(serialNumber) {
            scheduleDeviceRefresh(dev.serialNumber, delayMs: delayMs, followUpDelayMs: followUpDelayMs)
        }
    }

    private func scheduleDeviceRefresh(
        _ serialNumber: String,
        delayMs: UInt64,
        followUpDelayMs: UInt64? = nil
    ) {
        deviceRefreshTasks[serialNumber]?.cancel()
        deviceRefreshTasks[serialNumber] = Task { [weak self] in
            let initialTitle = self?.playerBySerial[serialNumber]?.title
            try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.refreshSingleDevice(serialNumber, emit: true)

            if let followUp = followUpDelayMs, followUp > delayMs {
                let updated = self.playerBySerial[serialNumber]
                let needsFollowUp = (updated?.title == initialTitle)
                    || (updated?.state == .idle)
                    || (updated?.title == nil)
                if needsFollowUp {
                    try? await Task.sleep(nanoseconds: (followUp - delayMs) * 1_000_000)
                    guard !Task.isCancelled else { return }
                    await self.refreshSingleDevice(serialNumber, emit: true)
                }
            }
            self.deviceRefreshTasks.removeValue(forKey: serialNumber)
        }
    }

    private func cancelDeviceRefreshTasks() {
        for task in deviceRefreshTasks.values {
            task.cancel()
        }
        deviceRefreshTasks.removeAll()
    }

    // MARK: - Polling & Device Sync

    private func startPollingLoop() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            var tickCount = 0
            while !Task.isCancelled {
                guard let self else { break }
                let activePlayingSerial: String? = {
                    guard let np = self.nowPlaying, np.state == .playing, !np.deviceSerialNumber.isEmpty else {
                        return nil
                    }
                    return np.deviceSerialNumber
                }()

                // While actively playing, poll just the active speaker every 3s (1 lightweight request)
                // for fast track updates without triggering rate limits; full-scan all speakers every ~30s.
                let delaySeconds: UInt64 = (activePlayingSerial != nil) ? 3 : 12
                try? await Task.sleep(nanoseconds: delaySeconds * 1_000_000_000)
                guard !Task.isCancelled, self.status == .connected else { break }

                tickCount += 1
                if let serial = activePlayingSerial, tickCount % 10 != 0 {
                    await self.refreshSingleDevice(serial, emit: true)
                } else {
                    if tickCount % 20 == 0 {
                        await self.fetchDevices()
                    }
                    await self.pollPlayers()
                }
            }
        }
    }

    private func fetchDevices() async {
        do {
            rawDevices = try await withAuthRetry {
                try await self.apiClient.fetchDevices()
            }
            publishState()
        } catch AlexaAPIError.unauthorized {
            handleExpiredSession()
        } catch {
            // Keep existing device list on transient failure
        }
    }

    private func pollPlayers() async {
        guard status == .connected, !isPollingPlayers else { return }
        isPollingPlayers = true
        defer { isPollingPlayers = false }

        let targets: [AlexaDevice]
        if selectedSerial != "auto" {
            targets = rawDevices.filter { $0.serialNumber == selectedSerial }
        } else {
            targets = rawDevices.filter(\.online)
        }

        async let volumesTask: Void = fetchAllDeviceVolumes(emit: false)

        // Poll online devices in small batches (4 at a time) to stay well under Amazon's rate limit
        let batchSize = 4
        var idx = 0
        while idx < targets.count {
            let end = min(idx + batchSize, targets.count)
            let batch = targets[idx..<end]
            await withTaskGroup(of: Void.self) { group in
                for device in batch {
                    group.addTask { [weak self] in
                        await self?.refreshSingleDevice(device.serialNumber, emit: false)
                    }
                }
            }
            idx = end
        }

        await volumesTask
        publishState()
    }

    private func refreshSingleDevice(_ serialNumber: String, emit: Bool) async {
        guard let device = rawDevices.first(where: { $0.serialNumber == serialNumber }) else { return }
        do {
            var parsed = try await withAuthRetry {
                try await self.apiClient.fetchPlayerInfo(for: device)
            }
            let now = Date()
            let holdUntil = volumeCommandHoldUntil[serialNumber] ?? .distantPast
            if !device.isGroup, let vol = parsed.volume, now >= holdUntil, volumeBySerial[serialNumber] == nil {
                volumeBySerial[serialNumber] = DeviceVolume(volume: vol, muted: parsed.muted, updatedAt: now)
            }
            let resolved = resolveDeviceVolume(device: device, fallbackPlayer: parsed)
            parsed = NowPlaying(
                deviceSerialNumber: parsed.deviceSerialNumber,
                deviceName: parsed.deviceName,
                state: parsed.state,
                title: parsed.title,
                artist: parsed.artist,
                album: parsed.album,
                provider: parsed.provider,
                artUrl: parsed.artUrl,
                volume: resolved.volume,
                muted: resolved.muted,
                progressSeconds: parsed.progressSeconds,
                durationSeconds: parsed.durationSeconds,
                canPlayPause: parsed.canPlayPause,
                canNext: parsed.canNext,
                canPrevious: parsed.canPrevious,
                updatedAt: parsed.updatedAt
            )
            playerBySerial[serialNumber] = parsed
            if parsed.state == .playing {
                lastActiveSerial = serialNumber
            }
            if emit {
                publishState()
            }
        } catch AlexaAPIError.unauthorized {
            handleExpiredSession()
        } catch {
            // Ignore transient per-device error
        }
    }

    private func fetchAllDeviceVolumes(emit: Bool) async {
        do {
            let parsedVolumes = try await withAuthRetry {
                try await self.apiClient.fetchAllDeviceVolumes()
            }
            let now = Date()
            let isoNow = AlexaParser.isoNow()
            for (serial, entry) in parsedVolumes {
                let holdUntil = volumeCommandHoldUntil[serial] ?? .distantPast
                if now < holdUntil { continue }
                volumeBySerial[serial] = entry
                if let existing = playerBySerial[serial] {
                    playerBySerial[serial] = NowPlaying(
                        deviceSerialNumber: existing.deviceSerialNumber,
                        deviceName: existing.deviceName,
                        state: existing.state,
                        title: existing.title,
                        artist: existing.artist,
                        album: existing.album,
                        provider: existing.provider,
                        artUrl: existing.artUrl,
                        volume: entry.volume,
                        muted: entry.muted,
                        progressSeconds: existing.progressSeconds,
                        durationSeconds: existing.durationSeconds,
                        canPlayPause: existing.canPlayPause,
                        canNext: existing.canNext,
                        canPrevious: existing.canPrevious,
                        updatedAt: isoNow
                    )
                }
            }
            if emit {
                publishState()
            }
        } catch AlexaAPIError.unauthorized {
            handleExpiredSession()
        } catch {
            // Non-fatal
        }
    }

    // MARK: - Playback & Volume Commands

    private var activeVolumeSerial: String? {
        if selectedSerial != "auto" {
            return selectedSerial
        }
        if let serial = nowPlaying?.deviceSerialNumber, !serial.isEmpty {
            return serial
        }
        return nil
    }

    private func resolveTargetDevice(preferredSerial: String? = nil) -> AlexaDevice? {
        let active = AlexaParser.selectActiveNowPlaying(
            playerBySerial: playerBySerial,
            devices: rawDevices,
            preferredSerial: preferredSerial ?? selectedSerial,
            lastActiveSerial: lastActiveSerial
        )
        let targetSerial = preferredSerial ?? active?.deviceSerialNumber
        guard let serial = targetSerial else { return nil }
        return rawDevices.first(where: { $0.serialNumber == serial })
    }

    private func sendTransport(_ command: AlexaTransportCommand) {
        guard status == .connected, let device = resolveTargetDevice() else { return }
        let serial = device.serialNumber

        Task {
            do {
                try await withAuthRetry {
                    try await self.apiClient.sendTransportCommand(command, to: device)
                }

                // Optimistic local state update
                if let current = playerBySerial[serial] {
                    let nextState: PlaybackState
                    switch command {
                    case .play: nextState = .playing
                    case .pause: nextState = .paused
                    default: nextState = current.state
                    }
                    playerBySerial[serial] = NowPlaying(
                        deviceSerialNumber: current.deviceSerialNumber,
                        deviceName: current.deviceName,
                        state: nextState,
                        title: current.title,
                        artist: current.artist,
                        album: current.album,
                        provider: current.provider,
                        artUrl: current.artUrl,
                        volume: current.volume,
                        muted: current.muted,
                        progressSeconds: current.progressSeconds,
                        durationSeconds: current.durationSeconds,
                        canPlayPause: current.canPlayPause,
                        canNext: current.canNext,
                        canPrevious: current.canPrevious,
                        updatedAt: AlexaParser.isoNow()
                    )
                    publishState()
                }

                try? await Task.sleep(nanoseconds: 600_000_000)
                await refreshSingleDevice(serial, emit: true)
                if command == .next || command == .previous {
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    await refreshSingleDevice(serial, emit: true)
                }
            } catch AlexaAPIError.unauthorized {
                handleExpiredSession()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func commitVolume(_ clamped: Int, for serial: String?) {
        lastSentVolume = clamped
        lastVolumeDeviceSerial = serial
        volumeSyncHoldUntil = Date().addingTimeInterval(2.5)

        guard status == .connected, let device = resolveTargetDevice(preferredSerial: serial) else { return }
        let targetSerial = device.serialNumber
        let holdUntil = Date().addingTimeInterval(2.5)
        volumeCommandHoldUntil[targetSerial] = holdUntil
        if device.isGroup {
            for member in device.clusterMembers {
                volumeCommandHoldUntil[member] = holdUntil
            }
        }

        volumeSendTask?.cancel()
        volumeSendTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.withAuthRetry {
                    try await self.apiClient.sendAbsoluteVolume(clamped, to: device)
                }
                guard !Task.isCancelled else { return }
                self.errorMessage = nil
                let now = Date()
                let entry = DeviceVolume(volume: clamped, muted: clamped == 0, updatedAt: now)
                self.volumeBySerial[targetSerial] = entry
                if device.isGroup {
                    for member in device.clusterMembers {
                        self.volumeBySerial[member] = entry
                    }
                }
                self.publishState()

                self.volumeReconcileTask?.cancel()
                self.volumeReconcileTask = Task { [weak self = self] in
                    try? await Task.sleep(nanoseconds: 2_600_000_000)
                    guard !Task.isCancelled else { return }
                    await self?.fetchAllDeviceVolumes(emit: true)
                }
            } catch AlexaAPIError.unauthorized {
                self.handleExpiredSession()
            } catch is CancellationError {
                return
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    private func withAuthRetry<T>(_ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch AlexaAPIError.unauthorized {
            if await attemptSessionRefresh() {
                return try await operation()
            }
            throw AlexaAPIError.unauthorized
        }
    }

    // MARK: - State Publishing & Volume Resolution

    private func resolveDeviceVolume(device: AlexaDevice, fallbackPlayer: NowPlaying?) -> (volume: Int?, muted: Bool) {
        if let cached = volumeBySerial[device.serialNumber] {
            return (cached.volume, cached.muted)
        }
        if device.isGroup && !device.clusterMembers.isEmpty {
            let entries = device.clusterMembers.compactMap { volumeBySerial[$0] }
            if !entries.isEmpty {
                let avg = Int((Double(entries.reduce(0) { $0 + $1.volume }) / Double(entries.count)).rounded())
                let allMuted = entries.allSatisfy(\.muted)
                return (avg, allMuted)
            }
            return (nil, false)
        }
        if !device.isGroup, let vol = fallbackPlayer?.volume {
            return (vol, fallbackPlayer?.muted ?? false)
        }
        return (nil, false)
    }

    private func publishState() {
        var resolvedNowPlaying = AlexaParser.selectActiveNowPlaying(
            playerBySerial: playerBySerial,
            devices: rawDevices,
            preferredSerial: selectedSerial,
            lastActiveSerial: lastActiveSerial
        )

        if let np = resolvedNowPlaying,
           let dev = rawDevices.first(where: { $0.serialNumber == np.deviceSerialNumber }) {
            let vol = resolveDeviceVolume(device: dev, fallbackPlayer: np)
            if vol.volume != np.volume || vol.muted != np.muted {
                resolvedNowPlaying = NowPlaying(
                    deviceSerialNumber: np.deviceSerialNumber,
                    deviceName: np.deviceName,
                    state: np.state,
                    title: np.title,
                    artist: np.artist,
                    album: np.album,
                    provider: np.provider,
                    artUrl: np.artUrl,
                    volume: vol.volume,
                    muted: vol.muted,
                    progressSeconds: np.progressSeconds,
                    durationSeconds: np.durationSeconds,
                    canPlayPause: np.canPlayPause,
                    canNext: np.canNext,
                    canPrevious: np.canPrevious,
                    updatedAt: np.updatedAt
                )
            }
        }

        devices = rawDevices.map { dev in
            let player = playerBySerial[dev.serialNumber]
            let vol = resolveDeviceVolume(device: dev, fallbackPlayer: player)
            return AlexaDevice(
                serialNumber: dev.serialNumber,
                name: dev.name,
                deviceFamily: dev.deviceFamily,
                deviceType: dev.deviceType,
                online: dev.online,
                isGroup: dev.isGroup,
                clusterMembers: dev.clusterMembers,
                deviceOwnerCustomerId: dev.deviceOwnerCustomerId,
                playbackState: player?.state ?? .idle,
                currentTitle: player?.title,
                volume: vol.volume
            )
        }

        nowPlaying = resolvedNowPlaying
        syncProgressAndSlider(for: resolvedNowPlaying)
    }

    private func syncProgressAndSlider(for np: NowPlaying?) {
        if let np {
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

    private func startProgressTimer() {
        progressTask?.cancel()
        progressTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { break }
                if let np = self.nowPlaying, np.state == .playing, np.durationSeconds > 0 {
                    let elapsed = Int(Date().timeIntervalSince(self.lastProgressSyncDate))
                    let nextSec = min(np.durationSeconds, self.syncedProgressSeconds + max(0, elapsed))
                    self.displayProgressSeconds = nextSec

                    // Proactively refresh right as a track finishes so natural transitions update immediately
                    if nextSec >= np.durationSeconds {
                        let trackKey = "\(np.deviceSerialNumber)|\(np.title ?? "")|\(np.durationSeconds)"
                        if self.lastTrackEndRefreshKey != trackKey {
                            self.lastTrackEndRefreshKey = trackKey
                            self.scheduleDeviceAndParentGroupRefresh(
                                np.deviceSerialNumber,
                                delayMs: 800,
                                followUpDelayMs: 2200
                            )
                        }
                    }
                }
            }
        }
    }
}
