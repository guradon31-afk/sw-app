import SwiftUI

/// サーバーに保存済みの一覧(ライブラリ)
struct LibraryView: View {
    @EnvironmentObject private var player: Player
    @EnvironmentObject private var downloads: Downloads
    @State private var items: [LibraryItem] = []
    @State private var loading = false
    @State private var error: String?
    @State private var showPlayer = false

    var body: some View {
        LoadState(loading: loading, error: error, isEmpty: items.isEmpty, emptyText: "保存した動画はありません",
                  retry: { Task { await load() } }) {
            List {
                ForEach(items, id: \.itemId) { item in
                    Button { play(item) } label: {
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
                                Label("Watchに保存", systemImage: "arrow.down.circle")
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("ライブラリ")
        .navigationDestination(isPresented: $showPlayer) { NowPlayingView() }
        .task { await load() }
        .refreshable { await load() }
    }

    private func play(_ item: LibraryItem) {
        let source: PlayItem.Source = downloads.item(item.id, item.mode).map { .local(downloads.fileURL($0)) }
            ?? .libraryFile(path: item.fileUrl)
        player.play([PlayItem(title: item.title, mode: item.mode, durationSec: item.durationSec, source: source)])
        showPlayer = true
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
    @State private var showPlayer = false

    var body: some View {
        List {
            if let error = downloads.lastError {
                Text(error).font(.caption2).foregroundStyle(.red)
            }
            ForEach(Array(downloads.active.keys).sorted(), id: \.self) { key in
                VStack(alignment: .leading) {
                    Text("保存中").font(.caption2).foregroundStyle(.secondary)
                    ProgressView(value: downloads.active[key] ?? 0)
                }
            }
            if downloads.items.isEmpty && downloads.active.isEmpty {
                Text("Watchに保存したものはありません").font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(Array(downloads.items.enumerated()), id: \.element.id) { offset, item in
                Button { playAll(from: offset) } label: {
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
                Text("合計 \(formatSize(downloads.totalBytes))").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Watch内")
        .navigationDestination(isPresented: $showPlayer) { NowPlayingView() }
    }

    /// 選んだものから順に、Watch内の全部を続けて再生する
    private func playAll(from offset: Int) {
        let items = downloads.items.map {
            PlayItem(title: $0.title, mode: $0.mode, durationSec: $0.durationSec, source: .local(downloads.fileURL($0)))
        }
        player.play(items, startAt: offset)
        showPlayer = true
    }
}
