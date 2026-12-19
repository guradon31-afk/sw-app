import AVKit
import SwiftUI

/// 動画の詳細: 再生(音声/動画)・Watchに保存・プレイリストに追加
struct VideoDetailView: View {
    let videoId: String

    @EnvironmentObject private var player: Player
    @EnvironmentObject private var downloads: Downloads
    @EnvironmentObject private var router: Router
    @State private var detail: VideoDetail?
    @State private var error: String?
    @State private var showPlaylistPicker = false

    var body: some View {
        Group {
            if let detail {
                List {
                    VStack(alignment: .leading, spacing: 4) {
                        Thumbnail(path: detail.thumbnailUrl, height: 80)
                        Text(detail.title).font(.headline)
                        Text(detail.isLive == true ? "🔴 ライブ配信中" : formatDuration(detail.durationSec))
                            .font(.caption2).foregroundStyle(detail.isLive == true ? .red : .secondary)
                    }
                    .listRowBackground(Color.clear)

                    if let channel = detail.channel {
                        if let channelId = detail.channelId {
                            NavigationLink(value: Route.channel(id: "\(detail.site):\(channelId)", name: channel)) {
                                Label(channel, systemImage: "person.crop.circle")
                            }
                        } else {
                            Label(channel, systemImage: "person.crop.circle").foregroundStyle(.secondary)
                        }
                    }

                    Section("再生") {
                        ForEach(modes(detail)) { mode in
                            Button { play(detail, mode) } label: {
                                Label("\(mode.label)で再生", systemImage: mode.icon)
                            }
                        }
                    }
                    if detail.isLive != true {  // ライブは保存できない
                        Section("Watchに保存") {
                            ForEach(modes(detail)) { mode in downloadRow(detail, mode) }
                        }
                    }
                    Button { showPlaylistPicker = true } label: {
                        Label("プレイリストに追加", systemImage: "text.badge.plus")
                    }
                    if !detail.description.isEmpty {
                        Text(detail.description).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            } else if let error {
                VStack(spacing: 8) {
                    Text(error).font(.footnote).multilineTextAlignment(.center)
                    Button("再読み込み") { Task { await load() } }
                }
            } else {
                ProgressView()
            }
        }
        .sheet(isPresented: $showPlaylistPicker) {
            if let detail { PlaylistPicker(videoId: detail.id, modes: modes(detail)) }
        }
        .task { if detail == nil { await load() } }
    }

    private func modes(_ detail: VideoDetail) -> [Mode] {
        let available = detail.modes.compactMap(Mode.init(rawValue:))
        // 動画を先(既定)にする
        return [Mode.video, Mode.audio].filter { available.isEmpty || available.contains($0) }
    }

    @ViewBuilder
    private func downloadRow(_ detail: VideoDetail, _ mode: Mode) -> some View {
        if downloads.item(detail.id, mode) != nil {
            Label("\(mode.label): 保存済み", systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
        } else if let progress = downloads.active[Downloads.key(detail.id, mode)] {
            VStack(alignment: .leading) {
                Text("\(mode.label): 保存中").font(.footnote)
                ProgressView(value: progress)
            }
        } else {
            Button {
                downloads.download(videoId: detail.id, mode: mode, title: detail.title,
                                   durationSec: detail.durationSec)
            } label: {
                Label(mode.label, systemImage: "arrow.down.circle")
            }
        }
    }

    private func play(_ detail: VideoDetail, _ mode: Mode) {
        // Watchに保存済みならそれを使う(圏外でも再生でき、通信も減る)
        let source: PlayItem.Source = downloads.item(detail.id, mode).map { .local(downloads.fileURL($0)) }
            ?? .stream(id: detail.id)
        player.play([PlayItem(title: detail.title, mode: mode, durationSec: detail.durationSec, source: source,
                              videoId: detail.id, channel: detail.channel, channelId: detail.channelId)])
        router.go(.nowPlaying)
    }

    private func load() async {
        error = nil
        do {
            detail = try await APIClient.shared.video(videoId)
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// 再生中の画面。動画は画面いっぱいに映し、操作ボタンはタップで出し入れする。
/// 音声は操作ボタンを大きく出す。
struct NowPlayingView: View {
    @EnvironmentObject private var player: Player
    @State private var showControls = true
    @State private var hideTask: Task<Void, Never>?

    private var showsVideo: Bool {
        // 前面でない間は映像の表示を外す(プレイヤーが映像につながったままだとwatchOSに止められる)
        player.sceneActive && player.current?.mode == .video
            && (player.phase == .playing || player.phase == .paused)
    }

    @State private var page = 0

    var body: some View {
        // 上にスワイプ(またはデジタルクラウン)でメニューのページ
        TabView(selection: $page) {
            playerPage.tag(0)
            NowPlayingMenu().tag(1)
        }
        .tabViewStyle(.verticalPage)
        .navigationTitle(player.queue.count > 1 ? "\(player.index + 1)/\(player.queue.count)" : "")
        .toolbar(page == 0 && showsVideo && !showControls ? .hidden : .automatic, for: .navigationBar)
    }

    @ViewBuilder
    private var playerPage: some View {
        if let item = player.current {
            if showsVideo {
                videoScreen(item)
            } else {
                audioScreen(item)
            }
        } else {
            Text("再生していません").foregroundStyle(.secondary)
        }
    }

    private func videoScreen(_ item: PlayItem) -> some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()
            VideoPlayer(player: player.avPlayer)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            if showControls {
                VStack(spacing: 4) {
                    Text(item.title).font(.caption2).lineLimit(1)
                    progress
                    controls
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
                .transition(.opacity)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { toggleControls() }
        .onAppear { scheduleHide() }
    }

    private func audioScreen(_ item: PlayItem) -> some View {
        VStack(spacing: 6) {
            status.frame(maxHeight: .infinity)
            Text(item.title).font(.caption2).lineLimit(1)
            progress
            controls
        }
    }

    @ViewBuilder
    private var progress: some View {
        if player.duration > 0 {
            ProgressView(value: min(player.elapsed, player.duration), total: player.duration)
        }
    }

    private func toggleControls() {
        withAnimation { showControls.toggle() }
        if showControls { scheduleHide() }
    }

    /// 操作しなければ3秒で操作ボタンを隠し、映像を広く見せる
    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, player.phase == .playing else { return }
            withAnimation { showControls = false }
        }
    }

    @ViewBuilder
    private var status: some View {
        switch player.phase {
        case .preparing(let progress):
            VStack {
                Text("サーバーで準備中").font(.footnote)
                ProgressView(value: progress)
                Text("\(Int(progress * 100))%").font(.caption2).foregroundStyle(.secondary)
            }
        case .loading:
            ProgressView()
        case .paused where player.autoplayMessage != nil:
            VStack {
                ProgressView()
                Text(player.autoplayMessage ?? "").font(.caption2).foregroundStyle(.secondary)
            }
        case .failed(let message):
            Text(message).font(.footnote).multilineTextAlignment(.center)
        default:
            Image(systemName: "waveform").font(.system(size: 36))
                .symbolEffect(.variableColor, isActive: player.phase == .playing)
        }
    }

    private var controls: some View {
        HStack {
            Button { player.previous(); scheduleHide() } label: { Image(systemName: "backward.fill") }
            Button { player.skip(-15); scheduleHide() } label: { Image(systemName: "gobackward.15") }
            Button { player.togglePlayPause(); scheduleHide() } label: {
                Image(systemName: player.phase == .playing ? "pause.fill" : "play.fill")
            }
            Button { player.skip(30); scheduleHide() } label: { Image(systemName: "goforward.30") }
            Button { player.next(); scheduleHide() } label: { Image(systemName: "forward.fill") }
                .disabled(!player.canGoNext)

        }
        .buttonStyle(.plain)
        .font(.footnote)
    }
}


/// 再生画面の2ページ目: 動画/音声の切り替え・保存・プレイリスト・チャンネル・ループ
struct NowPlayingMenu: View {
    @EnvironmentObject private var player: Player
    @EnvironmentObject private var downloads: Downloads
    @State private var showPlaylistPicker = false

    var body: some View {
        if let item = player.current {
            List {
                Text(item.title).font(.footnote).lineLimit(2)
                Label(player.longFormActive ? "閉じても再生できます" : "閉じると止まります(イヤホン未使用)",
                      systemImage: player.longFormActive ? "checkmark.circle" : "exclamationmark.circle")
                    .font(.caption2).foregroundStyle(.secondary)
                if item.mode == .video {
                    Button { player.setMode(.audio) } label: { Label("音声のみにする", systemImage: "headphones") }
                } else {
                    Button { player.setMode(.video) } label: { Label("動画にする", systemImage: "play.rectangle") }
                }
                if let videoId = item.videoId {
                    downloadRow(item, videoId: videoId)
                    Button { showPlaylistPicker = true } label: {
                        Label("プレイリストに追加", systemImage: "text.badge.plus")
                    }
                }
                Button { player.repeatMode = player.repeatMode.next } label: {
                    Label(repeatLabel, systemImage: player.repeatMode.icon)
                }
                if let channelId = item.channelId, let videoId = item.videoId,
                   let site = videoId.split(separator: ":").first {
                    NavigationLink(value: Route.channel(id: "\(site):\(channelId)", name: item.channel)) {
                        Label(item.channel ?? "チャンネル", systemImage: "person.crop.circle")
                    }
                }
                if let videoId = item.videoId {
                    NavigationLink(value: Route.video(videoId)) {
                        Label("動画の詳細", systemImage: "info.circle")
                    }
                }
            }
            .sheet(isPresented: $showPlaylistPicker) {
                if let videoId = item.videoId {
                    PlaylistPicker(videoId: videoId, modes: [item.mode, item.mode == .video ? .audio : .video])
                }
            }
        } else {
            Text("再生していません").foregroundStyle(.secondary)
        }
    }

    private var repeatLabel: String {
        switch player.repeatMode {
        case .off: return "ループ: オフ"
        case .one: return "ループ: 1本"
        case .all: return "ループ: 全部"
        }
    }

    @ViewBuilder
    private func downloadRow(_ item: PlayItem, videoId: String) -> some View {
        let label = item.mode == .video ? "動画" : "音声"
        if downloads.item(videoId, item.mode) != nil {
            Label("Watchに保存済み(\(label))", systemImage: "checkmark.circle").foregroundStyle(.secondary)
        } else if let progress = downloads.active[Downloads.key(videoId, item.mode)] {
            VStack(alignment: .leading) {
                Text("Watchに保存中(\(label))").font(.footnote)
                ProgressView(value: progress)
            }
        } else {
            Button {
                downloads.download(videoId: videoId, mode: item.mode, title: item.title,
                                   durationSec: item.durationSec)
            } label: {
                Label("Watchにダウンロード(\(label))", systemImage: "arrow.down.circle")
            }
        }
    }
}
