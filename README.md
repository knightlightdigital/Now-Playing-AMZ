<p align="center">
  <img src="assets/icon.svg" width="72" height="72" alt="Now Playing AMZ icon">
</p>

<h1 align="center">Now Playing AMZ</h1>

<p align="center">
  A lightweight, 100% native macOS menu bar app that displays what is currently playing on your Amazon Alexa / Echo speakers—with album artwork, live track progress, playback controls, volume slider, and multi-speaker switching.
</p>

## Features

- **Native SwiftUI menu bar player** — Lives cleanly in your macOS menu bar (no Dock icon, no Electron, no Node.js runtime) and shows `♪ Artist – Track` when music is playing.
- **Rich popover controls** — Album artwork, live track progress bar, play/pause/skip controls, absolute volume slider (including Echo stereo pairs and multi-room groups), and speaker picker.
- **Real-time updates** — Native Swift WebSocket push client (`URLSessionWebSocketTask`) for instant playback, track, and volume updates.
- **Local-only privacy & Keychain storage** — Sign in via an in-app `WKWebView` directly with Amazon; your session tokens are stored in your macOS Keychain with no third-party servers or analytics.
- **App Sandbox compliant** — Runs cleanly under macOS App Sandbox with only outbound network access (`com.apple.security.network.client`).

## Download

Download the latest universal macOS `.dmg` (Apple Silicon & Intel, macOS 13+) from the [**Releases**](https://github.com/knightlightdigital/Now-Playing-AMZ/releases/latest) page:

1. Open the downloaded `.dmg` and drag **Now Playing AMZ.app** into **Applications**.
2. Launch **Now Playing AMZ** from Applications.
3. *(Optional)* Add it to **System Settings → General → Login Items** to start automatically on login.

### First-Time Sign-In

1. Click the speaker icon in your macOS menu bar.
2. Choose your Amazon region (e.g., `amazon.com`, `amazon.co.uk`, `amazon.de`, `amazon.ca`, `amazon.co.jp`).
3. Click **Sign in with Amazon** to open the secure in-app sign-in window and complete Amazon login (including 2FA if enabled).
4. Once signed in, the app connects automatically and discovers your Echo speakers. You can sign out at any time from the popover menu.

## How It Works

Because Amazon does not provide an official public API for real-time Echo playback, **Now Playing AMZ** implements the full Alexa client natively in Swift (`app/`):

- **Authentication (`AlexaAuthManager` + `AmazonLoginWindowController`)** — In-app `WKWebView` Amazon OAuth PKCE sign-in, device token registration, automatic cookie refresh, and macOS Keychain persistence (`KeychainAuthStore`).
- **Alexa REST API (`AlexaAPIClient`)** — Native `URLSession` client for device discovery, now-playing metadata, playback transport commands, WHA absolute volume sequences, and multi-device volume sync.
- **Real-Time Push (`AlexaPushClient`)** — Native `URLSessionWebSocketTask` client with RSA-SHA256 `mac_dms` signing for live playback, track, progress, and volume events.

## Building from Source

### Requirements

- macOS 13 (Ventura) or later
- Xcode Command Line Tools (`xcode-select --install`)

### Build & Run Locally

```bash
./scripts/build-app.sh
open "dist/Now Playing AMZ.app"
```

### Development & Tests

```bash
# Run Swift unit tests
cd app && swift test

# Run the Swift app directly from source
cd app && swift run
```

### Packaging

- **Direct distribution (Developer ID + Notarized `.dmg`):**
  ```bash
  SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
  NOTARY_PROFILE="AC_PASSWORD" \
    ./scripts/release.sh
  ```
- **Mac App Store (`.pkg` for Transporter / App Store Connect):**
  ```bash
  APP_SIGN_IDENTITY="Apple Distribution: Your Name (TEAMID)" \
  INSTALLER_SIGN_IDENTITY="3rd Party Mac Developer Installer: Your Name (TEAMID)" \
  PROVISIONING_PROFILE="/path/to/NowPlayingAMZ.provisionprofile" \
    ./scripts/release-mas.sh
  ```

## Acknowledgments & Unofficial Amazon Endpoints

The protocol implementation in this native Swift client was informed by the open-source community documentation and reference implementations in [`alexa-remote2`](https://github.com/Apollon77/alexa-remote) and [`alexa-cookie2`](https://github.com/Apollon77/alexa-cookie) (by Apollon77, MIT License), interfacing with Amazon's unofficial Alexa endpoints:

- Device discovery (`/api/devices-v2/device`)
- Now-playing metadata and playback state (`/api/np/player`)
- Playback transport commands (`/api/np/command`)
- Absolute volume sequence commands (`/api/behaviors/preview`, `Alexa.DeviceControls.Volume`)
- Multi-device volume state (`/api/devices/deviceType/dsn/audio/v1/allDeviceVolumes`)
- Real-time playback, media, and volume push events via Amazon's Alexa WebSocket push service

> **Disclaimer:** Now Playing AMZ is an independent open-source project and is not affiliated with, endorsed by, or sponsored by Amazon. Amazon, Alexa, and Echo are trademarks of Amazon.com, Inc. or its affiliates. Because this app relies on unofficial Alexa endpoints, future changes by Amazon may affect compatibility.
