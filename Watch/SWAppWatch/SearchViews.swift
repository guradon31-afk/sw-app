import SwiftUI

/// 検索。サイトの選択肢はサーバー(/v1/sites)から受け取る。
struct SearchView: View {
    @EnvironmentObject private var router: Router
    @State private var query = ""
    @State private var sites: [Site] = []
    @State private var site = "all"
    @AppStorage("recentQueries") private var recentRaw = ""

    private var recent: [String] { recentRaw.split(separator: "\n").map(String.init) }

    var body: some View {
        List {
            TextField("検索", text: $query)
                .onSubmit(submit)
            Picker("サイト", selection: $site) {
                Text("すべて").tag("all")
                ForEach(sites) { Text($0.name).tag($0.id) }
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
        router.go(.results(query: q, site: site))
    }
}

struct SearchResultsView: View {
    let query: String
    let site: String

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
                    NavigationLink(value: Route.video(item.id)) {
                        ItemRow(title: item.title,
                                subtitle: joined(item.isLive == true ? "🔴LIVE" : nil,
                                                 site == "all" ? router.siteNames[item.site] : nil,
                                                 formatDuration(item.durationSec), item.channel),
                                thumbnail: item.thumbnailUrl)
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
            let result = try await APIClient.shared.search(query, site: site, page: page)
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

    @State private var name: String?
    @State private var items: [SearchItem] = []
    @State private var nextPage: Int? = 1
    @State private var loading = false
    @State private var error: String?
    @State private var tab = "videos"
    @State private var tabs: [String] = []
    /// nil: 未確認 / "local": このアプリで登録済み / "account": アカウント側で登録済み / "": 未登録
    @State private var subscription: String?

    var body: some View {
        LoadState(loading: loading, error: error, isEmpty: items.isEmpty, emptyText: "動画がありません",
                  retry: { Task { await loadMore() } }) {
            List {
                if !isFeed, let subscription {
                    subscribeButton(subscription)
                }
                if tabs.count > 1 {
                    Picker("表示", selection: $tab) {
                        Text("動画").tag("videos")
                        Text("ライブ").tag("streams")
                    }
                }
                ForEach(items) { item in
                    if item.isChannel {
                        NavigationLink(value: Route.channel(id: item.id, name: item.title)) {
                            ItemRow(title: item.title, icon: "person.crop.circle")
                        }
                    } else {
                        NavigationLink(value: Route.video(item.id)) {
                            ItemRow(title: item.title,
                                    subtitle: joined(item.isLive == true ? "🔴LIVE" : nil,
                                                     formatDuration(item.durationSec),
                                                     isFeed ? item.channel : formatDate(item.publishedAt)),
                                    thumbnail: item.thumbnailUrl)
                        }
                    }
                }
                if nextPage != nil {
                    Button(loading ? "読み込み中…" : "もっと見る") { Task { await loadMore() } }
                        .disabled(loading)
                }
            }
        }
        .navigationTitle(name ?? initialName ?? "チャンネル")
        .task {
            if items.isEmpty { await loadMore() }
            if !isFeed, subscription == nil { await loadSubscription() }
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
            let result = isFeed ? try await APIClient.shared.feed(channelId, page: page)
                                : try await APIClient.shared.channel(channelId, page: page, tab: tab)
            guard requested == tab else { loading = false; return }  // 読み込み中に切り替えられた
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
