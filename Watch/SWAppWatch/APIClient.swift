import Foundation

/// サーバー(/v1)のクライアント。接続先とトークンはビルド時にSecretsから
/// Info.plistへ埋め込まれる(ソースには書かない)。
final class APIClient: Sendable {
    static let shared = APIClient()

    enum APIError: LocalizedError {
        case notConfigured
        case server(String)
        case badStatus(Int)

        var errorDescription: String? {
            switch self {
            case .notConfigured: return "接続先が設定されていません"
            case .server(let message): return message
            case .badStatus(let code): return "サーバーエラー(\(code))"
            }
        }
    }

    /// 再生の可否。準備中(サーバーでダウンロード・変換中)なら進捗を返す。
    enum StreamState: Sendable {
        case ready(URL)
        case preparing(progress: Double, retryAfter: Double)
    }

    private static func info(_ key: String) -> String {
        let value = (Bundle.main.object(forInfoDictionaryKey: key) as? String ?? "")
            .trimmingCharacters(in: .whitespaces)
        return value.hasPrefix("$(") ? "" : value
    }

    private let primaryBase = APIClient.info("ServerBaseURL")
    /// Watch側でTailscaleが有効だと、公開URLのホスト名が tailnet 内の経路に解決されて
    /// つながらないことがある(別アプリで確認済み)。その時に使う tailnet 内の直通URL。
    private let fallbackBase = APIClient.info("ServerFallbackURL")
    private let token = APIClient.info("ServerToken")

    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()

    private let lock = NSLock()
    private nonisolated(unsafe) var _resolved: String?
    private var resolved: String? {
        get { lock.withLock { _resolved } }
        set { lock.withLock { _resolved = newValue } }
    }

    // MARK: - 接続先

    private nonisolated(unsafe) var _resolving: Task<String, Never>?

    private func base() async throws -> String {
        if let resolved { return resolved }
        guard !primaryBase.isEmpty else { throw APIError.notConfigured }
        guard !fallbackBase.isEmpty else {
            resolved = primaryBase
            return primaryBase
        }
        // サムネイルなどが同時に来ても、接続先の確認は1回だけにする
        let task: Task<String, Never> = lock.withLock {
            if let running = _resolving { return running }
            let primary = primaryBase, fallback = fallbackBase
            let created = Task<String, Never> {
                // 公開URLと tailnet URL を同時に試し、つながった方(公開URL優先)を使う
                async let primaryOk = self.reachable(primary)
                async let fallbackOk = self.reachable(fallback)
                let (p, f) = await (primaryOk, fallbackOk)
                return p || !f ? primary : fallback
            }
            _resolving = created
            return created
        }
        let chosen = await task.value
        lock.withLock { _resolving = nil }
        resolved = chosen
        return chosen
    }

    private func reachable(_ base: String) async -> Bool {
        guard let url = URL(string: base + "/v1/sites") else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (_, resp) = try? await session.data(for: req) else { return false }
        return (resp as? HTTPURLResponse)?.statusCode == 200
    }

    /// 通信に失敗したら、次回は接続先を選び直す
    func resetRoute() { resolved = nil }

    // MARK: - 共通

    private func request(_ path: String, method: String = "GET", query: [URLQueryItem] = [],
                         body: [String: Any]? = nil, extraHeaders: [String: String] = [:])
        async throws -> (Data, HTTPURLResponse) {
        let base = try await base()
        guard var comps = URLComponents(string: base + path) else { throw APIError.notConfigured }
        if !query.isEmpty { comps.queryItems = query }
        guard let url = comps.url else { throw APIError.notConfigured }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        for (k, v) in extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else { throw APIError.badStatus(0) }
            return (data, http)
        } catch let error as URLError {
            if error.code != .cancelled { resetRoute() }  // 取り消しは通信の不調ではない
            throw error
        }
    }

    private func get<T: Decodable>(_ type: T.Type, _ path: String, method: String = "GET",
                                   query: [URLQueryItem] = [], body: [String: Any]? = nil) async throws -> T {
        let (data, http) = try await request(path, method: method, query: query, body: body)
        try check(data, http)
        return try decoder.decode(T.self, from: data)
    }

    private func check(_ data: Data, _ http: HTTPURLResponse) throws {
        guard (200..<300).contains(http.statusCode) else {
            if let body = try? decoder.decode(APIErrorBody.self, from: data) {
                throw APIError.server(body.error.message)
            }
            throw APIError.badStatus(http.statusCode)
        }
    }

    private func encoded(_ id: String) -> String {
        id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
    }

    /// AVPlayer・ダウンロード用のURL。ヘッダを付けられないので ?token= で認証する。
    func mediaURL(_ path: String, query: [URLQueryItem] = []) async throws -> URL {
        let base = try await base()
        guard var comps = URLComponents(string: base + path) else { throw APIError.notConfigured }
        comps.queryItems = (comps.queryItems ?? []) + query + [URLQueryItem(name: "token", value: token)]
        guard let url = comps.url else { throw APIError.notConfigured }
        return url
    }

    // MARK: - API

    func sites() async throws -> [Site] {
        try await get(SitesResponse.self, "/v1/sites").sites
    }

    /// type: "video"(動画) / "playlist"(再生リスト)
    func search(_ q: String, site: String, page: Int, type: String = "video") async throws -> SearchResponse {
        try await get(SearchResponse.self, "/v1/search", query: [
            URLQueryItem(name: "q", value: q), URLQueryItem(name: "site", value: site),
            URLQueryItem(name: "page", value: String(page)), URLQueryItem(name: "type", value: type),
        ])
    }

    /// プレイリストにまとめて追加する(追加できた件数を返す)
    func addToPlaylistBulk(_ pid: String, mode: Mode, items: [SearchItem]) async throws -> Int {
        struct R: Decodable { let added: Int }
        let body: [String: Any] = ["mode": mode.rawValue, "items": items.map { item -> [String: Any] in
            var d: [String: Any] = ["id": item.id, "title": item.title]
            if let duration = item.durationSec { d["duration_sec"] = duration }
            return d
        }]
        return try await get(R.self, "/v1/playlists/\(pid)/items/bulk", method: "POST", body: body).added
    }

    /// 投稿者の動画一覧。id は "<サイト>:<チャンネルID>"
    /// tab: "videos"(動画) / "streams"(ライブ配信)
    func channel(_ id: String, page: Int, tab: String = "videos") async throws -> ChannelResponse {
        try await get(ChannelResponse.self, "/v1/channel/\(encoded(id))",
                      query: [URLQueryItem(name: "page", value: String(page)),
                              URLQueryItem(name: "tab", value: tab)])
    }

    /// アカウントの一覧(サーバーにCookieが置かれている時だけ返る)
    func feeds() async throws -> [FeedInfo] {
        try await get(FeedsResponse.self, "/v1/feeds").feeds
    }

    func feed(_ id: String, page: Int) async throws -> ChannelResponse {
        try await get(ChannelResponse.self, "/v1/feed/\(encoded(id))",
                      query: [URLQueryItem(name: "page", value: String(page))])
    }

    /// 視聴履歴に記録する(失敗しても再生には影響させない)
    func addHistory(id: String, mode: Mode, title: String, channel: String?, channelId: String?,
                    durationSec: Int?) async {
        var body: [String: Any] = ["id": id, "mode": mode.rawValue, "title": title]
        if let channel { body["channel"] = channel }
        if let channelId { body["channel_id"] = channelId }
        if let durationSec { body["duration_sec"] = durationSec }
        _ = try? await request("/v1/history", method: "POST", body: body)
    }

    /// 診断ログを送る(送れたら true)
    func sendLog(_ lines: [String]) async -> Bool {
        guard let (_, http) = try? await request("/v1/client-log", method: "POST", body: ["lines": lines])
        else { return false }
        return http.statusCode == 204
    }

    func subscriptions() async throws -> [SubscriptionInfo] {
        try await get(SubscriptionsResponse.self, "/v1/subscriptions").subscriptions
    }

    func subscribe(id: String, name: String) async throws {
        let (data, http) = try await request("/v1/subscriptions", method: "POST", body: ["id": id, "name": name])
        try check(data, http)
    }

    func unsubscribe(id: String) async throws {
        let (data, http) = try await request("/v1/subscriptions/\(encoded(id))", method: "DELETE")
        try check(data, http)
    }

    func related(_ id: String) async throws -> [SearchItem] {
        try await get(RelatedResponse.self, "/v1/related/\(encoded(id))",
                      query: [URLQueryItem(name: "limit", value: "20")]).items
    }

    /// 動画サイトの再生リストの中身。id は "<サイト>:<再生リストID>"
    /// order: "playlist"(再生リストの並び) / "oldest"(古い順) / "newest"(新しい順)
    func list(_ id: String, page: Int, order: String = "playlist") async throws -> ChannelResponse {
        try await get(ChannelResponse.self, "/v1/list/\(encoded(id))",
                      query: [URLQueryItem(name: "page", value: String(page)),
                              URLQueryItem(name: "order", value: order)])
    }

    // お気に入りの再生リスト
    func favoriteListIds() async throws -> Set<String> {
        struct R: Decodable { struct L: Decodable { let id: String }; let lists: [L] }
        return Set(try await get(R.self, "/v1/favorite-lists").lists.map(\.id))
    }

    func addFavoriteList(id: String, name: String) async throws {
        let (data, http) = try await request("/v1/favorite-lists", method: "POST", body: ["id": id, "name": name])
        try check(data, http)
    }

    func removeFavoriteList(id: String) async throws {
        let (data, http) = try await request("/v1/favorite-lists/\(encoded(id))", method: "DELETE")
        try check(data, http)
    }

    func video(_ id: String) async throws -> VideoDetail {
        try await get(VideoDetail.self, "/v1/video/\(encoded(id))")
    }

    /// 再生できるか確かめる。先頭1バイトだけ取り、202(準備中)ならその進捗を返す。
    func streamState(_ id: String, mode: Mode) async throws -> StreamState {
        let path = "/v1/stream/\(encoded(id))"
        var query = [URLQueryItem(name: "mode", value: mode.rawValue)]
        #if !os(watchOS)
        if mode == .video { query.append(URLQueryItem(name: "max_height", value: "720")) }  // iPhoneは画面が大きい
        #endif
        let (data, http) = try await request(path, query: query, extraHeaders: ["Range": "bytes=0-0"])
        if http.statusCode == 202 {
            let p = try decoder.decode(PreparingResponse.self, from: data)
            return .preparing(progress: p.progress, retryAfter: max(1, p.retryAfterSec))
        }
        try check(data, http)
        return .ready(try await mediaURL(path, query: query))
    }

    /// 音声の波形(0〜1の山)。初回はサーバーで音声を全部読むので時間がかかる。
    func waveform(_ id: String, bins: Int) async throws -> [Double] {
        try await get(WaveformResponse.self, "/v1/waveform/\(encoded(id))",
                      query: [URLQueryItem(name: "bins", value: String(bins))]).peaks
    }

    func thumbnail(_ path: String) async throws -> Data {
        let (data, http) = try await request(path)
        try check(data, http)
        return data
    }

    func save(_ id: String, mode: Mode) async throws -> String {
        try await get(JobAccepted.self, "/v1/library", method: "POST",
                      body: ["id": id, "mode": mode.rawValue]).jobId
    }

    func job(_ jobId: String) async throws -> JobResponse {
        try await get(JobResponse.self, "/v1/jobs/\(jobId)")
    }

    func library() async throws -> [LibraryItem] {
        try await get(LibraryResponse.self, "/v1/library").items
    }

    func deleteLibraryItem(_ itemId: String) async throws {
        let (data, http) = try await request("/v1/library/\(itemId)", method: "DELETE")
        try check(data, http)
    }

    func playlists() async throws -> [PlaylistSummary] {
        try await get(PlaylistsResponse.self, "/v1/playlists").playlists
    }

    func playlist(_ pid: String) async throws -> Playlist {
        try await get(Playlist.self, "/v1/playlists/\(pid)")
    }

    func createPlaylist(_ name: String) async throws -> Playlist {
        try await get(Playlist.self, "/v1/playlists", method: "POST", body: ["name": name])
    }

    func deletePlaylist(_ pid: String) async throws {
        let (data, http) = try await request("/v1/playlists/\(pid)", method: "DELETE")
        try check(data, http)
    }

    func addToPlaylist(_ pid: String, id: String, mode: Mode) async throws -> Playlist {
        try await get(Playlist.self, "/v1/playlists/\(pid)/items", method: "POST",
                      body: ["id": id, "mode": mode.rawValue])
    }

    func removeFromPlaylist(_ pid: String, itemId: String) async throws -> Playlist {
        try await get(Playlist.self, "/v1/playlists/\(pid)/items/\(itemId)", method: "DELETE")
    }
}
