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

    /// 形式(動画/音声)だけ変えた複製
    func with(mode: Mode) -> PlayItem {
        PlayItem(title: title, mode: mode, durationSec: durationSec, source: source, videoId: videoId,
                 channel: channel, channelId: channelId)
    }
}

/// 再生の管理。キュー(プレイリスト)を順に再生する。
///
/// 画面を閉じた状態(バックグラウンド)では、音が止まった瞬間にアプリが眠らされるため、
/// 「終わってから次を探す」と続かない。そこで再生が始まった時点で次の1本を用意して
/// AVQueuePlayer に積んでおき、終わったらWatch自身が切り替えるようにしている。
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
    @Published private(set) var autoplayMessage: String?
    /// ループ再生(1本 / 全部)。前回の設定を覚えておく。
    @Published var repeatMode = RepeatMode(rawValue: UserDefaults.standard.string(forKey: "repeatMode") ?? "")
        ?? .off {
        didSet {
            UserDefaults.standard.set(repeatMode.rawValue, forKey: "repeatMode")
            if oldValue != repeatMode { prepareNext() }  // 積んである次の1本を選び直す
        }
    }

    let avPlayer = AVQueuePlayer()
    private let api = APIClient.shared
    private var loadTask: Task<Void, Never>?
    /// 読み込みごとの目印。古い読み込みの結果で、新しい再生の状態を上書きしないために使う。
    private var loadToken = UUID()
    private var prepareTask: Task<Void, Never>?
    private var timeObserver: Any?
    private var notificationObservers: [NSObjectProtocol] = []
    /// いま再生中の AVPlayerItem と、次に積んである分
    private var currentPlayerItem: AVPlayerItem?
    private var preloaded: (index: Int, item: AVPlayerItem)?
    /// このセッションで再生した動画(自動再生で同じ動画に戻らないように)
    private var playedIds: [String] = []
    /// イヤホン向けの長時間再生の音声として開始できたか(アプリを閉じても鳴り続けられるか)
    @Published private(set) var longFormActive = false
    /// アプリを閉じている間は、動画も音声だけで流す
    private var inBackground = false
    /// 画面が非アクティブ(手首を下ろした等)かどうか。アプリ側から知らせる。
    var sceneInactive = false
    /// 画面が前面(アクティブ)か。前面でない間は映像の表示を外す(つないだままだとwatchOSに止められる)
    @Published var sceneActive = true
    /// iPhoneで小窓再生(ピクチャ・イン・ピクチャ)中か
    @Published var pipActive = false
    /// 動画を再生中に、音声版のURLを先に取っておく(アプリを閉じた瞬間に通信なしで切り替えるため)
    private var backgroundAudio: (itemId: UUID, url: URL)?
    private var backgroundAudioTask: Task<Void, Never>?

    /// 実際に取得する形式。アプリを閉じている間は動画も音声にする。
    private func effectiveMode(_ item: PlayItem) -> Mode {
        inBackground && longFormActive ? .audio : item.mode
    }

    var current: PlayItem? { queue.indices.contains(index) ? queue[index] : nil }
    var hasNext: Bool { index + 1 < queue.count }
    var hasPrevious: Bool { index > 0 }

    private var heartbeat: Timer?

    private init() {
        configureRemoteCommands()
        // 診断ログ: 再生中は5秒ごとに状態を記録する(アプリが眠らされると途切れるので分かる)
        heartbeat = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.phase == .playing || self.phase == .loading else { return }
                let item = self.avPlayer.currentItem
                let buffered = item?.loadedTimeRanges.last.map { CMTimeRangeGetEnd($0.timeRangeValue).seconds } ?? 0
                DebugLog.shared.add(String(format: "hb t=%.1f buf=%.1f rate=%.1f status=%d item=%d err=%@",
                                           self.elapsed, buffered, self.avPlayer.rate,
                                           self.avPlayer.timeControlStatus.rawValue,
                                           item?.status.rawValue ?? -1,
                                           item?.error?.localizedDescription ?? "-"))
            }
        }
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
        let center = NotificationCenter.default
        notificationObservers.append(center.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] note in
            let ended = note.object as? AVPlayerItem
            MainActor.assumeIsolated { self?.handleEnd(of: ended) }
        })
        // watchOSに勝手に止められた時(画面オフ・アプリを閉じた・割り込み)に再開する
        notificationObservers.append(center.addObserver(
            forName: AVPlayer.rateDidChangeNotification, object: avPlayer, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleRateChange() }
        })
        notificationObservers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                .flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt)
                .map(AVAudioSession.InterruptionOptions.init(rawValue:)) ?? []
            MainActor.assumeIsolated {
                guard let self else { return }
                if type == .began {
                    self.interrupted = true
                    return
                }
                self.interrupted = false
                guard type == .ended, self.phase == .playing else { return }
                if options.contains(.shouldResume) || self.longFormActive { self.avPlayer.play() }
            }
        })
        // 診断ログ用: 出力先の変化・割り込み・通信の途切れ・エラー
        notificationObservers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) ?? 0
            MainActor.assumeIsolated { DebugLog.shared.add("routeChange reason=\(reason)") }
        })
        notificationObservers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) ?? 99
            MainActor.assumeIsolated { DebugLog.shared.add("interruption type=\(type)") }
        })
        notificationObservers.append(center.addObserver(
            forName: AVPlayerItem.playbackStalledNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { DebugLog.shared.add("playbackStalled") }
        })
        notificationObservers.append(center.addObserver(
            forName: AVPlayerItem.newErrorLogEntryNotification, object: nil, queue: .main) { note in
            let event = (note.object as? AVPlayerItem)?.errorLog()?.events.last
            let text = "errorLog \(event?.errorStatusCode ?? 0) \(event?.errorComment ?? "")"
            MainActor.assumeIsolated { DebugLog.shared.add(text) }
        })
        notificationObservers.append(center.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] note in
            let failed = note.object as? AVPlayerItem
            MainActor.assumeIsolated {
                guard let self, failed === self.currentPlayerItem else { return }
                self.phase = .failed("再生が途中で止まりました")
            }
        })
    }

    // MARK: - 操作

    /// 再生リストから再生している時の、その再生リストの目印(前回どこまで見たかを覚えるため)
    private var contextKey: String?

    func play(_ items: [PlayItem], startAt: Int = 0, context: String? = nil) {
        guard !items.isEmpty else { return }
        contextKey = context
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

    /// 次へ。キューに次が無ければ、その場で次の動画(自動再生と同じ候補)を探して進む。
    func next() {
        if hasNext {
            index += 1
            load()
            return
        }
        guard let item = current, item.videoId != nil else { return }
        prepareTask?.cancel()
        autoplayMessage = "次の動画を探しています…"
        Task {
            defer { autoplayMessage = nil }
            // 自動再生がオフでも、ボタンを押した時は「おすすめ」から選ぶ
            guard let pick = await autoplayCandidate(after: item, forceRelated: true),
                  current?.id == item.id else { return }
            queue.append(pick)
            index = queue.count - 1
            load()
        }
    }

    /// 次へ進めるか(動画IDが分かっていれば、候補を探して進める)
    var canGoNext: Bool { hasNext || current?.videoId != nil }

    func previous() {
        if elapsed > 5 || !hasPrevious {
            avPlayer.seek(to: .zero)
            return
        }
        index -= 1
        load()
    }

    func skip(_ seconds: Double) {
        seek(to: elapsed + seconds)
    }

    /// 指定した秒へ移動する(波形のタッチ・デジタルクラウンから)
    func seek(to seconds: Double) {
        var target = max(0, seconds)
        if duration > 0 { target = min(target, max(0, duration - 1)) }
        elapsed = target  // 表示をすぐ追従させる
        avPlayer.seek(to: CMTime(seconds: target, preferredTimescale: 600))
        updateNowPlaying()
    }

    func stop() {
        loadTask?.cancel()
        prepareTask?.cancel()
        avPlayer.pause()
        avPlayer.removeAllItems()
        currentPlayerItem = nil
        preloaded = nil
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
        prepareTask?.cancel()
        avPlayer.pause()
        avPlayer.removeAllItems()
        currentPlayerItem = nil
        preloaded = nil
        elapsed = 0
        duration = Double(current?.durationSec ?? 0)
        guard let item = current else { return }
        phase = .loading
        updateNowPlaying()
        let token = UUID()
        loadToken = token
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let url = try await self.resolve(item, showProgress: true)
                try Task.checkCancellation()
                await self.activateAudioSession(for: item.mode)
                guard self.loadToken == token else { return }
                self.start(url)
            } catch {
                // 取り消し(別の動画を選んだ等)はエラーとして見せない
                if Task.isCancelled || error is CancellationError
                    || (error as? URLError)?.code == .cancelled || self.loadToken != token {
                    return
                }
                self.phase = .failed(error.localizedDescription)
                self.updateNowPlaying()
                self.skipUnplayable(after: error, token: token)
            }
        }
    }

    /// 続けて飛ばした数(通信の不調などで全部飛ばしてしまわないよう、上限を設ける)
    private var consecutiveSkips = 0

    /// プレイリストの中の再生できない動画(非公開・削除済み・メンバー限定など)は、少し待って次へ進む。
    /// サーバーが「再生できない」と答えた時だけ飛ばす(通信エラーでは飛ばさない)。
    private func skipUnplayable(after error: Error, token: UUID) {
        guard case APIClient.APIError.server = error, index + 1 < queue.count, consecutiveSkips < 5 else { return }
        consecutiveSkips += 1
        DebugLog.shared.add("skip unplayable: \(error.localizedDescription)")
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, self.loadToken == token, case .failed = self.phase else { return }
            self.index += 1
            self.load()
        }
    }

    private func resolve(_ item: PlayItem, showProgress: Bool) async throws -> URL {
        switch item.source {
        case .local(let url):
            return url
        case .libraryFile(let path):
            return try await api.mediaURL(path)
        case .stream(let id):
            // サーバーで準備(ダウンロード・変換)が要る時は202が返るので、終わるまで待つ
            while true {
                try Task.checkCancellation()
                switch try await api.streamState(id, mode: effectiveMode(item)) {
                case .ready(let url):
                    return url
                case .preparing(let progress, let retryAfter):
                    if showProgress, !Task.isCancelled { phase = .preparing(progress) }
                    try await Task.sleep(for: .seconds(retryAfter))
                }
            }
        }
    }

    private func start(_ url: URL) {
        consecutiveSkips = 0
        let playerItem = AVPlayerItem(url: url)
        avPlayer.removeAllItems()
        avPlayer.insert(playerItem, after: nil)
        currentPlayerItem = playerItem
        avPlayer.play()
        phase = .playing
        becameCurrent()
    }

    /// 再生が始まった(または次へ切り替わった)時の共通処理: 履歴・Now Playing・次の準備
    private func becameCurrent() {
        updateNowPlaying()
        if let contextKey, let item = current, let videoId = item.videoId {
            LastPlayed.save(contextKey, videoId: videoId, title: item.title)
        }
        if let item = current, let videoId = item.videoId {
            playedIds.append(videoId)
            if playedIds.count > 200 { playedIds.removeFirst(playedIds.count - 200) }
            let api = self.api
            Task {
                await api.addHistory(id: videoId, mode: item.mode, title: item.title, channel: item.channel,
                                     channelId: item.channelId, durationSec: item.durationSec)
            }
        }
        prepareNext()
    }

    private func handleEnd(of ended: AVPlayerItem?) {
        guard let ended, ended === currentPlayerItem else { return }
        if let next = preloaded {
            // 次の1本は積んであるので、AVQueuePlayerが既に切り替えている
            preloaded = nil
            index = next.index
            currentPlayerItem = next.item
            elapsed = 0
            duration = Double(current?.durationSec ?? 0)
            if avPlayer.currentItem == nil { avPlayer.insert(next.item, after: nil) }
            avPlayer.play()
            phase = .playing
            becameCurrent()
            return
        }
        // 用意が間に合わなかった時(画面を開いている時はこちらでも続けられる)
        if repeatMode == .one {
            load()
            return
        }
        if hasNext {
            next()
            return
        }
        if repeatMode == .all, !queue.isEmpty {
            index = 0
            load()
            return
        }
        phase = .paused
        updateNowPlaying()
        Task { await autoplayAfterEnd() }
    }

    // MARK: - 次の1本の準備

    /// 次に再生するもの(ループなら同じ1本・キューの次・最初に戻る・自動再生の候補)を用意して積む
    private func prepareNext() {
        prepareTask?.cancel()
        if let old = preloaded {  // 設定が変わった時に積み直せるよう、前の分は外す
            avPlayer.remove(old.item)
            preloaded = nil
        }
        let baseIndex = index
        guard let base = current, currentPlayerItem != nil else { return }
        let repeatMode = self.repeatMode
        prepareTask = Task { [weak self] in
            guard let self else { return }
            var nextIndex = repeatMode == .one ? baseIndex : baseIndex + 1
            if !self.queue.indices.contains(nextIndex), repeatMode == .all {
                nextIndex = 0
            }
            if !self.queue.indices.contains(nextIndex) {
                guard let pick = await self.autoplayCandidate(after: base) else { return }
                guard self.index == baseIndex, !Task.isCancelled else { return }
                self.queue.append(pick)
                nextIndex = self.queue.count - 1
            }
            let item = self.queue[nextIndex]
            guard let url = try? await self.resolve(item, showProgress: false),
                  !Task.isCancelled, self.index == baseIndex, let current = self.currentPlayerItem
            else { return }
            let playerItem = AVPlayerItem(url: url)
            self.avPlayer.insert(playerItem, after: current)
            self.preloaded = (nextIndex, playerItem)
        }
    }

    // MARK: - 自動再生

    /// 自動再生の次の候補(設定がオフなら nil)。投稿者の他の動画・おすすめから、まだ見ていないものを選ぶ。
    private func autoplayCandidate(after item: PlayItem, forceRelated: Bool = false) async -> PlayItem? {
        var mode = AutoplayMode(rawValue: UserDefaults.standard.string(forKey: "autoplayMode") ?? "")
            ?? .related
        if forceRelated, mode == .off { mode = .related }
        guard mode != .off, let videoId = item.videoId else { return nil }
        var candidates: [SearchItem] = []
        if mode == .channel, let channelId = item.channelId {
            let site = videoId.split(separator: ":").first.map(String.init) ?? ""
            candidates = (try? await api.channel("\(site):\(channelId)", page: 1).items) ?? []
        }
        if candidates.isEmpty {  // 投稿者が分からない時もおすすめで続ける
            candidates = (try? await api.related(videoId)) ?? []
        }
        let played = Set(playedIds).union(queue.compactMap(\.videoId))
        guard let pick = candidates.first(where: { !played.contains($0.id) && $0.isLive != true && !$0.isChannel })
        else { return nil }
        return PlayItem(title: pick.title, mode: item.mode, durationSec: pick.durationSec,
                        source: .stream(id: pick.id), videoId: pick.id, channel: pick.channel,
                        channelId: pick.channelId)
    }

    /// 先の準備が間に合わず最後まで再生してしまった時の自動再生
    private func autoplayAfterEnd() async {
        guard let item = current else { return }
        autoplayMessage = "次の動画を探しています…"
        defer { autoplayMessage = nil }
        guard let pick = await autoplayCandidate(after: item),
              current?.id == item.id, phase == .paused  // 待つ間に別の再生が始まっていたらやめる
        else { return }
        queue.append(pick)
        index = queue.count - 1
        load()
    }

    /// オーディオセッションを開始する。失敗しても再生自体は止めない。
    private func activateAudioSession(for mode: Mode) async {
        let session = AVAudioSession.sharedInstance()
        if longFormActive { return }
        // 長時間再生の音声として開始すると、アプリを閉じても鳴り続けられる(出力はBluetoothイヤホン)。
        // 開始前は出力先が決まっておらずイヤホンの有無を判定できないため、動画でも試す
        // (イヤホンが無ければ出力先を選ぶ画面が出て、閉じるとスピーカーで再生する)。
        #if !os(watchOS)
        // iPhone: 普通の再生用セッションで、閉じても音は鳴り続けられる(UIBackgroundModes: audio)
        do {
            try session.setCategory(.playback, mode: .moviePlayback)
            try session.setActive(true)
            longFormActive = true
        } catch {
            print("[audio] activate failed: \(error)")
        }
        return
        #else
        let wantsBackground = UserDefaults.standard.object(forKey: "backgroundPlayback") as? Bool ?? true
        if mode == .audio || wantsBackground {
            do {
                try session.setCategory(.playback, mode: .default, policy: .longFormAudio)
                let activated = try await session.activate(options: [])
                DebugLog.shared.add("longForm activate=\(activated) mode=\(mode.rawValue)")
                if activated {
                    longFormActive = true
                    return
                }
            } catch {
                DebugLog.shared.add("longForm activate error: \(error.localizedDescription)")
            }
        }
        longFormActive = false
        // 動画、またはイヤホンが無い時は本体スピーカー向けで開始する(画面を閉じると止まる)
        do {
            try session.setCategory(.playback, mode: .moviePlayback, policy: .default)
            try session.setActive(true)
        } catch {
            print("[audio] default activate failed: \(error)")
        }
        #endif
    }

    // MARK: - 予期しない一時停止

    /// 電話などの割り込み中(この間は再開しない)
    private var interrupted = false

    /// こちらは再生中のつもりなのに止まった時(画面オフ・アプリを閉じた等でwatchOSに止められた)に再開する。
    /// 自分で止める時は先に phase を .paused にしているので、ここには来ない。
    private func handleRateChange() {
        DebugLog.shared.add("rate=\(avPlayer.rate) phase=\(phase) active=\(sceneActive) longForm=\(longFormActive) status=\(avPlayer.timeControlStatus.rawValue)")
        #if !os(watchOS)
        return  // iPhoneは勝手に止められないので、止まったのは利用者かイヤホンを外した時。再開しない
        #endif
        // 文字盤に戻ると、watchOSは動画の再生を一度止める(▶を押せば続きが流れる)。
        // こちらは再生中のつもりなのに、画面から離れた時に止められたら、自分で再生し直す。
        guard avPlayer.rate == 0, phase == .playing, !sceneActive, !interrupted, longFormActive,
              let item = avPlayer.currentItem, item === currentPlayerItem else { return }
        if item.duration.isNumeric,
           item.currentTime() >= item.duration - CMTime(seconds: 0.5, preferredTimescale: 600) {
            return  // 最後まで再生して止まった時は終わりの処理に任せる
        }
        let now = Date()
        resumeAttempts = resumeAttempts.filter { now.timeIntervalSince($0) < 20 }
        guard resumeAttempts.count < 3 else { return }  // watchOSと取り合いにならないよう、少しだけ
        resumeAttempts.append(now)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            guard self.phase == .playing, self.avPlayer.rate == 0 else { return }
            DebugLog.shared.add("auto resume in background")
            self.avPlayer.play()
        }
    }

    private var resumeAttempts: [Date] = []

    /// 動画と音声のみを切り替える(同じ位置から続ける)
    func setMode(_ mode: Mode) {
        guard let item = current, item.mode != mode else { return }
        queue[index] = item.with(mode: mode)
        if phase == .playing || phase == .paused {
            switchCurrentMode()
        } else {
            load()
        }
    }

    // MARK: - アプリを閉じた時・開いた時

    /// 動画の音声版のURLを先に取っておく。閉じた時に取りに行くと、数秒かかる間に
    /// watchOSにアプリを眠らされて、切り替えが終わらず止まってしまうため。
    private func prefetchBackgroundAudio() {
        backgroundAudioTask?.cancel()
        guard let item = current, item.mode == .video, case .stream(let id) = item.source else { return }
        if backgroundAudio?.itemId == item.id { return }
        backgroundAudioTask = Task { [weak self] in
            guard let self else { return }
            for _ in 0..<30 {  // サーバーで準備が要る時は少し待つ
                guard !Task.isCancelled, self.current?.id == item.id else { return }
                switch try? await self.api.streamState(id, mode: .audio) {
                case .ready(let url):
                    self.backgroundAudio = (item.id, url)
                    return
                case .preparing(_, let retryAfter):
                    try? await Task.sleep(for: .seconds(retryAfter))
                case nil:
                    return
                }
            }
        }
    }

    /// アプリを閉じた: 動画は同じ位置から音声だけに切り替えて鳴らし続ける(イヤホン時のみ)
    func enterBackground() {
        DebugLog.shared.add("enterBackground phase=\(phase) mode=\(current?.mode.rawValue ?? "-") longForm=\(longFormActive) audioReady=\(backgroundAudio?.itemId == current?.id)")
        guard !inBackground, longFormActive, phase == .playing, let item = current, item.mode == .video
        else { return }
        inBackground = true
        if let audio = backgroundAudio, audio.itemId == item.id {
            // 音声版のURLは取ってあるので、通信を待たずにその場で切り替える
            switchNow(to: audio.url)
            return
        }
        // 間に合わなかった時: 今のファイルの映像だけ止めて音を鳴らし続けつつ、音声版を取りに行く
        currentPlayerItem?.tracks.forEach { track in
            if track.assetTrack?.mediaType == .video { track.isEnabled = false }
        }
        avPlayer.play()
        switchCurrentMode()
    }

    /// 取ってあるURLへ、同じ位置からすぐ切り替える(通信の待ちなし)
    private func switchNow(to url: URL) {
        DebugLog.shared.add("switchNow to audio at \(Int(elapsed))s")
        prepareTask?.cancel()
        if let old = preloaded {
            avPlayer.remove(old.item)
            preloaded = nil
        }
        let position = elapsed
        let playerItem = AVPlayerItem(url: url)
        avPlayer.removeAllItems()
        avPlayer.insert(playerItem, after: nil)
        currentPlayerItem = playerItem
        avPlayer.seek(to: CMTime(seconds: position, preferredTimescale: 600)) { _ in }
        avPlayer.play()
        prepareNext()
    }

    /// アプリを開いた: 音声に切り替えていた動画を、同じ位置から映像付きに戻す
    func enterForeground() {
        DebugLog.shared.add("enterForeground inBg=\(inBackground) phase=\(phase)")
        DebugLog.shared.flush()
        guard inBackground else { return }
        inBackground = false
        if current?.mode == .video, phase == .playing || phase == .paused {
            switchCurrentMode()
        } else {
            prepareNext()
        }
    }

    /// 再生中の1本を、今の形式(effectiveMode)で同じ位置から取り直す
    private func switchCurrentMode() {
        guard let item = current else { return }
        // 読み込み中なら取り消さない(今の形式 effectiveMode で読み込みが続く)
        guard phase == .playing || phase == .paused, currentPlayerItem != nil else { return }
        let position = elapsed
        let wasPlaying = phase == .playing
        prepareTask?.cancel()
        preloaded = nil
        loadTask?.cancel()
        let token = UUID()
        loadToken = token
        loadTask = Task { [weak self] in
            guard let self, let url = try? await self.resolve(item, showProgress: false),
                  !Task.isCancelled, self.loadToken == token, self.current?.id == item.id else { return }
            let playerItem = AVPlayerItem(url: url)
            self.avPlayer.removeAllItems()
            self.avPlayer.insert(playerItem, after: nil)
            self.currentPlayerItem = playerItem
            self.avPlayer.seek(to: CMTime(seconds: position, preferredTimescale: 600)) { _ in }
            if wasPlaying { self.avPlayer.play() }
            self.prepareNext()
        }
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


/// 再生リストごとの「前回最後に再生した動画」(Watch内に保存)
enum LastPlayed {
    struct Entry: Codable, Sendable {
        let videoId: String
        let title: String
    }

    private static let key = "lastPlayedInLists"

    private static func all() -> [String: Entry] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let map = try? JSONDecoder().decode([String: Entry].self, from: data) else { return [:] }
        return map
    }

    static func get(_ list: String) -> Entry? { all()[list] }

    static func save(_ list: String, videoId: String, title: String) {
        var map = all()
        map[list] = Entry(videoId: videoId, title: title)
        if map.count > 300 { map = Dictionary(uniqueKeysWithValues: Array(map).suffix(300)) }
        if let data = try? JSONEncoder().encode(map) { UserDefaults.standard.set(data, forKey: key) }
    }
}
