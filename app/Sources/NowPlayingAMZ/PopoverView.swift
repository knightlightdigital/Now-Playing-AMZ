import AppKit
import SwiftUI

struct PopoverView: View {
    @ObservedObject var client: AlexaBridgeClient

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            if client.showSettings {
                settingsView
            } else {
                mainContent
            }

            Divider()
            footerBar
        }
        .frame(width: 330)
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "hifispeaker.fill")
                .foregroundStyle(.tint)
            Text("Alexa Now Playing")
                .font(.headline)

            Spacer()

            statusPill

            if client.status == .connected {
                Button {
                    client.refreshNow()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.borderless)
                .help("Refresh now")
                .disabled(client.isBusy)
            }

            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    client.showSettings.toggle()
                }
            } label: {
                Image(systemName: client.showSettings ? "xmark.circle.fill" : "gearshape")
                    .font(.system(size: 13))
            }
            .buttonStyle(.borderless)
            .help(client.showSettings ? "Close settings" : "Settings")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var statusPill: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(statusColor)
                .frame(width: 7, height: 7)
            Text(statusText)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Color.primary.opacity(0.06), in: Capsule())
    }

    private var statusColor: Color {
        switch client.status {
        case .connected: return client.wsConnected ? .green : .yellow
        case .authenticating, .connecting, .bridgeStarting: return .orange
        case .unauthenticated: return .secondary
        case .error, .bridgeUnavailable: return .red
        }
    }

    private var statusText: String {
        switch client.status {
        case .connected: return client.wsConnected ? "Live" : "Polling"
        case .authenticating: return "Signing In"
        case .connecting: return "Connecting"
        case .bridgeStarting: return "Starting"
        case .unauthenticated: return "Signed Out"
        case .error, .bridgeUnavailable: return "Offline"
        }
    }

    // MARK: - Main Content

    @ViewBuilder
    private var mainContent: some View {
        switch client.status {
        case .bridgeStarting, .connecting:
            VStack(spacing: 10) {
                ProgressView()
                Text(client.status == .bridgeStarting ? "Starting local Alexa bridge…" : "Connecting to Alexa…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 36)

        case .bridgeUnavailable:
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.largeTitle)
                    .foregroundStyle(.orange)
                Text("Local Bridge Unavailable")
                    .font(.headline)
                if let err = client.errorMessage {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                Button("Retry") {
                    client.start()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(20)

        case .unauthenticated, .error:
            signInView

        case .authenticating:
            authenticatingView

        case .connected:
            connectedView
        }
    }

    private var signInView: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Connect your Alexa account")
                    .font(.subheadline.weight(.semibold))
                Text("Sign in with your Amazon account in a secure window. Credentials are stored in your macOS Keychain.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Picker("Amazon Region", selection: $client.selectedRegion) {
                ForEach(AmazonRegion.allCases) { region in
                    Text(region.label).tag(region)
                }
            }
            .pickerStyle(.menu)

            if let err = client.errorMessage {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                client.startAmazonLogin()
            } label: {
                HStack {
                    Spacer()
                    Image(systemName: "person.badge.key.fill")
                    Text("Sign in with Amazon")
                    Spacer()
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(client.isBusy)
        }
        .padding(16)
    }

    private var authenticatingView: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("Waiting for Amazon Sign-In…")
                .font(.subheadline.weight(.semibold))
            Text("Complete login in the Amazon sign-in window that opened. This popover will update automatically once signed in.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            HStack(spacing: 8) {
                Button("Show Sign-In Window") {
                    client.openLoginPage()
                }
                .buttonStyle(.borderedProminent)

                Button("Cancel") {
                    client.logout()
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(20)
    }

    private var connectedView: some View {
        VStack(spacing: 14) {
            nowPlayingCard
            if let np = client.nowPlaying, np.state != .idle || np.title != nil {
                if np.durationSeconds > 0 {
                    progressBar(np)
                }
                transportControls(np)
            }
            if let np = client.nowPlaying, np.volume != nil {
                volumeSlider(np)
            }
            speakerPicker
        }
        .padding(14)
    }

    private var nowPlayingCard: some View {
        HStack(spacing: 12) {
            artworkView(urlString: client.nowPlaying?.artUrl)

            VStack(alignment: .leading, spacing: 3) {
                if let np = client.nowPlaying, let title = np.title, !title.isEmpty {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(2)

                    if let artist = np.artist, !artist.isEmpty {
                        Text(artist)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    if let album = np.album, !album.isEmpty, album != np.artist {
                        Text(album)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }

                    HStack(spacing: 6) {
                        if let provider = np.provider, !provider.isEmpty {
                            Text(provider)
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                        }
                        Text(np.deviceName)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.top, 2)
                } else {
                    Text("Nothing Playing")
                        .font(.subheadline.weight(.semibold))
                    Text(client.devices.isEmpty
                         ? "No online Echo speakers detected."
                         : "Start music on any Alexa speaker to see it here.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 0)
        }
    }

    private func artworkView(urlString: String?) -> some View {
        Group {
            if let urlString, let url = URL(string: urlString) {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    default:
                        placeholderArt
                    }
                }
            } else {
                placeholderArt
            }
        }
        .frame(width: 68, height: 68)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
    }

    private var placeholderArt: some View {
        ZStack {
            LinearGradient(
                colors: [Color.accentColor.opacity(0.25), Color.accentColor.opacity(0.08)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: client.nowPlaying?.state == .playing ? "music.note" : "hifispeaker")
                .font(.title2)
                .foregroundStyle(.secondary)
        }
    }

    private func progressBar(_ np: NowPlaying) -> some View {
        let fraction = np.durationSeconds > 0
            ? min(1.0, max(0.0, Double(client.displayProgressSeconds) / Double(np.durationSeconds)))
            : 0.0

        return VStack(spacing: 4) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.12))
                        .frame(height: 4)
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: geo.size.width * fraction, height: 4)
                }
            }
            .frame(height: 4)

            HStack {
                Text(formatTime(client.displayProgressSeconds))
                Spacer()
                Text(formatTime(np.durationSeconds))
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    private func transportControls(_ np: NowPlaying) -> some View {
        HStack(spacing: 26) {
            Button {
                client.previousTrack()
            } label: {
                Image(systemName: "backward.fill")
                    .font(.title3)
            }
            .buttonStyle(.plain)
            .disabled(!np.canPrevious)
            .opacity(np.canPrevious ? 1.0 : 0.35)

            Button {
                client.togglePlayPause()
            } label: {
                Image(systemName: np.state == .playing ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 34))
            }
            .buttonStyle(.plain)
            .disabled(!np.canPlayPause)

            Button {
                client.nextTrack()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.title3)
            }
            .buttonStyle(.plain)
            .disabled(!np.canNext)
            .opacity(np.canNext ? 1.0 : 0.35)
        }
        .padding(.vertical, 2)
    }

    private func volumeSlider(_ np: NowPlaying) -> some View {
        let roundedVolume = Int(client.sliderVolume.rounded())
        return HStack(spacing: 8) {
            Image(systemName: np.muted || roundedVolume == 0 ? "speaker.slash.fill" : "speaker.wave.1.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 16)

            Slider(
                value: $client.sliderVolume,
                in: 0...100,
                step: 1,
                onEditingChanged: { editing in
                    client.isDraggingVolume = editing
                    if !editing {
                        client.setVolume(client.sliderVolume, immediate: true)
                    }
                }
            )
            .controlSize(.small)
            .onChange(of: client.sliderVolume) { newValue in
                if client.isDraggingVolume {
                    client.setVolume(newValue, immediate: false)
                }
            }

            Text("\(roundedVolume)%")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 32, alignment: .trailing)
        }
    }

    private var speakerPicker: some View {
        HStack(spacing: 8) {
            Image(systemName: "hifispeaker.2")
                .font(.caption)
                .foregroundStyle(.secondary)

            Picker("Speaker", selection: Binding(
                get: { client.selectedSerial },
                set: { client.selectDevice($0) }
            )) {
                Text("Auto (Active Speaker)").tag("auto")
                if !client.devices.isEmpty {
                    Divider()
                    ForEach(client.devices) { device in
                        let suffix = device.playbackState == .playing
                            ? " ♪"
                            : (!device.online ? " (Offline)" : "")
                        Text("\(device.name)\(suffix)").tag(device.serialNumber)
                    }
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
        }
    }

    // MARK: - Settings

    private var settingsView: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Menu Bar Display")
                .font(.subheadline.weight(.semibold))

            Picker("Show in menu bar", selection: $client.menuBarDisplayMode) {
                ForEach(MenuBarDisplayMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if client.menuBarDisplayMode != .iconOnly {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Max text length")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(client.maxMenuBarChars) chars")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(client.maxMenuBarChars) },
                            set: { client.maxMenuBarChars = Int($0.rounded()) }
                        ),
                        in: 16...60,
                        step: 2
                    )
                    .controlSize(.small)
                }
            }

            Divider()

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Amazon Region")
                        .font(.caption.weight(.medium))
                    Text(client.selectedRegion.rawValue)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if client.status == .connected || client.status == .authenticating {
                    Button("Sign Out", role: .destructive) {
                        client.logout()
                        client.showSettings = false
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
        .padding(16)
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack {
            if let err = client.errorMessage, client.status == .connected {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(1)
                    .help(err)
            } else {
                Text(client.devices.isEmpty ? "Now Playing AMZ" : "\(client.devices.filter(\.online).count) speakers online")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button("Quit") {
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(.borderless)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func formatTime(_ seconds: Int) -> String {
        let clamped = max(0, seconds)
        let mins = clamped / 60
        let secs = clamped % 60
        return String(format: "%d:%02d", mins, secs)
    }
}
