import SwiftUI

/// サーバーに保存済みの一覧(ライブラリ)
struct LibraryView: View {
    @EnvironmentObject private var player: Player
    @EnvironmentObject private var downloads: Downloads
    @EnvironmentObject private var router: Router
    @State private var items: [LibraryItem] = []
    @State private var loading = false
    @State private var error: String?
    @State private var selected: LibraryItem?
    @State private var confirmDelete: LibraryItem?
    @State private var playlistTarget: LibraryItem?

    var body: some View {
        LoadState(loading: loading, error: error, isEmpty: items.isEmpty, emptyText: "保存した動画はありません",
                  retry: { Task { await load() } }) {
            List {
                ForEach(items, id: \.itemId) { item in
                    Button { selected = item } label: {
                        ItemRow(title: item.title,
                                subtitle: joined(item.mode.label, formatDuration(item.durationSec),
                                                 formatSize(item.sizeBytes)),
                                icon: item.mode.icon)
                    }
                    .swipeActions {
                        Button(role: .destructive) { Task { await delete(item) } } label: {
                            Label("削除", systemImage: "trash")
                        }
                        if downloads.item(item.id, item.mode) == nil {
                            Button {
                                downloads.download(videoId: item.id, mode: item.mode, title: item.title,
                                                   durationSec: item.durationSec)
                            } label: {
                                Label("\(deviceName)に保存", systemImage: "arrow.down.circle")
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("ライブラリ")
        .confirmationDialog(selected?.title ?? "", isPresented: Binding(
            get: { selected != nil }, set: { if !$0 { selected = nil } }), presenting: selected) { item in
            Button("再生") { play(item) }
            if downloads.item(item.id, item.mode) == nil {
                Button("\(deviceName)に保存") {
                    downloads.download(videoId: item.id, mode: item.mode, title: item.title,
                                       durationSec: item.durationSec)
                }
            }
            Button("プレイリストに追加") { playlistTarget = item }
            Button("削除", role: .destructive) { confirmDelete = item }
        }
        .confirmationDialog("サーバーから削除しますか?", isPresented: Binding(
            get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }), presenting: confirmDelete) { item in
            Button("削除する", role: .destructive) { Task { await delete(item) } }
        } message: { item in
            Text("「\(item.title)」を削除します。\(deviceName)内に保存した分は残ります。")
        }
        .sheet(item: $playlistTarget) { item in
            PlaylistPicker(videoId: item.id, modes: [item.mode])
        }
        .task { await load() }
        .refreshable { await load() }
    }

    private func play(_ item: LibraryItem) {
        let source: PlayItem.Source = downloads.item(item.id, item.mode).map { .local(downloads.fileURL($0)) }
            ?? .libraryFile(path: item.fileUrl)
        player.play([PlayItem(title: item.title, mode: item.mode, durationSec: item.durationSec, source: source,
                              videoId: item.id)])
        router.go(.nowPlaying)
    }

    private func load() async {
        loading = true
        error = nil
        do { items = try await APIClient.shared.library() } catch { self.error = error.localizedDescription }
        loading = false
    }

    private func delete(_ item: LibraryItem) async {
        do {
            try await APIClient.shared.deleteLibraryItem(item.itemId)
            items.removeAll { $0.itemId == item.itemId }
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Watch本体に保存したもの(圏外でも再生できる)
struct DownloadsView: View {
    @EnvironmentObject private var player: Player
    @EnvironmentObject private var downloads: Downloads
    @EnvironmentObject private var router: Router
    @State private var selected: DownloadedItem?
    @State private var playlistTarget: DownloadedItem?

    var body: some View {
        List {
            if downloads.queuedCount > 0 {
                HStack {
                    Text("保存の順番待ち: \(downloads.queuedCount)本").font(.footnote)
                    Spacer()
                    Button("取り消す") { downloads.cancelQueue() }.font(.footnote)
                }
            }
            if let error = downloads.lastError {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
            ForEach(Array(downloads.active.keys).sorted(), id: \.self) { key in
                VStack(alignment: .leading) {
                    Text("保存中").font(.footnote).foregroundStyle(.secondary)
                    ProgressView(value: downloads.active[key] ?? 0)
                }
            }
            if downloads.items.isEmpty && downloads.active.isEmpty {
                Text("\(deviceName)に保存したものはありません").font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(Array(downloads.items.enumerated()), id: \.element.id) { offset, item in
                Button { selected = item } label: {
                    ItemRow(title: item.title,
                            subtitle: joined(item.mode.label, formatDuration(item.durationSec),
                                             formatSize(item.sizeBytes)),
                            icon: item.mode.icon)
                }
            }
            .onDelete { offsets in
                offsets.map { downloads.items[$0] }.forEach(downloads.delete)
            }
            if !downloads.items.isEmpty {
                Text("合計 \(formatSize(downloads.totalBytes))").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("\(deviceName)内")
        .confirmationDialog(selected?.title ?? "", isPresented: Binding(
            get: { selected != nil }, set: { if !$0 { selected = nil } }), presenting: selected) { item in
            Button("ここから続けて再生") {
                if let offset = downloads.items.firstIndex(of: item) { playAll(from: offset) }
            }
            Button("プレイリストに追加") { playlistTarget = item }
            Button("\(deviceName)から削除", role: .destructive) { downloads.delete(item) }
        }
        .sheet(item: $playlistTarget) { item in
            PlaylistPicker(videoId: item.videoId, modes: [item.mode])
        }
    }

    /// 選んだものから順に、Watch内の全部を続けて再生する
    private func playAll(from offset: Int) {
        let items = downloads.items.map {
            PlayItem(title: $0.title, mode: $0.mode, durationSec: $0.durationSec, source: .local(downloads.fileURL($0)),
                     videoId: $0.videoId)
        }
        player.play(items, startAt: offset)
        router.go(.nowPlaying)
    }
}
