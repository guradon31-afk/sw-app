import SwiftUI

/// 検索。サイトの選択肢はサーバー(/v1/sites)から受け取る。
struct SearchView: View {
    @State private var query = ""
    @State private var sites: [Site] = []
    @State private var site = "all"
    @State private var submitted: String?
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
        .navigationDestination(item: $submitted) { q in
            SearchResultsView(query: q, site: site, siteNames: Dictionary(uniqueKeysWithValues: sites.map { ($0.id, $0.name) }))
        }
        .task {
            if sites.isEmpty, let loaded = try? await APIClient.shared.sites() { sites = loaded }
        }
    }

    private func submit() {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        recentRaw = ([q] + recent.filter { $0 != q }).prefix(8).joined(separator: "\n")
        submitted = q
    }
}

struct SearchResultsView: View {
    let query: String
    let site: String
    let siteNames: [String: String]

    @State private var items: [SearchItem] = []
    @State private var nextPage: Int? = 1
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        LoadState(loading: loading, error: error, isEmpty: items.isEmpty, emptyText: "見つかりませんでした",
                  retry: { Task { await loadMore() } }) {
            List {
                ForEach(items) { item in
                    NavigationLink(value: item.id) {
                        ItemRow(title: item.title,
                                subtitle: joined(site == "all" ? siteNames[item.site] : nil,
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
        .navigationDestination(for: String.self) { VideoDetailView(videoId: $0) }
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
