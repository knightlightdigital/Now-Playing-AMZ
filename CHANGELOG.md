# Changelog

All notable changes to **Now Playing AMZ** are documented in this file.

## [1.0.1] - 2026-12-25

### Fixed
- **Auto-select active speaker groups**: Fixed polling in Auto mode stopping after the first 8 online devices, which prevented multi-room speaker groups (sorted after individual speakers) from being discovered and automatically selected at launch or on refresh.
- **Immediate Auto re-scan**: Switching back to Auto mode now immediately polls all online speakers and groups instead of waiting for the next poll interval.
- **Live speaker group updates**: Playback and media WebSocket events emitted on individual cluster member speakers now also refresh their parent WHA speaker group.

## [1.0.0] - 2026-12-25

### Added
- Native macOS menu bar app showing what is currently playing on Amazon Alexa speakers and multi-room speaker groups.
- Real-time playback metadata, album art, progress bar, transport controls (play/pause, next, previous), and volume control.
- Automatic active speaker selection and manual speaker picker.
- Local Amazon sign-in proxy with encrypted local cookie storage.
- Universal macOS `.dmg` build and GitHub Releases workflow.
