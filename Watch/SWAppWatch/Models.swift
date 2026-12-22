import Foundation

// サーバーの /v1 API の応答。キーは snake_case → camelCase に変換して読む。

struct Site: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let name: String
}

struct SitesResponse: Codable, Sendable {
    let sites: [Site]
}

struct SearchItem: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let site: String
    let title: String
    let channel: String?
    let durationSec: Int?
    let thumbnailUrl: String?
    let publishedAt: String?
    let channelId: String?
    /// アカウントの一覧でだけ付く: "video" か "channel"
    let kind: String?
    let isLive: Bool?

    var isChannel: Bool { kind == "channel" }
    var isPlaylist: Bool { kind == "playlist" }
}

struct SearchResponse: Codable, Sendable {
    let items: [SearchItem]
    let nextPage: Int?
}

struct VideoDetail: Codable, Hashable, Sendable {
    let id: String
    let site: String
    let title: String
    let channel: String?
    let channelId: String?
    let isLive: Bool?
    let durationSec: Int?
    let description: String
    let thumbnailUrl: String
    let modes: [String]
}

struct SubscriptionInfo: Codable, Hashable, Sendable {
    let id: String
    let name: String
    let source: String   // "local"(このアプリで登録) / "account"(アカウント側の登録)
}

struct SubscriptionsResponse: Codable, Sendable {
    let subscriptions: [SubscriptionInfo]
}

struct FeedInfo: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let site: String
    let name: String
    let siteName: String
}

struct FeedsResponse: Codable, Sendable {
    let feeds: [FeedInfo]
}

struct RelatedResponse: Codable, Sendable {
    let items: [SearchItem]
}

/// ループ再生
enum RepeatMode: String, CaseIterable, Sendable {
    case off, one, all

    var icon: String {
        switch self {
        case .off: return "repeat"
        case .one: return "repeat.1"
        case .all: return "repeat"
        }
    }

    var next: RepeatMode {
        switch self {
        case .off: return .one
        case .one: return .all
        case .all: return .off
        }
    }
}

/// 自動再生(キューの最後まで再生した後に続けるもの)
enum AutoplayMode: String, CaseIterable, Sendable {
    case off, channel, related

    var label: String {
        switch self {
        case .off: return "オフ"
        case .channel: return "投稿者の他の動画"
        case .related: return "おすすめ"
        }
    }
}

struct ChannelResponse: Codable, Sendable {
    let id: String
    let site: String?
    let name: String?
    let tabs: [String]?
    let items: [SearchItem]
    let nextPage: Int?
}

enum Mode: String, Codable, CaseIterable, Sendable {
    case audio
    case video

    var label: String { self == .audio ? "音声" : "動画" }
    var icon: String { self == .audio ? "headphones" : "play.rectangle" }
}

struct PreparingResponse: Codable, Sendable {
    let status: String
    let progress: Double
    let retryAfterSec: Double
}

struct JobResponse: Codable, Sendable {
    let jobId: String
    let status: String
    let progress: Double
    let error: String?
    let libraryItemId: String?
}

struct JobAccepted: Codable, Sendable {
    let jobId: String
}

struct LibraryItem: Codable, Hashable, Identifiable, Sendable {
    let itemId: String
    let id: String
    let mode: Mode
    let title: String
    let durationSec: Int?
    let sizeBytes: Int
    let fileUrl: String
    let createdAt: String

    var identity: String { itemId }
}

struct LibraryResponse: Codable, Sendable {
    let items: [LibraryItem]
}

struct PlaylistSummary: Codable, Hashable, Identifiable, Sendable {
    let pid: String
    let name: String
    let itemCount: Int
    let updatedAt: String

    var id: String { pid }
}

struct PlaylistsResponse: Codable, Sendable {
    let playlists: [PlaylistSummary]
}

struct PlaylistEntry: Codable, Hashable, Identifiable, Sendable {
    let itemId: String
    let id: String
    let mode: Mode
    let title: String
    let durationSec: Int?
    let libraryItemId: String?
    let fileUrl: String?
}

struct Playlist: Codable, Hashable, Sendable {
    let pid: String
    let name: String
    let updatedAt: String
    let items: [PlaylistEntry]
}

struct WaveformResponse: Codable, Sendable {
    let peaks: [Double]
}

struct APIErrorBody: Codable, Sendable {
    struct Inner: Codable, Sendable {
        let code: String
        let message: String
        let retryable: Bool
    }
    let error: Inner
}

func formatDuration(_ seconds: Int?) -> String {
    guard let seconds, seconds > 0 else { return "" }
    let h = seconds / 3600, m = seconds % 3600 / 60, s = seconds % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
}

func formatSize(_ bytes: Int) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
}


/// 画面に出す端末名(このアプリはWatchとiPhoneで同じコードを使う)
#if os(watchOS)
let deviceName = "Watch"
let deviceIcon = "applewatch"
#else
let deviceName = "iPhone"
let deviceIcon = "iphone"
#endif
