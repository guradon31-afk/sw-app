import Foundation

/// Watch本体に保存した動画・音声(圏外でも再生できる)。
struct DownloadedItem: Codable, Hashable, Identifiable, Sendable {
    let id: String          // "<サイト>:<動画ID>:<モード>"
    let videoId: String
    let mode: Mode
    let title: String
    let durationSec: Int?
    let filename: String
    let sizeBytes: Int
    let savedAt: Date
}

/// Watchへの保存の管理。サーバーのライブラリに保存(ジョブ完了を待つ)→ファイルをダウンロード。
@MainActor
final class Downloads: ObservableObject {
    static let shared = Downloads()

    @Published private(set) var items: [DownloadedItem] = []
    /// 保存中のもの: キー → 進捗(0〜1)。サーバー側の準備が前半、ダウンロードが後半。
    @Published private(set) var active: [String: Double] = [:]
    @Published var lastError: String?

    private let api = APIClient.shared
    private let dir: URL
    private let indexURL: URL

    private init() {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let appDir = base.appendingPathComponent("downloads", isDirectory: true)
        // 一覧(index.json)はアプリの中に置く
        indexURL = appDir.appendingPathComponent("index.json")
        try? fm.createDirectory(at: appDir, withIntermediateDirectories: true)
        #if os(iOS)
        // iPhone: 動画そのものは「書類」に置き、ファイルアプリ(このiPhone内 → アプリ名)から見えるようにする
        dir = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        #else
        dir = appDir
        #endif
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: indexURL),
           let saved = try? JSONDecoder().decode([DownloadedItem].self, from: data) {
            #if os(iOS)
            items = saved.compactMap { Self.migrate($0, from: appDir, to: dir) }
            persist()
            #else
            items = saved.filter { fm.fileExists(atPath: dir.appendingPathComponent($0.filename).path) }
            #endif
        }
    }

    #if os(iOS)
    /// 以前のアプリ内の保存場所から「書類」へ、タイトルの付いた名前で移す。ファイルが無ければ一覧から外す。
    private static func migrate(_ item: DownloadedItem, from old: URL, to dir: URL) -> DownloadedItem? {
        let fm = FileManager.default
        if fm.fileExists(atPath: dir.appendingPathComponent(item.filename).path) { return item }
        let src = old.appendingPathComponent(item.filename)
        guard fm.fileExists(atPath: src.path) else { return nil }
        let name = uniqueFilename(title: item.title, ext: src.pathExtension, in: dir)
        guard (try? fm.moveItem(at: src, to: dir.appendingPathComponent(name))) != nil else { return nil }
        return DownloadedItem(id: item.id, videoId: item.videoId, mode: item.mode, title: item.title,
                              durationSec: item.durationSec, filename: name, sizeBytes: item.sizeBytes,
                              savedAt: item.savedAt)
    }
    #endif

    /// タイトルからファイル名を作る(使えない文字を置き換え、同じ名前があれば番号を付ける)
    private static func uniqueFilename(title: String, ext: String, in dir: URL) -> String {
        var stem = title.replacingOccurrences(of: "/", with: "／")
            .replacingOccurrences(of: ":", with: "：")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if stem.hasPrefix(".") { stem = "_" + stem }
        if stem.isEmpty { stem = "動画" }
        stem = String(stem.prefix(80))
        var name = "\(stem).\(ext)"
        var n = 2
        while FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path) {
            name = "\(stem) (\(n)).\(ext)"
            n += 1
        }
        return name
    }

    static func key(_ videoId: String, _ mode: Mode) -> String { "\(videoId):\(mode.rawValue)" }

    func item(_ videoId: String, _ mode: Mode) -> DownloadedItem? {
        items.first { $0.id == Self.key(videoId, mode) }
    }

    func fileURL(_ item: DownloadedItem) -> URL { dir.appendingPathComponent(item.filename) }

    var totalBytes: Int { items.reduce(0) { $0 + $1.sizeBytes } }

    func download(videoId: String, mode: Mode, title: String, durationSec: Int?) {
        let key = Self.key(videoId, mode)
        guard active[key] == nil, item(videoId, mode) == nil else { return }
        active[key] = 0
        lastError = nil
        Task { await perform(videoId: videoId, mode: mode, title: title, durationSec: durationSec) }
    }

    private func perform(videoId: String, mode: Mode, title: String, durationSec: Int?) async {
        let key = Self.key(videoId, mode)
        do {
            let libraryItem = try await saveOnServer(videoId: videoId, mode: mode, key: key)
            try await fetch(libraryItem, key: key, title: title, durationSec: durationSec)
            if mode == .audio { WaveformStore.shared.prefetch(videoId) }  // オフラインでも波形を出せるように
        } catch {
            lastError = "\(title): \(error.localizedDescription)"
        }
        active[key] = nil
    }

    // MARK: - まとめて保存(再生リストなど)

    private struct Pending: Sendable {
        let videoId: String
        let mode: Mode
        let title: String
        let durationSec: Int?
    }

    private var pendingQueue: [Pending] = []
    private var queueWorker: Task<Void, Never>?
    /// まとめて保存の待ち件数
    @Published private(set) var queuedCount = 0

    /// まとめて保存する。サーバーと時計に負担をかけないよう、1本ずつ順番に処理する。
    /// 保存済み・保存中のものは飛ばす。
    func downloadAll(_ videos: [(videoId: String, title: String, durationSec: Int?)], mode: Mode) {
        for v in videos {
            let key = Self.key(v.videoId, mode)
            if item(v.videoId, mode) != nil || active[key] != nil
                || pendingQueue.contains(where: { $0.videoId == v.videoId && $0.mode == mode }) { continue }
            pendingQueue.append(Pending(videoId: v.videoId, mode: mode, title: v.title, durationSec: v.durationSec))
        }
        queuedCount = pendingQueue.count
        guard queueWorker == nil else { return }
        queueWorker = Task {
            while !pendingQueue.isEmpty {
                let next = pendingQueue.removeFirst()
                queuedCount = pendingQueue.count
                let key = Self.key(next.videoId, next.mode)
                guard item(next.videoId, next.mode) == nil, active[key] == nil else { continue }
                active[key] = 0
                await perform(videoId: next.videoId, mode: next.mode, title: next.title, durationSec: next.durationSec)
            }
            queuedCount = 0
            queueWorker = nil
        }
    }

    /// まとめて保存の待ちを取り消す(保存中の1本はそのまま終わらせる)
    func cancelQueue() {
        pendingQueue.removeAll()
        queuedCount = 0
    }

    /// サーバーのライブラリに保存して、その項目を返す(保存済みならすぐ返る)。
    private func saveOnServer(videoId: String, mode: Mode, key: String) async throws -> LibraryItem {
        let jobId = try await api.save(videoId, mode: mode)
        while true {
            let job = try await api.job(jobId)
            switch job.status {
            case "done":
                guard let itemId = job.libraryItemId,
                      let found = try await api.library().first(where: { $0.itemId == itemId }) else {
                    throw APIClient.APIError.server("保存した項目が見つかりません")
                }
                return found
            case "failed":
                throw APIClient.APIError.server(job.error ?? "サーバーでの保存に失敗しました")
            default:
                active[key] = job.progress * 0.5
                try await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func fetch(_ libraryItem: LibraryItem, key: String, title: String, durationSec: Int?) async throws {
        let url = try await api.mediaURL(libraryItem.fileUrl)
        let progress = ProgressRelay { [weak self] fraction in
            Task { @MainActor in self?.active[key] = 0.5 + fraction * 0.5 }
        }
        let (tmp, response) = try await URLSession.shared.download(from: url, delegate: progress)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw APIClient.APIError.badStatus((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        let ext = libraryItem.mode == .audio ? "m4a" : "mp4"
        #if os(iOS)
        let filename = Self.uniqueFilename(title: title, ext: ext, in: dir)  // ファイルアプリで分かる名前
        #else
        let filename = "\(UUID().uuidString).\(ext)"
        #endif
        let dest = dir.appendingPathComponent(filename)
        try FileManager.default.moveItem(at: tmp, to: dest)
        let size = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? Int) ?? libraryItem.sizeBytes
        items.insert(DownloadedItem(id: key, videoId: libraryItem.id, mode: libraryItem.mode, title: title,
                                    durationSec: durationSec ?? libraryItem.durationSec,
                                    filename: filename, sizeBytes: size, savedAt: Date()), at: 0)
        persist()
    }

    func delete(_ item: DownloadedItem) {
        try? FileManager.default.removeItem(at: fileURL(item))
        items.removeAll { $0.id == item.id }
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: indexURL, options: .atomic)
        }
    }
}

/// ダウンロードの進捗をクロージャで受け取るための URLSessionTaskDelegate。
private final class ProgressRelay: NSObject, URLSessionDownloadDelegate, Sendable {
    let onProgress: @Sendable (Double) -> Void

    init(_ onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}
