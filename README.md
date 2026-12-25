<p align="center">
  <img src="assets/icon.svg" width="72" height="72" alt="Now Playing AMZ icon">
</p>

<h1 align="center">Now Playing AMZ</h1>

<p align="center">
  A native macOS menu bar app that displays what is currently playing on your Amazon Alexa / Echo speakers—with album artwork, live track progress, playback controls, volume slider, and multi-speaker switching.
</p>

## Features

- **Menu bar player** — Lives cleanly in your macOS menu bar (no Dock icon) and shows `♪ Artist – Track` when music is playing.
- **Rich popover controls** — Album artwork, live track progress bar, play/pause/skip controls, absolute volume slider (including Echo stereo pairs and multi-room groups), and speaker picker.
- **Real-time updates** — Receives live playback and volume updates over Alexa's push connection without heavy polling.
- **Local-only privacy** — Your Amazon session stays on your Mac; no third-party servers or analytics are involved.

## Download

Download the latest universal macOS `.dmg` (Apple Silicon & Intel, macOS 13+) from the [**Releases**](https://github.com/knightlightdigital/Now-Playing-AMZ/releases/latest) page:

1. Open the downloaded `.dmg` and drag **Now Playing AMZ.app** into **Applications**.
2. Launch **Now Playing AMZ** from Applications.
3. *(Optional)* Add it to **System Settings → General → Login Items** to start automatically on login.

### First-Time Sign-In

1. Click the speaker icon in your macOS menu bar.
2. Choose your Amazon region (e.g., `amazon.com`, `amazon.co.uk`, `amazon.de`, `amazon.ca`, `amazon.co.jp`).
3. Click **Sign in with Amazon** to open a local sign-in page in your browser and complete Amazon login (including 2FA if enabled).
4. Once signed in, the app connects automatically and discovers your Echo speakers. You can sign out at any time from the popover menu.

## How It Works

Because Amazon does not provide an official public API for real-time Echo playback, **Now Playing AMZ** pairs two lightweight local components:

1. **Native macOS Menu Bar App (`app/`)** — A SwiftUI `MenuBarExtra` app targeting macOS 13 (Ventura) and later.
2. **Local Alexa Bridge (`bridge/`)** — A loopback-only (`127.0.0.1`) Node.js helper managed automatically by the Mac app. It handles Amazon browser sign-in, automatic session refresh, real-time WebSocket playback events, and Server-Sent Events (SSE) streaming to the menu bar UI.

## Building from Source

### Requirements

- macOS 13 (Ventura) or later
- Xcode Command Line Tools (`xcode-select --install`)
- Node.js 18+ (e.g., `brew install node`)

### Build & Run Locally

```bash
./scripts/build-app.sh
open "dist/Now Playing AMZ.app"
```

### Development & Tests

```bash
# Run bridge unit tests
cd bridge && npm test

# Run the Swift app directly from source
cd app && swift run
```

## Open-Source Acknowledgments & Unofficial Amazon Endpoints

This project relies on open-source community libraries that interface with Amazon's unofficial Alexa web and mobile endpoints:

- **[`alexa-remote2`](https://github.com/Apollon77/alexa-remote)** (by Ingo Fischer / Apollon77, MIT License; originally based on `alexa-remote` by Soef) — Provides the Node.js client for Amazon's Alexa endpoints, including:
  - Device discovery (`/api/devices-v2/device`)
  - Now-playing metadata and playback state (`/api/np/player`)
  - Playback transport commands (`/api/np/command`)
  - Absolute volume sequence commands (`/api/behaviors/preview`, `Alexa.DeviceControls.Volume`)
  - Multi-device volume state (`/api/devices/deviceType/dsn/audio/v1/allDeviceVolumes`)
  - Real-time playback, media, and volume push events via Amazon's Alexa WebSocket/MQTT service
- **[`alexa-cookie2`](https://github.com/Apollon77/alexa-cookie)** (by Apollon77, MIT License) — Provides the local loopback browser proxy flow and automatic cookie refresh across regional Amazon domains.
- **[Node.js](https://nodejs.org)** (MIT License) — Bundled as a standalone runtime inside the `.app` bundle so end users do not need to install Node.js separately.

> **Disclaimer:** Now Playing AMZ is an independent open-source project and is not affiliated with, endorsed by, or sponsored by Amazon. Amazon, Alexa, and Echo are trademarks of Amazon.com, Inc. or its affiliates. Because this app relies on unofficial Alexa endpoints, future changes by Amazon may affect compatibility.
