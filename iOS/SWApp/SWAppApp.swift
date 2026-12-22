import SwiftUI

/// iPhone版。画面・再生・保存の仕組みはWatch版と同じコード(Watch/SWAppWatch)を使う。
/// ライブラリ・プレイリスト・お気に入り・履歴はサーバーにあるので、Watchと自動で共有される。
@main
struct SWAppApp: App {
    @StateObject private var player = Player.shared
    @StateObject private var downloads = Downloads.shared
    @StateObject private var router = Router()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environmentObject(player)
                .environmentObject(downloads)
                .environmentObject(router)
        }
        .onChange(of: scenePhase) { _, phase in
            player.sceneActive = phase == .active
            DebugLog.shared.add("scenePhase=\(phase)")
            // 閉じたら動画は音声だけに切り替えて鳴らし続け、開いたら映像に戻す
            switch phase {
            case .background:
                // 動画を見ていた時は自動で小窓になる。小窓にならなかった時だけ音声に切り替える
                Task {
                    try? await Task.sleep(for: .seconds(1))
                    if !player.pipActive { player.enterBackground() }
                }
            case .active: player.enterForeground()
            default: break
            }
        }
    }
}
