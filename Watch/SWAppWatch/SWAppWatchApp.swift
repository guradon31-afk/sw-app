import SwiftUI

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
            player.sceneInactive = phase == .inactive
            player.sceneActive = phase == .active
            DebugLog.shared.add("scenePhase=\(phase)")
            switch phase {
            case .background:
                player.enterBackground()
            case .active:
                player.enterForeground()
            case .inactive:
                // ホームに戻る・画面が消える時は、まず inactive になり、すぐ background になる。
                // 止められる前に音声だけに切り替えておく(戻ってきたら動画に戻す)。
                player.enterBackground()
            @unknown default:
                break
            }
        }
    }
}

/// 画面の行き先。画面遷移はすべてここに集め、ホームのNavigationStackで一括して扱う
/// (画面ごとに遷移の仕組みを混ぜると、watchOSで戻されてしまう不具合が出たため)。
enum Route: Hashable {
    case search
    case results(query: String, site: String)
    case video(String)
    case channel(id: String, name: String?)
    case feed(id: String, name: String)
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
                        ForEach(recommended.prefix(8)) { item in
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
                NavigationLink(value: Route.downloads) { Label("Watch内", systemImage: "applewatch") }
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
                if let loaded = try? await APIClient.shared.feeds() { feeds = loaded }
                if let reco = try? await APIClient.shared.feed("local:recommended", page: 1) {
                    recommended = reco.items
                }
            }
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .search: SearchView()
                case .results(let query, let site): SearchResultsView(query: query, site: site)
                case .video(let id): VideoDetailView(videoId: id)
                case .channel(let id, let name): ChannelView(channelId: id, initialName: name)
                case .feed(let id, let name): ChannelView(channelId: id, initialName: name, isFeed: true)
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
                .font(.caption2).foregroundStyle(.secondary)
            Toggle("閉じても再生(イヤホン)", isOn: $backgroundPlayback)
            Text("動画もイヤホンで再生し、アプリを閉じたら音声だけで続けます。イヤホンが無い時は出力先を選ぶ画面が出ます。")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .navigationTitle("設定")
    }
}
