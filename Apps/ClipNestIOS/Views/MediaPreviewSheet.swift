import AVKit
import ClipNestCore
import SwiftUI
import UIKit

struct MediaPreviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    let target: MediaPreviewTarget
    let onCopyImage: () -> Void

    var body: some View {
        NavigationStack {
            ZStack {
                Color(.systemBackground)
                    .ignoresSafeArea()

                MediaPreviewContent(fileURL: target.fileURL, isVideo: target.item.kind == .video)
                    .id(target.id)
            }
            .navigationTitle(target.item.mediaFileName ?? (target.item.kind == .video ? "视频预览" : "图片预览"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", systemImage: "xmark") {
                        dismiss()
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if target.item.kind == .image {
                        Button("拷贝", systemImage: "doc.on.doc") {
                            onCopyImage()
                        }
                    }
                    ShareLink(item: target, preview: SharePreview(target.fileURL.lastPathComponent)) {
                        Label("分享", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
    }
}

private struct MediaPreviewContent: View {
    let fileURL: URL
    let isVideo: Bool

    private enum Preview {
        case loading, unavailable
        case image(UIImage)
        case video(AVPlayer)
    }

    @State private var preview = Preview.loading

    var body: some View {
        Group {
            switch preview {
            case .loading:
                ProgressView()
            case .unavailable:
                ContentUnavailableView(
                    "无法预览该媒体",
                    systemImage: "exclamationmark.triangle",
                    description: Text("媒体文件可能尚未下载完成或已过期。")
                )
            case .image(let image):
                ZoomablePreviewImage(image: image)
            case .video(let player):
                VideoPlayer(player: player)
                    .ignoresSafeArea(edges: .bottom)
                    .onDisappear { player.pause() }
            }
        }
        .task { await loadPreview() }
    }

    private func loadPreview() async {
        guard case .loading = preview, !Task.isCancelled else { return }
        if isVideo {
            preview = .video(AVPlayer(url: fileURL))
            return
        }

        let imageTask = Task.detached(priority: .userInitiated) { [fileURL] () -> UIImage? in
            guard !Task.isCancelled,
                  let data = try? Data(contentsOf: fileURL),
                  !Task.isCancelled,
                  let image = UIImage(data: data) else { return nil }
            return image.preparingForDisplay() ?? image
        }
        let image = await withTaskCancellationHandler {
            await imageTask.value
        } onCancel: {
            imageTask.cancel()
        }
        guard !Task.isCancelled else { return }
        preview = image.map(Preview.image) ?? .unavailable
    }
}

private struct ZoomablePreviewImage: View {
    let image: UIImage

    @State private var zoomScale: CGFloat = 1.0
    @State private var committedScale: CGFloat = 1.0

    var body: some View {
        GeometryReader { proxy in
            ScrollView([.horizontal, .vertical], showsIndicators: false) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(
                        width: proxy.size.width * zoomScale,
                        height: proxy.size.height * zoomScale
                    )
                    .gesture(
                        MagnifyGesture()
                            .onChanged { value in
                                zoomScale = min(max(committedScale * value.magnification, 1.0), 4.0)
                            }
                            .onEnded { _ in
                                committedScale = zoomScale
                            }
                    )
                    .onTapGesture(count: 2) {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) {
                            zoomScale = zoomScale > 1.1 ? 1.0 : 2.2
                            committedScale = zoomScale
                        }
                    }
            }
        }
    }
}
