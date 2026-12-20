import SwiftUI

/// 音声の波形(0〜1の山)をサーバーから取って覚えておく。
/// 一度取った波形は端末にも保存するので、保存済みの音声ならオフラインでも出せる。
@MainActor
final class WaveformStore: ObservableObject {
    static let shared = WaveformStore()
    static let bins = 120

    @Published private(set) var peaks: [String: [Double]] = [:]
    private var loading: Set<String> = []
    private var failedAt: [String: Date] = [:]

    private struct Stored: Codable { let peaks: [Double] }

    private static var dir: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("waveform", isDirectory: true)
    }

    private static func file(_ id: String) -> URL {
        dir.appendingPathComponent(id.replacingOccurrences(of: ":", with: "_") + ".json")
    }

    /// 波形を返す。まだ無ければ取りに行き、取れたら peaks が更新される。
    func peaks(for id: String) -> [Double]? {
        if let hit = peaks[id] { return hit }
        if let data = try? Data(contentsOf: Self.file(id)),
           let stored = try? JSONDecoder().decode(Stored.self, from: data) {
            // 画面の描画中に @Published を書き換えないよう、覚えるのは後回しにする
            Task { self.peaks[id] = stored.peaks }
            return stored.peaks
        }
        load(id)
        return nil
    }

    /// 保存(ダウンロード)した時に先に取っておく
    func prefetch(_ id: String) {
        _ = peaks(for: id)
    }

    private func load(_ id: String) {
        guard !loading.contains(id) else { return }
        // 失敗した直後は何度も頼まない(サーバー側で作っている途中のこともある)
        if let at = failedAt[id], Date().timeIntervalSince(at) < 15 { return }
        loading.insert(id)
        Task {
            defer { loading.remove(id) }
            do {
                let result = try await APIClient.shared.waveform(id, bins: Self.bins)
                guard !result.isEmpty else { return }
                peaks[id] = result
                try? FileManager.default.createDirectory(at: Self.dir, withIntermediateDirectories: true)
                if let data = try? JSONEncoder().encode(Stored(peaks: result)) {
                    try? data.write(to: Self.file(id))
                }
            } catch {
                failedAt[id] = Date()
            }
        }
    }
}

/// 波形を出し、タッチ(なぞる)した位置へシークするバー。波形が無い間は平らな線で同じ操作ができる。
struct WaveformSeekBar: View {
    let peaks: [Double]?
    let elapsed: Double
    let duration: Double
    let onSeek: (Double) -> Void
    /// なぞっている間の位置(0〜1)。離した時にシークする。
    @State private var scrub: Double?

    private var fraction: Double {
        if let scrub { return scrub }
        return duration > 0 ? min(max(elapsed / duration, 0), 1) : 0
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .top) {
                Canvas { ctx, size in
                    draw(ctx, size)
                }
                if let scrub {
                    Text(formatTime(scrub * duration))
                        .font(.footnote.monospacedDigit().bold())
                        .padding(.horizontal, 6)
                        .background(.black.opacity(0.7), in: Capsule())
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard duration > 0, geo.size.width > 0 else { return }
                        scrub = min(max(value.location.x / geo.size.width, 0), 1)
                    }
                    .onEnded { _ in
                        if let scrub, duration > 0 { onSeek(scrub * duration) }
                        scrub = nil
                    }
            )
        }
    }

    private func draw(_ ctx: GraphicsContext, _ size: CGSize) {
        let mid = size.height / 2
        let playedX = size.width * fraction
        let bars = peaks ?? []
        if bars.isEmpty {
            // 波形がまだ無い: 線だけ
            var line = Path()
            line.addRect(CGRect(x: 0, y: mid - 1.5, width: size.width, height: 3))
            ctx.fill(line, with: .color(.gray.opacity(0.5)))
            var played = Path()
            played.addRect(CGRect(x: 0, y: mid - 1.5, width: playedX, height: 3))
            ctx.fill(played, with: .color(.accentColor))
        } else {
            let step = size.width / CGFloat(bars.count)
            let barWidth = max(1, step * 0.7)
            for (i, peak) in bars.enumerated() {
                let h = max(2, CGFloat(peak) * (size.height - 4))
                let x = CGFloat(i) * step
                let rect = CGRect(x: x + (step - barWidth) / 2, y: mid - h / 2, width: barWidth, height: h)
                let color: Color = x + step / 2 <= playedX ? .accentColor : .gray.opacity(0.55)
                ctx.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2), with: .color(color))
            }
        }
        // 再生位置の線
        var head = Path()
        head.addRect(CGRect(x: min(max(playedX - 1, 0), size.width - 2), y: 0, width: 2, height: size.height))
        ctx.fill(head, with: .color(.white))
    }
}

/// 秒を 1:23 / 1:02:03 の形にする
func formatTime(_ seconds: Double) -> String {
    let s = max(0, Int(seconds.isFinite ? seconds : 0))
    let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
}
