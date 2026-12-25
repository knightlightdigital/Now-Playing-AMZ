import Foundation

enum ConnectionStatus: String, Codable {
    case unauthenticated
    case authenticating
    case connecting
    case connected
    case error
    case bridgeStarting
    case bridgeUnavailable
}

enum PlaybackState: String, Codable {
    case playing = "PLAYING"
    case paused = "PAUSED"
    case idle = "IDLE"
}

struct AlexaDevice: Codable, Identifiable, Equatable {
    let serialNumber: String
    let name: String
    let deviceFamily: String
    let deviceType: String
    let online: Bool
    let isGroup: Bool
    let playbackState: PlaybackState?
    let currentTitle: String?
    let volume: Int?

    var id: String { serialNumber }
}

struct NowPlaying: Codable, Equatable {
    let deviceSerialNumber: String
    let deviceName: String
    let state: PlaybackState
    let title: String?
    let artist: String?
    let album: String?
    let provider: String?
    let artUrl: String?
    let volume: Int?
    let muted: Bool
    let progressSeconds: Int
    let durationSeconds: Int
    let canPlayPause: Bool
    let canNext: Bool
    let canPrevious: Bool
    let updatedAt: String
}

struct BridgeSnapshot: Codable, Equatable {
    let status: ConnectionStatus
    let error: String?
    let proxyUrl: String?
    let amazonPage: String
    let wsConnected: Bool
    let selectedSerial: String
    let devices: [AlexaDevice]
    let nowPlaying: NowPlaying?
    let updatedAt: String
}

struct AuthStartResponse: Codable {
    let ok: Bool
    let proxyUrl: String?
    let connected: Bool?
    let error: String?
    let state: BridgeSnapshot?
}

enum AmazonRegion: String, CaseIterable, Identifiable {
    case us = "amazon.com"
    case uk = "amazon.co.uk"
    case de = "amazon.de"
    case ca = "amazon.ca"
    case au = "amazon.com.au"
    case jp = "amazon.co.jp"
    case fr = "amazon.fr"
    case it = "amazon.it"
    case es = "amazon.es"
    case india = "amazon.in"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .us: return "United States (amazon.com)"
        case .uk: return "United Kingdom (amazon.co.uk)"
        case .de: return "Germany (amazon.de)"
        case .ca: return "Canada (amazon.ca)"
        case .au: return "Australia (amazon.com.au)"
        case .jp: return "Japan (amazon.co.jp)"
        case .fr: return "France (amazon.fr)"
        case .it: return "Italy (amazon.it)"
        case .es: return "Spain (amazon.es)"
        case .india: return "India (amazon.in)"
        }
    }
}

enum MenuBarDisplayMode: String, CaseIterable, Identifiable {
    case artistAndTitle
    case titleOnly
    case iconOnly

    var id: String { rawValue }

    var label: String {
        switch self {
        case .artistAndTitle: return "Artist – Track"
        case .titleOnly: return "Track Only"
        case .iconOnly: return "Icon Only"
        }
    }
}
