import AVFoundation
import Foundation

/// 診断ログ。再生の状態の変化を時刻付きで溜め、サーバー(/v1/client-log)へまとめて送る。
/// バックグラウンドでは送れないことがあるので、アプリに戻った時にも送り直す。
@MainActor
final class DebugLog {
    static let shared = DebugLog()
    private var pending: [String] = []
    private var flushing = false
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    func add(_ message: String) {
        let route = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType.rawValue).joined(separator: ",")
        pending.append("\(formatter.string(from: Date())) \(message) [route=\(route)]")
        if pending.count > 300 { pending.removeFirst(pending.count - 300) }
        flush()
    }

    func flush() {
        guard !flushing, !pending.isEmpty else { return }
        flushing = true
        let lines = pending
        Task {
            let ok = await APIClient.shared.sendLog(lines)
            if ok { pending.removeFirst(min(lines.count, pending.count)) }
            flushing = false
        }
    }
}
