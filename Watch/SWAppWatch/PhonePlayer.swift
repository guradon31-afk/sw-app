#if os(iOS)
import AVKit
import SwiftUI

/// iPhone用の映像表示。小窓再生(ピクチャ・イン・ピクチャ)ができる。
/// ホームに戻ると自動で小窓になり、再生画面の小窓ボタンからも小窓にできる。
///
/// AVPlayerViewController は1つだけ作って使い回す。再生画面を閉じて(戻って)も小窓の再生が
/// 続くように、画面が消えてもコントローラーを手放さない(手放すと小窓も消える)。
@MainActor
final class PiPHost: NSObject, AVPlayerViewControllerDelegate {
    static let shared = PiPHost()

    private(set) lazy var controller: AVPlayerViewController = {
        let vc = AVPlayerViewController()
        vc.player = Player.shared.avPlayer
        vc.allowsPictureInPicturePlayback = true
        vc.canStartPictureInPictureAutomaticallyFromInline = true
        vc.updatesNowPlayingInfoCenter = false  // Now Playing は Player 側で出している
        vc.delegate = self
        return vc
    }()

    /// 小窓を閉じて元に戻す時に、再生画面を開く
    var onRestore: (() -> Void)?

    nonisolated func playerViewControllerDidStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
        Task { @MainActor in Player.shared.pipActive = true }
    }

    nonisolated func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
        Task { @MainActor in Player.shared.pipActive = false }
    }

    nonisolated func playerViewController(
        _ playerViewController: AVPlayerViewController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        // 呼ばれるのはメインスレッド。完了の知らせはその場で返す
        MainActor.assumeIsolated { self.onRestore?() }
        completionHandler(true)
    }
}

/// 再生画面に置く映像。中身は PiPHost の使い回しのコントローラー。
struct PiPVideoView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = PiPHost.shared.controller
        vc.player = Player.shared.avPlayer
        return vc
    }

    func updateUIViewController(_ vc: AVPlayerViewController, context: Context) {}

    static func dismantleUIViewController(_ vc: AVPlayerViewController, coordinator: ()) {
        // 小窓で再生中なら、そのまま続ける(コントローラーは PiPHost が持ち続ける)
    }
}

/// 映像だけを映す小さな表示(ミニプレイヤー用)。再生画面のコントローラーとは別に、
/// 同じ AVPlayer に映像の層をもう1枚つなぐ(1つの AVPlayer は複数の層に映せる)。
struct PlayerLayerView: UIViewRepresentable {
    final class LayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> LayerView {
        let view = LayerView()
        view.backgroundColor = .black
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = Player.shared.avPlayer
        return view
    }

    func updateUIView(_ view: LayerView, context: Context) {}

    static func dismantleUIView(_ view: LayerView, coordinator: ()) {
        view.playerLayer.player = nil
    }
}

/// 再生画面以外で下に出す、小さな再生バー(タップで再生画面へ)。動画なら映像も小さく映す。
struct MiniPlayerBar: View {
    @EnvironmentObject private var player: Player
    @EnvironmentObject private var router: Router

    var body: some View {
        if let item = player.current {
            HStack(spacing: 12) {
                if item.mode == .video, !player.pipActive,
                   player.phase == .playing || player.phase == .paused {
                    PlayerLayerView()
                        .frame(width: 112, height: 63)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                } else {
                    Image(systemName: item.mode == .video ? (player.pipActive ? "pip" : "play.rectangle") : "waveform")
                        .foregroundStyle(.secondary)
                }
                Text(item.title).font(.subheadline).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button { player.togglePlayPause() } label: {
                    Image(systemName: player.phase == .playing ? "pause.fill" : "play.fill")
                        .font(.title3).frame(width: 40, height: 40)
                }
                Button { player.next() } label: {
                    Image(systemName: "forward.end.fill").frame(width: 36, height: 40)
                }
                .disabled(!player.canGoNext)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .padding(.horizontal, 8)
            .contentShape(Rectangle())
            .onTapGesture { router.go(.nowPlaying) }
        }
    }
}
#endif
