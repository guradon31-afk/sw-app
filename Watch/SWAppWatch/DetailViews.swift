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
                            .font(.footnote).foregroundStyle(detail.isLive == true ? .red : .secondary)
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
                        Section("\(deviceName)に保存") {
                            ForEach(modes(detail)) { mode in downloadRow(detail, mode) }
                        }
                    }
                    Button { showPlaylistPicker = true } label: {
                        Label("プレイリストに追加", systemImage: "text.badge.plus")
                    }
                    if !detail.description.isEmpty {
                        Text(detail.description).font(.footnote).foregroundStyle(.secondary)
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
/// 音声は波形を出し、なぞった位置へシークできる。どちらもデジタルクラウンでシークできる。
struct NowPlayingView: View {
    @EnvironmentObject private var player: Player
    @ObservedObject private var waveforms = WaveformStore.shared
    @State private var showControls = true
    @State private var hideTask: Task<Void, Never>?
    @State private var page = 0
    /// デジタルクラウンの回転量(1目盛り = crownStep 秒)
    @State private var crown: Double = 0
    /// クラウンで動かしている途中の行き先(秒)。回し終わってから一度だけシークする。
    @State private var crownTarget: Double?
    @State private var crownTask: Task<Void, Never>?
    @FocusState private var playerFocused: Bool

    private static let crownStep: Double = 5
    #if os(watchOS)
    private static let bigButtonSize: CGFloat = 24
    private static let edgeFont: Font = .caption2
    private static let edgeWidth: CGFloat = 22
    #else
    private static let bigButtonSize: CGFloat = 34
    private static let edgeFont: Font = .title3
    private static let edgeWidth: CGFloat = 48
    #endif
    private static let crownRange: Double = 120
    /// クラウンの値を0に戻している最中(その変化はシークに数えない)
    @State private var resettingCrown = false

    private var showsVideo: Bool {
        player.current?.mode == .video && (player.phase == .playing || player.phase == .paused)
    }

    var body: some View {
        #if os(watchOS)
        watchBody
        #else
        phoneBody
        #endif
    }

    #if !os(watchOS)
    /// iPhone: 上に映像(音声は波形)と操作、下にメニュー
    private var phoneBody: some View {
        VStack(spacing: 0) {
            if let item = player.current {
                VStack(spacing: 10) {
                    if showsVideo {
                        VideoPlayer(player: player.avPlayer)
                            .aspectRatio(16 / 9, contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    } else if isReady {
                        WaveformSeekBar(peaks: item.videoId.flatMap { waveforms.peaks(for: $0) },
                                        elapsed: player.elapsed, duration: player.duration) { player.seek(to: $0) }
                            .frame(height: 140)
                    } else {
                        status.frame(height: 160)
                    }
                    Text(item.title).font(.headline).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    if showsVideo, player.duration > 0 {
                        // 映像の時は平らなバー(なぞってシーク)
                        WaveformSeekBar(peaks: nil, elapsed: player.elapsed, duration: player.duration) {
                            player.seek(to: $0)
                        }
                        .frame(height: 28)
                    }
                    if isReady { timeRow }
                    controls
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                NowPlayingMenu()
            } else {
                Text("再生していません").foregroundStyle(.secondary)
            }
        }
        .navigationTitle(player.queue.count > 1 ? "\(player.index + 1)/\(player.queue.count)" : "")
        .navigationBarTitleDisplayMode(.inline)
    }
    #endif

    #if os(watchOS)
    private var watchBody: some View {
        // 上にスワイプでメニューのページ(デジタルクラウンはシークに使う)
        TabView(selection: $page) {
            playerPage
                .focusable(true)
                .focused($playerFocused)
                // 範囲を広く取ると目盛りの数だけ準備されて落ちるので、狭い範囲にして
                // シークするたびに0へ戻す
                .digitalCrownRotation($crown, from: -Self.crownRange, through: Self.crownRange, by: 1,
                                      sensitivity: .medium, isContinuous: false,
                                      isHapticFeedbackEnabled: true)
                .onChange(of: crown) { old, new in
                    if resettingCrown { resettingCrown = false; return }
                    crownMoved(by: new - old)
                }
                .tag(0)
            NowPlayingMenu().tag(1)
        }
        .tabViewStyle(.verticalPage)
        .navigationTitle(player.queue.count > 1 ? "\(player.index + 1)/\(player.queue.count)" : "")
        .toolbar(page == 0 && showsVideo && !showControls ? .hidden : .automatic, for: .navigationBar)
        .onAppear { playerFocused = true }
        .onChange(of: page) { _, new in if new == 0 { playerFocused = true } }
    }
    #endif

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

    // MARK: - デジタルクラウンでシーク

    private func crownMoved(by delta: Double) {
        guard player.duration > 0, delta != 0 else { return }
        let base = crownTarget ?? player.elapsed
        crownTarget = min(max(base + delta * Self.crownStep, 0), player.duration)
        if showsVideo, !showControls { withAnimation { showControls = true } }
        crownTask?.cancel()
        crownTask = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let target = crownTarget else { return }
            player.seek(to: target)
            crownTarget = nil
            if crown != 0 { resettingCrown = true; crown = 0 }
            scheduleHide()
        }
    }

    // MARK: - 画面

    private func videoScreen(_ item: PlayItem) -> some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()
            VideoPlayer(player: player.avPlayer)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            if showControls {
                VStack(spacing: 2) {
                    Text(item.title).font(.footnote).lineLimit(1)
                    progress
                    controls
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 3)
                .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
                .transition(.opacity)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { toggleControls() }
        .onAppear { scheduleHide() }
    }

    private func audioScreen(_ item: PlayItem) -> some View {
        VStack(spacing: 2) {
            Text(item.title).font(.footnote).lineLimit(2)
            if isReady {
                WaveformSeekBar(peaks: item.videoId.flatMap { waveforms.peaks(for: $0) },
                                elapsed: crownTarget ?? player.elapsed,
                                duration: player.duration) { player.seek(to: $0) }
                    .frame(maxHeight: .infinity)
                timeRow
            } else {
                status.frame(maxHeight: .infinity)
            }
            controls
        }
    }

    private var isReady: Bool {
        (player.phase == .playing || player.phase == .paused) && player.autoplayMessage == nil
    }

    /// 動画用: 細いバーと時間
    @ViewBuilder
    private var progress: some View {
        if player.duration > 0 {
            VStack(spacing: 0) {
                ProgressView(value: min(crownTarget ?? player.elapsed, player.duration), total: player.duration)
                timeRow
            }
        }
    }

    private var timeRow: some View {
        HStack {
            Text(formatTime(crownTarget ?? player.elapsed))
                .foregroundStyle(crownTarget == nil ? Color.secondary : Color.accentColor)
            Spacer()
            Text(formatTime(player.duration)).foregroundStyle(.secondary)
        }
        .font(.caption2.monospacedDigit())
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
            guard !Task.isCancelled, player.phase == .playing, crownTarget == nil else { return }
            withAnimation { showControls = false }
        }
    }

    @ViewBuilder
    private var status: some View {
        switch player.phase {
        case .preparing(let progress):
            VStack {
                Text("サーバーで準備中").font(.body)
                ProgressView(value: progress)
                Text("\(Int(progress * 100))%").font(.footnote).foregroundStyle(.secondary)
            }
        case .loading:
            ProgressView()
        case .paused where player.autoplayMessage != nil:
            VStack {
                ProgressView()
                Text(player.autoplayMessage ?? "").font(.footnote).foregroundStyle(.secondary)
            }
        case .failed(let message):
            Text(message).font(.body).multilineTextAlignment(.center)
        default:
            Image(systemName: "waveform").font(.system(size: 36))
                .symbolEffect(.variableColor, isActive: player.phase == .playing)
        }
    }

    /// 15秒戻る・再生/一時停止・30秒進むを大きく、前/次は端に小さく置いて押し間違えないようにする
    private var controls: some View {
        HStack(spacing: 0) {
            Button { player.previous(); scheduleHide() } label: {
                Image(systemName: "backward.end.fill").font(Self.edgeFont)
                    .frame(width: Self.edgeWidth, height: 40)
            }
            .foregroundStyle(.secondary)
            bigButton("gobackward.15") { player.skip(-15) }
            bigButton(player.phase == .playing ? "pause.fill" : "play.fill") { player.togglePlayPause() }
            bigButton("goforward.30") { player.skip(30) }
            Button { player.next(); scheduleHide() } label: {
                Image(systemName: "forward.end.fill").font(Self.edgeFont)
                    .frame(width: Self.edgeWidth, height: 40)
            }
            .foregroundStyle(.secondary)
            .disabled(!player.canGoNext)
        }
        .buttonStyle(.plain)
    }

    private func bigButton(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button { action(); scheduleHide() } label: {
            Image(systemName: symbol)
                .font(.system(size: Self.bigButtonSize, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: 40)
                .contentShape(Rectangle())
        }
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
                Text(item.title).font(.headline).lineLimit(3)
                Label(player.longFormActive ? "閉じても再生できます" : "閉じると止まります(イヤホン未使用)",
                      systemImage: player.longFormActive ? "checkmark.circle" : "exclamationmark.circle")
                    .font(.footnote).foregroundStyle(.secondary)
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
            Label("\(deviceName)に保存済み(\(label))", systemImage: "checkmark.circle").foregroundStyle(.secondary)
        } else if let progress = downloads.active[Downloads.key(videoId, item.mode)] {
            VStack(alignment: .leading) {
                Text("\(deviceName)に保存中(\(label))").font(.footnote)
                ProgressView(value: progress)
            }
        } else {
            Button {
                downloads.download(videoId: videoId, mode: item.mode, title: item.title,
                                   durationSec: item.durationSec)
            } label: {
                Label("\(deviceName)にダウンロード(\(label))", systemImage: "arrow.down.circle")
            }
        }
    }
}
