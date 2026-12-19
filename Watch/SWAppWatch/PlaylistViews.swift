import SwiftUI

/// プレイリスト一覧(正本はサーバー)
struct PlaylistsView: View {
    @State private var playlists: [PlaylistSummary] = []
    @State private var loading = false
    @State private var error: String?
    @State private var newName = ""

    var body: some View {
        List {
            TextField("新しいプレイリスト", text: $newName)
                .onSubmit { Task { await create() } }
            if loading && playlists.isEmpty { ProgressView() }
            if let error { Text(error).font(.footnote).foregroundStyle(.red) }
            ForEach(playlists) { p in
                NavigationLink(value: Route.playlist(p.pid)) {
                    ItemRow(title: p.name, subtitle: "\(p.itemCount)件", icon: "music.note.list")
                }
                .swipeActions {
                    Button(role: .destructive) { Task { await delete(p) } } label: {
                        Label("削除", systemImage: "trash")
                    }
                }
            }
        }
        .navigationTitle("プレイリスト")
        .task { await load() }
        .onAppear { lastPlayed = LastPlayed.get("pl:\(pid)") }
        .refreshable { await load() }
    }

    private func load() async {
        loading = true
        error = nil
        do { playlists = try await APIClient.shared.playlists() } catch { self.error = error.localizedDescription }
        loading = false
    }

    private func create() async {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        newName = ""
        do {
            _ = try await APIClient.shared.createPlaylist(name)
            await load()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func delete(_ p: PlaylistSummary) async {
        do {
            try await APIClient.shared.deletePlaylist(p.pid)
            playlists.removeAll { $0.pid == p.pid }
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct PlaylistDetailView: View {
    let pid: String

    @EnvironmentObject private var player: Player
    @EnvironmentObject private var downloads: Downloads
    @EnvironmentObject private var router: Router
    @State private var playlist: Playlist?
    @State private var error: String?
    @State private var lastPlayed: LastPlayed.Entry?

    var body: some View {
        Group {
            if let playlist {
                List {
                    if let lastPlayed, let offset = playlist.items.firstIndex(where: { $0.id == lastPlayed.videoId }) {
                        Button { play(from: offset) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Label("前回の続き", systemImage: "play.circle.fill").font(.footnote)
                                Text(lastPlayed.title).font(.body).lineLimit(2)
                            }
                        }
                    }
                    if !playlist.items.isEmpty {
                        Button { play(from: 0) } label: { Label("全部再生", systemImage: "play.fill") }
                    }
                    ForEach(Array(playlist.items.enumerated()), id: \.element.itemId) { offset, entry in
                        Button { play(from: offset) } label: {
                            ItemRow(title: entry.title,
                                    subtitle: joined(lastPlayed?.videoId == entry.id ? "▶前回" : nil,
                                                     entry.mode.label, formatDuration(entry.durationSec),
                                                     entry.fileUrl != nil ? "保存済み" : nil),
                                    icon: entry.mode.icon)
                        }
                        .swipeActions {
                            Button(role: .destructive) { Task { await remove(entry) } } label: {
                                Label("外す", systemImage: "minus.circle")
                            }
                        }
                    }
                    if playlist.items.isEmpty {
                        Text("動画の画面から追加できます").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .navigationTitle(playlist.name)
            } else if let error {
                Text(error).font(.footnote)
            } else {
                ProgressView()
            }
        }
        .task { await load() }
    }

    /// Watch内 → サーバーのライブラリ → サーバー経由の再生、の順に使える取得元を選ぶ
    private func play(from offset: Int) {
        guard let playlist else { return }
        let items = playlist.items.map { entry -> PlayItem in
            let source: PlayItem.Source
            if let local = downloads.item(entry.id, entry.mode) {
                source = .local(downloads.fileURL(local))
            } else if let file = entry.fileUrl {
                source = .libraryFile(path: file)
            } else {
                source = .stream(id: entry.id)
            }
            return PlayItem(title: entry.title, mode: entry.mode, durationSec: entry.durationSec, source: source,
                            videoId: entry.id)
        }
        player.play(items, startAt: offset, context: "pl:\(pid)")
        router.go(.nowPlaying)
    }

    private func load() async {
        do { playlist = try await APIClient.shared.playlist(pid) } catch { self.error = error.localizedDescription }
        lastPlayed = LastPlayed.get("pl:\(pid)")
    }

    private func remove(_ entry: PlaylistEntry) async {
        do { playlist = try await APIClient.shared.removeFromPlaylist(pid, itemId: entry.itemId) } catch {
            self.error = error.localizedDescription
        }
    }
}

/// 動画の画面から開く、追加先のプレイリスト選択
struct PlaylistPicker: View {
    let videoId: String
    let modes: [Mode]

    @Environment(\.dismiss) private var dismiss
    @State private var playlists: [PlaylistSummary] = []
    @State private var mode: Mode = .audio
    @State private var message: String?
    @State private var newName = ""

    var body: some View {
        List {
            if modes.count > 1 {
                Picker("形式", selection: $mode) {
                    ForEach(modes) { Text($0.label).tag($0) }
                }
            }
            if let message { Text(message).font(.footnote) }
            ForEach(playlists) { p in
                Button(p.name) { Task { await add(to: p.pid) } }
            }
            TextField("新しいプレイリストに追加", text: $newName)
                .onSubmit { Task { await createAndAdd() } }
        }
        .task {
            mode = modes.first ?? .audio
            playlists = (try? await APIClient.shared.playlists()) ?? []
        }
    }

    private func add(to pid: String) async {
        do {
            _ = try await APIClient.shared.addToPlaylist(pid, id: videoId, mode: mode)
            dismiss()
        } catch {
            message = error.localizedDescription
        }
    }

    private func createAndAdd() async {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        do {
            let created = try await APIClient.shared.createPlaylist(name)
            await add(to: created.pid)
        } catch {
            message = error.localizedDescription
        }
    }
}

extension Mode: Identifiable {
    var id: String { rawValue }
}
