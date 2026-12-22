import SwiftUI

/// サムネイル。サーバーの /v1/thumb は認証が要るので、AsyncImageではなく自前で取る。
@MainActor
final class ThumbnailCache {
    static let shared = ThumbnailCache()
    private let cache = NSCache<NSString, UIImage>()

    func image(_ path: String) async -> UIImage? {
        if let hit = cache.object(forKey: path as NSString) { return hit }
        guard let data = try? await APIClient.shared.thumbnail(path), let image = UIImage(data: data) else {
            return nil
        }
        cache.setObject(image, forKey: path as NSString)
        return image
    }
}

struct Thumbnail: View {
    let path: String
    #if os(watchOS)
    var height: CGFloat = 44
    #else
    var height: CGFloat = 64
    #endif
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6).fill(.gray.opacity(0.25))
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            }
        }
        .frame(width: height * 16 / 9, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .task(id: path) { image = await ThumbnailCache.shared.image(path) }
    }
}

/// 一覧の1行(サムネイル・タイトル・補足)
struct ItemRow: View {
    let title: String
    var subtitle: String = ""
    var thumbnail: String?
    var icon: String?

    var body: some View {
        HStack(spacing: 8) {
            if let thumbnail {
                Thumbnail(path: thumbnail)
            } else if let icon {
                Image(systemName: icon).frame(width: 28)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body).lineLimit(3)
                if !subtitle.isEmpty {
                    Text(subtitle).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }
    }
}

/// 読み込み中・エラー・空を出し分ける
struct LoadState<Content: View>: View {
    let loading: Bool
    let error: String?
    let isEmpty: Bool
    var emptyText = "ありません"
    var retry: (() -> Void)?
    @ViewBuilder let content: () -> Content

    var body: some View {
        if loading && isEmpty {
            ProgressView()
        } else if let error, isEmpty {
            VStack(spacing: 8) {
                Text(error).font(.footnote).multilineTextAlignment(.center)
                if let retry { Button("再読み込み", action: retry) }
            }
        } else if isEmpty {
            Text(emptyText).font(.footnote).foregroundStyle(.secondary)
        } else {
            content()
        }
    }
}

func joined(_ parts: String?...) -> String {
    parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
}


/// 押すとすぐ動画で再生を始める行(Watchに保存済みならそれを使う)
struct PlayVideoRow: View {
    let item: SearchItem
    var subtitle: String = ""

    @EnvironmentObject private var player: Player
    @EnvironmentObject private var downloads: Downloads
    @EnvironmentObject private var router: Router

    var body: some View {
        Button(action: start) {
            ItemRow(title: item.title, subtitle: subtitle, thumbnail: item.thumbnailUrl)
        }
    }

    private func start() {
        let source: PlayItem.Source = downloads.item(item.id, .video).map { .local(downloads.fileURL($0)) }
            ?? .stream(id: item.id)
        player.play([PlayItem(title: item.title, mode: .video, durationSec: item.durationSec, source: source,
                              videoId: item.id, channel: item.channel, channelId: item.channelId)])
        router.go(.nowPlaying)
    }
}
