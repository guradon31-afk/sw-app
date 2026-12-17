import SwiftUI

@main
struct SWAppWatchApp: App {
    @StateObject private var player = Player.shared
    @StateObject private var downloads = Downloads.shared

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environmentObject(player)
                .environmentObject(downloads)
        }
    }
}

struct HomeView: View {
    @EnvironmentObject private var player: Player

    var body: some View {
        NavigationStack {
            List {
                if let item = player.current {
                    NavigationLink { NowPlayingView() } label: {
                        ItemRow(title: item.title, subtitle: "再生中", icon: "waveform")
                    }
                }
                NavigationLink { SearchView() } label: { Label("検索", systemImage: "magnifyingglass") }
                NavigationLink { LibraryView() } label: { Label("ライブラリ", systemImage: "tray.full") }
                NavigationLink { PlaylistsView() } label: { Label("プレイリスト", systemImage: "music.note.list") }
                NavigationLink { DownloadsView() } label: { Label("Watch内", systemImage: "applewatch") }
            }
        }
    }
}
