import SwiftUI

/// 検索。サイトの選択肢はサーバー(/v1/sites)から受け取る。
struct SearchView: View {
    @EnvironmentObject private var router: Router
    @State private var query = ""
    @State private var sites: [Site] = []
    @State private var site = "all"
    /// 検索する種類: video(動画) / playlist(再生リスト、YouTubeのみ)
    @State private var searchType = "video"
    @AppStorage("recentQueries") private var recentRaw = ""

    private var recent: [String] { recentRaw.split(separator: "\n").map(String.init) }

    var body: some View {
        List {
            TextField("検索", text: $query)
                .onSubmit(submit)
            Picker("種類", selection: $searchType) {
                Text("動画").tag("video")
                Text("再生リスト").tag("playlist")
            }
            if searchType == "video" {
                Picker("サイト", selection: $site) {
                    Text("すべて").tag("all")
                    ForEach(sites) { Text($0.name).tag($0.id) }
                }
            }
            if !recent.isEmpty {
                Section("最近の検索") {
                    ForEach(recent, id: \.self) { q in
                        Button(q) { query = q; submit() }
                    }
                }
            }
        }
        .navigationTitle("検索")
        .task {
            if sites.isEmpty, let loaded = try? await APIClient.shared.sites() {
                sites = loaded
                router.siteNames = Dictionary(uniqueKeysWithValues: loaded.map { ($0.id, $0.name) })
            }
        }
    }

    private func submit() {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        recentRaw = ([q] + recent.filter { $0 != q }).prefix(8).joined(separator: "\n")
        router.go(.results(query: q, site: searchType == "playlist" ? "youtube" : site, type: searchType))
    }
}

struct SearchResultsView: View {
    let query: String
    let site: String
    var type = "video"

    @EnvironmentObject private var router: Router

    @State private var items: [SearchItem] = []
    @State private var nextPage: Int? = 1
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        LoadState(loading: loading, error: error, isEmpty: items.isEmpty, emptyText: "見つかりませんでした",
                  retry: { Task { await loadMore() } }) {
            List {
                ForEach(items) { item in
                    if item.isPlaylist {
                        NavigationLink(value: Route.list(id: item.id, name: item.title)) {
                            ItemRow(title: item.title, subtitle: joined("再生リスト", item.channel),
                                    thumbnail: item.thumbnailUrl)
                        }
                    } else {
                    PlayVideoRow(item: item,
                                 subtitle: joined(item.isLive == true ? "🔴LIVE" : nil,
                                                  site == "all" ? router.siteNames[item.site] : nil,
                                                  formatDuration(item.durationSec), item.channel))
                    }
                }
                if nextPage != nil {
                    Button(loading ? "読み込み中…" : "もっと見る") { Task { await loadMore() } }
                        .disabled(loading)
                }
            }
        }
        .navigationTitle(query)
        .task { if items.isEmpty { await loadMore() } }
    }

    private func loadMore() async {
        guard let page = nextPage, !loading else { return }
        loading = true
        error = nil
        do {
            let result = try await APIClient.shared.search(query, site: site, page: page, type: type)
            let known = Set(items.map(\.id))
            items += result.items.filter { !known.contains($0.id) }
            nextPage = result.nextPage
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }
}


/// 投稿者(チャンネル)の動画一覧(新しい順)。アカウントの一覧(履歴など)もこの画面で出す。
struct ChannelView: View {
    let channelId: String
    let initialName: String?
    var isFeed = false
    /// 動画サイトの再生リストの中身を出す(「全部再生」付き)
    var isList = false

    @EnvironmentObject private var player: Player
    @EnvironmentObject private var downloads: Downloads
    @EnvironmentObject private var router: Router

    @State private var name: String?
    @State private var items: [SearchItem] = []
    @State private var nextPage: Int? = 1
    @State private var loading = false
    @State private var error: String?
    @State private var tab = "videos"
    /// 再生リストの並び順: playlist / oldest / newest
    @State private var order = "playlist"
    @State private var isFavorite: Bool?
    @State private var askSaveAll = false
    @State private var showBulkAdd = false
    @State private var lastPlayed: LastPlayed.Entry?
    @State private var saveAllMessage: String?
    @State private var tabs: [String] = []
    /// nil: 未確認 / "local": このアプリで登録済み / "account": アカウント側で登録済み / "": 未登録
    @State private var subscription: String?

    var body: some View {
        LoadState(loading: loading, error: error, isEmpty: items.isEmpty, emptyText: "動画がありません",
                  retry: { Task { await loadMore() } }) {
            List {
                if isList, let lastPlayed {
                    Button { Task { await resumeLast(lastPlayed) } } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Label("前回の続き", systemImage: "play.circle.fill").font(.footnote)
                            Text(lastPlayed.title).font(.body).lineLimit(2)
                        }
                    }
                }
                if isList {
                    Picker("並び", selection: $order) {
                        Text("再生リスト順").tag("playlist")
                        Text("古い順").tag("oldest")
                        Text("新しい順").tag("newest")
                    }
                    if !items.isEmpty {
                        Button { playAll(from: 0) } label: { Label("全部再生", systemImage: "play.fill") }
                    }
                    if let isFavorite {
                        Button { Task { await toggleFavorite(!isFavorite) } } label: {
                            Label(isFavorite ? "お気に入り" : "お気に入りに追加",
                                  systemImage: isFavorite ? "star.fill" : "star")
                        }
                    }
                    Button { askSaveAll = true } label: {
                        Label("全部\(deviceName)に保存", systemImage: "arrow.down.circle")
                    }
                    Button { showBulkAdd = true } label: {
                        Label("プレイリストに丸ごと追加", systemImage: "text.badge.plus")
                    }
                    if let saveAllMessage {
                        Text(saveAllMessage).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if !isFeed, !isList, let subscription {
                    subscribeButton(subscription)
                }
                if tabs.count > 1 {
                    Picker("表示", selection: $tab) {
                        Text("動画").tag("videos")
                        if tabs.contains("streams") { Text("ライブ").tag("streams") }
                        if tabs.contains("playlists") { Text("再生リスト").tag("playlists") }
                    }
                }
                ForEach(Array(items.enumerated()), id: \.element.id) { offset, item in
                    if item.isChannel {
                        NavigationLink(value: Route.channel(id: item.id, name: item.title)) {
                            ItemRow(title: item.title, icon: "person.crop.circle")
                        }
                    } else if item.isPlaylist {
                        NavigationLink(value: Route.list(id: item.id, name: item.title)) {
                            ItemRow(title: item.title, subtitle: joined("再生リスト", item.channel),
                                    thumbnail: item.thumbnailUrl)
                        }
                    } else if isList {
                        // 再生リストの中では、押した動画から最後まで続けて再生する
                        Button { playAll(from: offset) } label: {
                            ItemRow(title: item.title,
                                    subtitle: joined(lastPlayed?.videoId == item.id ? "▶前回" : nil,
                                                     formatDuration(item.durationSec), item.channel),
                                    thumbnail: item.thumbnailUrl)
                        }
                    } else {
                        PlayVideoRow(item: item,
                                     subtitle: joined(item.isLive == true ? "🔴LIVE" : nil,
                                                      formatDuration(item.durationSec),
                                                      isFeed ? item.channel : formatDate(item.publishedAt)))
                    }
                }
                if nextPage != nil {
                    Button(loading ? "読み込み中…" : "もっと見る") { Task { await loadMore() } }
                        .disabled(loading)
                }
            }
        }
        .navigationTitle(name ?? initialName ?? (isList ? "再生リスト" : "チャンネル"))
        .sheet(isPresented: $showBulkAdd) {
            BulkAddSheet(listName: name ?? initialName ?? "再生リスト", loadAll: { await allVideos() })
        }
        .confirmationDialog("この再生リストの動画を全部\(deviceName)に保存します", isPresented: $askSaveAll) {
            Button("動画で保存") { Task { await saveAll(.video) } }
            Button("音声で保存") { Task { await saveAll(.audio) } }
        } message: {
            Text("1本ずつ順番に保存します。本数が多いと時間と容量を使います。")
        }
        .onAppear { if isList { lastPlayed = LastPlayed.get("list:\(channelId)") } }
        .task {
            if isList, isFavorite == nil {
                isFavorite = (try? await APIClient.shared.favoriteListIds())?.contains(channelId) ?? false
            }
        }
        .task {
            if items.isEmpty { await loadMore() }
            if !isFeed, subscription == nil { await loadSubscription() }
        }
        .onChange(of: order) {
            items = []
            nextPage = 1
            Task { await loadMore() }
        }
        .onChange(of: tab) {
            // タブを切り替えたら最初から読み直す
            items = []
            nextPage = 1
            Task { await loadMore() }
        }
    }

    @ViewBuilder
    private func subscribeButton(_ state: String) -> some View {
        switch state {
        case "account":
            Label("登録済み(アカウント)", systemImage: "checkmark.circle").foregroundStyle(.secondary)
        case "local":
            Button { Task { await toggleSubscription(false) } } label: {
                Label("登録済み", systemImage: "checkmark.circle.fill")
            }
        default:
            Button { Task { await toggleSubscription(true) } } label: {
                Label("登録する", systemImage: "plus.circle")
            }
        }
    }

    private func toggleFavorite(_ on: Bool) async {
        do {
            if on {
                try await APIClient.shared.addFavoriteList(id: channelId, name: name ?? initialName ?? channelId)
            } else {
                try await APIClient.shared.removeFavoriteList(id: channelId)
            }
            isFavorite = on
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// 再生リストの動画を(今の並び順で)全部取ってくる
    private func allVideos() async -> [SearchItem] {
        var all: [SearchItem] = []
        var page: Int? = 1
        while let p = page, p <= 50 {
            guard let result = try? await APIClient.shared.list(channelId, page: p, order: order) else { break }
            all += result.items.filter { !$0.isChannel && !$0.isPlaylist && $0.isLive != true }
            page = result.nextPage
        }
        return all
    }

    /// 再生リストの動画を(今の並び順で)全部取ってきて、Watchへまとめて保存する
    private func saveAll(_ mode: Mode) async {
        saveAllMessage = "一覧を読み込んでいます…"
        let all = await allVideos()
        guard !all.isEmpty else {
            saveAllMessage = "保存できる動画がありませんでした"
            return
        }
        downloads.downloadAll(all.map { ($0.id, $0.title, $0.durationSec) }, mode: mode)
        saveAllMessage = "\(all.count)本を保存の順番待ちに入れました(進み具合は「\(deviceName)内」)"
    }

    /// 前回最後に再生した動画から続けて再生する(まだ読み込んでいない所にあれば全部読み込んで探す)
    private func resumeLast(_ entry: LastPlayed.Entry) async {
        if let offset = items.firstIndex(where: { $0.id == entry.videoId }) {
            playAll(from: offset)
            return
        }
        let all = await allVideos()
        guard let offset = all.firstIndex(where: { $0.id == entry.videoId }) else {
            saveAllMessage = "前回の動画が再生リストに見つかりませんでした"
            return
        }
        items = all
        nextPage = nil
        playAll(from: offset)
    }

    /// 再生リストを、指定の位置から最後まで動画で続けて再生する
    private func playAll(from offset: Int) {
        let videos = items.filter { !$0.isChannel && !$0.isPlaylist }
        guard !videos.isEmpty else { return }
        let start = items[offset...].firstIndex(where: { !$0.isChannel && !$0.isPlaylist })
            .flatMap { idx in videos.firstIndex(of: items[idx]) } ?? 0
        let queue = videos.map { v -> PlayItem in
            let source: PlayItem.Source = downloads.item(v.id, .video).map { .local(downloads.fileURL($0)) }
                ?? .stream(id: v.id)
            return PlayItem(title: v.title, mode: .video, durationSec: v.durationSec, source: source,
                            videoId: v.id, channel: v.channel, channelId: v.channelId)
        }
        player.play(queue, startAt: start, context: "list:\(channelId)")
        router.go(.nowPlaying)
    }

    private func loadSubscription() async {
        let subs = (try? await APIClient.shared.subscriptions()) ?? []
        subscription = subs.first { $0.id == channelId }?.source ?? ""
    }

    private func toggleSubscription(_ on: Bool) async {
        do {
            if on {
                try await APIClient.shared.subscribe(id: channelId, name: name ?? initialName ?? channelId)
                subscription = "local"
            } else {
                try await APIClient.shared.unsubscribe(id: channelId)
                subscription = ""
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func loadMore() async {
        guard let page = nextPage, !loading else { return }
        loading = true
        error = nil
        do {
            let requested = tab
            let requestedOrder = order
            let result = isFeed ? try await APIClient.shared.feed(channelId, page: page)
                : isList ? try await APIClient.shared.list(channelId, page: page, order: order)
                : try await APIClient.shared.channel(channelId, page: page, tab: tab)
            guard requested == tab, requestedOrder == order else { loading = false; return }  // 読み込み中に切り替えられた
            if let n = result.name { name = n }
            if let t = result.tabs { tabs = t }
            let known = Set(items.map(\.id))
            items += result.items.filter { !known.contains($0.id) }
            nextPage = result.nextPage
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }
}

/// "2026-01-02T00:00:00Z" → "2026/01/02"
func formatDate(_ iso: String?) -> String {
    guard let iso, iso.count >= 10 else { return "" }
    return iso.prefix(10).replacingOccurrences(of: "-", with: "/")
}


/// 動画サイトの再生リストを、アプリのプレイリストへ丸ごと入れる画面
struct BulkAddSheet: View {
    let listName: String
    let loadAll: () async -> [SearchItem]

    @EnvironmentObject private var downloads: Downloads
    @Environment(\.dismiss) private var dismiss
    @State private var playlists: [PlaylistSummary] = []
    @State private var mode: Mode = .video
    @State private var alsoDownload = true
    @State private var working = false
    @State private var message: String?

    var body: some View {
        List {
            Picker("形式", selection: $mode) {
                Text("動画").tag(Mode.video)
                Text("音声").tag(Mode.audio)
            }
            Toggle("\(deviceName)にも保存", isOn: $alsoDownload)
            if let message { Text(message).font(.footnote) }
            if working { ProgressView() }
            Button { Task { await add(to: nil) } } label: {
                Label("新しいプレイリスト「\(listName)」", systemImage: "plus")
            }
            .disabled(working)
            ForEach(playlists) { p in
                Button(p.name) { Task { await add(to: p.pid) } }.disabled(working)
            }
        }
        .task { playlists = (try? await APIClient.shared.playlists()) ?? [] }
    }

    private func add(to pid: String?) async {
        working = true
        message = "一覧を読み込んでいます…"
        defer { working = false }
        let videos = await loadAll()
        guard !videos.isEmpty else {
            message = "追加できる動画がありませんでした"
            return
        }
        do {
            let target: String
            if let pid {
                target = pid
            } else {
                target = try await APIClient.shared.createPlaylist(listName).pid
            }
            let added = try await APIClient.shared.addToPlaylistBulk(target, mode: mode, items: videos)
            if alsoDownload {
                downloads.downloadAll(videos.map { ($0.id, $0.title, $0.durationSec) }, mode: mode)
            }
            message = "\(added)本を追加しました" + (alsoDownload ? "(\(deviceName)への保存も開始)" : "")
            try? await Task.sleep(for: .seconds(1.5))
            dismiss()
        } catch {
            message = error.localizedDescription
        }
    }
}
