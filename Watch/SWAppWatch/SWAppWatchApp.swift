import SwiftUI

#if os(watchOS)
@main
struct SWAppWatchApp: App {
    @StateObject private var player = Player.shared
    @StateObject private var downloads = Downloads.shared
    @StateObject private var router = Router()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environmentObject(player)
                .environmentObject(downloads)
                .environmentObject(router)
        }
        .onChange(of: scenePhase) { _, phase in
            // DTVViewerと同じく、閉じた時に特別なことはしない(切り替えるとかえって止められた)。
            // 状態の変化は診断ログに残すだけ。
            player.sceneActive = phase == .active
            DebugLog.shared.add("scenePhase=\(phase)")
            if phase == .active { DebugLog.shared.flush() }
        }
    }
}
#endif

/// 画面の行き先。画面遷移はすべてここに集め、ホームのNavigationStackで一括して扱う
/// (画面ごとに遷移の仕組みを混ぜると、watchOSで戻されてしまう不具合が出たため)。
enum Route: Hashable {
    case search
    case results(query: String, site: String, type: String)
    case video(String)
    case channel(id: String, name: String?)
    case feed(id: String, name: String)
    case list(id: String, name: String)
    case nowPlaying
    case library
    case playlists
    case playlist(String)
    case downloads
    case settings
}

@MainActor
final class Router: ObservableObject {
    @Published var path: [Route] = []
    /// サイトID → 表示名(サーバーの /v1/sites から)
    @Published var siteNames: [String: String] = [:]

    func go(_ route: Route) {
        // 再生画面が既に積まれていれば、重ねずにそこまで戻る
        if route == .nowPlaying, let index = path.lastIndex(of: .nowPlaying) {
            path.removeSubrange((index + 1)...)
            return
        }
        path.append(route)
    }
}

struct HomeView: View {
    @EnvironmentObject private var player: Player
    @EnvironmentObject private var router: Router
    @State private var feeds: [FeedInfo] = []
    @State private var recommended: [SearchItem] = []

    #if os(watchOS)
    private static let recommendedCount = 8
    #else
    private static let recommendedCount = 20
    #endif

    /// 一覧とおすすめを読み込む。失敗したら少し待って数回やり直す(起動直後は接続先の確認中のことがある)。
    private func loadHome() async {
        for attempt in 0..<3 {
            if attempt > 0 { try? await Task.sleep(for: .seconds(2)) }
            if feeds.isEmpty, let loaded = try? await APIClient.shared.feeds() { feeds = loaded }
            if let reco = try? await APIClient.shared.feed("local:recommended", page: 1) {
                recommended = reco.items
            }
            if !recommended.isEmpty { return }
        }
    }

    var body: some View {
        NavigationStack(path: $router.path) {
            List {
                if let item = player.current {
                    NavigationLink(value: Route.nowPlaying) {
                        ItemRow(title: item.title, subtitle: "再生中", icon: "waveform")
                    }
                }
                if !recommended.isEmpty {
                    Section("おすすめ") {
                        ForEach(recommended.prefix(Self.recommendedCount)) { item in
                            PlayVideoRow(item: item,
                                         subtitle: joined(item.isLive == true ? "🔴LIVE" : nil,
                                                          formatDuration(item.durationSec), item.channel))
                        }
                        NavigationLink(value: Route.feed(id: "local:recommended", name: "おすすめ")) {
                            Text("もっと見る").font(.footnote)
                        }
                    }
                }
                NavigationLink(value: Route.search) { Label("検索", systemImage: "magnifyingglass") }
                NavigationLink(value: Route.library) { Label("ライブラリ", systemImage: "tray.full") }
                NavigationLink(value: Route.playlists) { Label("プレイリスト", systemImage: "music.note.list") }
                NavigationLink(value: Route.downloads) { Label("\(deviceName)内", systemImage: deviceIcon) }
                NavigationLink(value: Route.settings) { Label("設定", systemImage: "gearshape") }
                if !feeds.isEmpty {
                    Section("アカウント") {
                        ForEach(feeds.filter { $0.id != "local:recommended" }) { feed in
                            NavigationLink(value: Route.feed(id: feed.id, name: feed.name)) {
                                ItemRow(title: feed.name, subtitle: feed.siteName, icon: "person.crop.circle")
                            }
                        }
                    }
                }
            }
            .task(id: router.path.isEmpty) {
                guard router.path.isEmpty else { return }
                await loadHome()
            }
            .refreshable { await loadHome() }
            #if os(iOS)
            .safeAreaInset(edge: .bottom) {
                if router.path.last != .nowPlaying { MiniPlayerBar() }
            }
            .onAppear { PiPHost.shared.onRestore = { [weak router] in router?.go(.nowPlaying) } }
            #endif
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .search: SearchView()
                case .results(let query, let site, let type): SearchResultsView(query: query, site: site, type: type)
                case .video(let id): VideoDetailView(videoId: id)
                case .channel(let id, let name): ChannelView(channelId: id, initialName: name)
                case .feed(let id, let name): ChannelView(channelId: id, initialName: name, isFeed: true)
                case .list(let id, let name): ChannelView(channelId: id, initialName: name, isList: true)
                case .nowPlaying: NowPlayingView()
                case .library: LibraryView()
                case .playlists: PlaylistsView()
                case .playlist(let pid): PlaylistDetailView(pid: pid)
                case .downloads: DownloadsView()
                case .settings: SettingsView()
                }
            }
        }
    }
}


struct SettingsView: View {
    @AppStorage("autoplayMode") private var autoplay = AutoplayMode.related.rawValue
    @AppStorage("backgroundPlayback") private var backgroundPlayback = true

    var body: some View {
        List {
            Picker("自動再生", selection: $autoplay) {
                ForEach(AutoplayMode.allCases, id: \.rawValue) { Text($0.label).tag($0.rawValue) }
            }
            Text("最後まで再生したら、選んだものから次の動画を自動で再生します。")
                .font(.footnote).foregroundStyle(.secondary)
            #if os(watchOS)
            Toggle("閉じても再生(イヤホン)", isOn: $backgroundPlayback)
            Text("動画もイヤホンで再生し、アプリを閉じたら音声だけで続けます。イヤホンが無い時は出力先を選ぶ画面が出ます。")
                .font(.footnote).foregroundStyle(.secondary)
            #endif
        }
        .navigationTitle("設定")
    }
}
