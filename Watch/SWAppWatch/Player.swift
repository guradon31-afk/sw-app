import AVFoundation
import Foundation
import MediaPlayer

/// 再生する1曲(1本)。どこから取るかを持つ。
struct PlayItem: Identifiable, Hashable, Sendable {
    enum Source: Hashable, Sendable {
        case stream(id: String)                 // サーバー経由(必要ならサーバーで準備)
        case libraryFile(path: String)          // サーバーのライブラリ(保存済み)
        case local(URL)                         // Watchにダウンロード済み
    }

    let id = UUID()
    let title: String
    let mode: Mode
    let durationSec: Int?
    let source: Source
    /// 視聴履歴に記録するための情報("<サイト>:<動画ID>" など)
    var videoId: String? = nil
    var channel: String? = nil
    var channelId: String? = nil
}

/// 再生の管理。キュー(プレイリスト)を順に再生し、サーバーで準備が要る動画は
/// 準備が終わるまで待ってから再生する。
@MainActor
final class Player: ObservableObject {
    static let shared = Player()

    enum Phase: Equatable {
        case idle
        case preparing(Double)     // サーバーで準備中(0〜1)
        case loading
        case playing
        case paused
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var queue: [PlayItem] = []
    @Published private(set) var index = 0
    @Published private(set) var elapsed: Double = 0
    @Published private(set) var duration: Double = 0

    let avPlayer = AVPlayer()
    private let api = APIClient.shared
    private var loadTask: Task<Void, Never>?
    private var endObserver: NSObjectProtocol?
    private var failObserver: NSObjectProtocol?
    private var timeObserver: Any?
    /// このセッションで再生した動画(自動再生で同じ動画に戻らないように)
    private var playedIds: [String] = []
    @Published private(set) var autoplayMessage: String?

    var current: PlayItem? { queue.indices.contains(index) ? queue[index] : nil }
    var hasNext: Bool { index + 1 < queue.count }
    var hasPrevious: Bool { index > 0 }

    private init() {
        configureRemoteCommands()
        timeObserver = avPlayer.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 1, preferredTimescale: 600), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.elapsed = time.seconds.isFinite ? time.seconds : 0
                if let d = self.avPlayer.currentItem?.duration.seconds, d.isFinite, d > 0 {
                    self.duration = d
                }
            }
        }
    }

    // MARK: - 操作

    func play(_ items: [PlayItem], startAt: Int = 0) {
        guard !items.isEmpty else { return }
        queue = items
        index = min(max(0, startAt), items.count - 1)
        load()
    }

    func togglePlayPause() {
        switch phase {
        case .playing:
            avPlayer.pause()
            phase = .paused
        case .paused:
            avPlayer.play()
            phase = .playing
        case .failed:
            load()
        default:
            break
        }
        updateNowPlaying()
    }

    func next() {
        guard hasNext else { return }
        index += 1
        load()
    }

    func previous() {
        if elapsed > 5 || !hasPrevious {
            avPlayer.seek(to: .zero)
            return
        }
        index -= 1
        load()
    }

    func skip(_ seconds: Double) {
        let target = max(0, elapsed + seconds)
        avPlayer.seek(to: CMTime(seconds: target, preferredTimescale: 600))
    }

    func stop() {
        loadTask?.cancel()
        avPlayer.pause()
        avPlayer.replaceCurrentItem(with: nil)
        queue = []
        index = 0
        phase = .idle
        elapsed = 0
        duration = 0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        try? AVAudioSession.sharedInstance().setActive(false)
    }

    // MARK: - 読み込み

    private func load() {
        loadTask?.cancel()
        avPlayer.pause()
        avPlayer.replaceCurrentItem(with: nil)
        elapsed = 0
        duration = Double(current?.durationSec ?? 0)
        guard let item = current else { return }
        phase = .loading
        updateNowPlaying()
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let url = try await self.resolve(item)
                try Task.checkCancellation()
                await self.activateAudioSession(for: item.mode)
                self.start(url)
            } catch is CancellationError {
                return
            } catch {
                self.phase = .failed(error.localizedDescription)
                self.updateNowPlaying()
            }
        }
    }

    private func resolve(_ item: PlayItem) async throws -> URL {
        switch item.source {
        case .local(let url):
            return url
        case .libraryFile(let path):
            return try await api.mediaURL(path)
        case .stream(let id):
            // サーバーで準備(ダウンロード・変換)が要る時は202が返るので、終わるまで待つ
            while true {
                try Task.checkCancellation()
                switch try await api.streamState(id, mode: item.mode) {
                case .ready(let url):
                    return url
                case .preparing(let progress, let retryAfter):
                    phase = .preparing(progress)
                    try await Task.sleep(for: .seconds(retryAfter))
                }
            }
        }
    }

    private func start(_ url: URL) {
        let playerItem = AVPlayerItem(url: url)
        observe(playerItem)
        avPlayer.replaceCurrentItem(with: playerItem)
        avPlayer.play()
        phase = .playing
        updateNowPlaying()
        if let item = current, let videoId = item.videoId {
            playedIds.append(videoId)
            if playedIds.count > 200 { playedIds.removeFirst(playedIds.count - 200) }
            let api = self.api
            Task {
                await api.addHistory(id: videoId, mode: item.mode, title: item.title, channel: item.channel,
                                     channelId: item.channelId, durationSec: item.durationSec)
            }
        }
    }

    private func observe(_ item: AVPlayerItem) {
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failObserver { NotificationCenter.default.removeObserver(failObserver) }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.hasNext {
                    self.next()
                } else {
                    self.phase = .paused
                    self.avPlayer.seek(to: .zero)
                    self.updateNowPlaying()
                    Task { await self.autoplayNext() }
                }
            }
        }
        failObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.phase = .failed("再生が途中で止まりました")
            }
        }
    }

    /// オーディオセッションを開始する。失敗しても再生自体は止めない。
    private func activateAudioSession(for mode: Mode) async {
        let session = AVAudioSession.sharedInstance()
        if mode == .audio {
            // 音声は画面を閉じても止まらないよう、長時間再生の音声として開始する
            // (UIBackgroundModes=audio。出力先はBluetoothイヤホン)
            do {
                try session.setCategory(.playback, mode: .default, policy: .longFormAudio)
                if try await session.activate(options: []) { return }
            } catch {
                print("[audio] longFormAudio activate failed: \(error)")
            }
        }
        // 動画、またはイヤホンが無い時は本体スピーカー向けで開始する(画面を閉じると止まる)
        do {
            try session.setCategory(.playback, mode: .moviePlayback, policy: .default)
            try session.setActive(true)
        } catch {
            print("[audio] default activate failed: \(error)")
        }
    }

    // MARK: - 自動再生

    /// キューの最後まで再生したら、設定に応じて投稿者の他の動画・おすすめから次を選んで続ける。
    private func autoplayNext() async {
        let mode = AutoplayMode(rawValue: UserDefaults.standard.string(forKey: "autoplayMode") ?? "")
            ?? .related
        guard mode != .off, let item = current, let videoId = item.videoId else { return }
        autoplayMessage = "次の動画を探しています…"
        defer { autoplayMessage = nil }
        var candidates: [SearchItem] = []
        do {
            if mode == .channel, let channelId = item.channelId {
                let site = videoId.split(separator: ":").first.map(String.init) ?? ""
                candidates = try await api.channel("\(site):\(channelId)", page: 1).items
            }
            if candidates.isEmpty {  // 投稿者が分からない時もおすすめで続ける
                candidates = try await api.related(videoId)
            }
        } catch {
            return
        }
        let played = Set(playedIds)
        guard current?.id == item.id, phase == .paused,  // 待つ間に別の再生が始まっていたらやめる
              let pick = candidates.first(where: { !played.contains($0.id) && $0.isLive != true && !$0.isChannel })
        else { return }
        queue.append(PlayItem(title: pick.title, mode: item.mode, durationSec: pick.durationSec,
                              source: .stream(id: pick.id), videoId: pick.id, channel: pick.channel,
                              channelId: pick.channelId))
        index = queue.count - 1
        load()
    }

    // MARK: - Now Playing

    private func updateNowPlaying() {
        guard let item = current else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: item.title,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: phase == .playing ? 1.0 : 0.0,
        ]
    }

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in if self?.phase == .paused { self?.togglePlayPause() } }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in if self?.phase == .playing { self?.togglePlayPause() } }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.next() }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.previous() }
            return .success
        }
    }
}
