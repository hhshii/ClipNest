import AVKit
import ClipNestCore
import SwiftUI
import UIKit

struct MediaPreviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    let target: MediaPreviewTarget
    let onCopyImage: () -> Void

    @State private var zoomScale: CGFloat = 1.0
    @State private var committedScale: CGFloat = 1.0

    var body: some View {
        NavigationStack {
            ZStack {
                Color(.systemBackground)
                    .ignoresSafeArea()

                if target.item.kind == .video {
                    VideoPlayer(player: AVPlayer(url: target.fileURL))
                        .ignoresSafeArea(edges: .bottom)
                } else if let data = try? Data(contentsOf: target.fileURL),
                          let uiImage = UIImage(data: data) {
                    GeometryReader { proxy in
                        ScrollView([.horizontal, .vertical], showsIndicators: false) {
                            Image(uiImage: uiImage)
                                .resizable()
                                .scaledToFit()
                                .frame(
                                    width: max(proxy.size.width, proxy.size.width * zoomScale),
                                    height: max(proxy.size.height, proxy.size.height * zoomScale)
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
                                        if zoomScale > 1.1 {
                                            zoomScale = 1.0
                                            committedScale = 1.0
                                        } else {
                                            zoomScale = 2.2
                                            committedScale = 2.2
                                        }
                                    }
                                }
                        }
                    }
                } else {
                    ContentUnavailableView(
                        "无法预览该媒体",
                        systemImage: "exclamationmark.triangle",
                        description: Text("媒体文件可能尚未下载完成或已过期。")
                    )
                }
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
                    ShareLink(item: target.fileURL) {
                        Label("分享", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
    }
}
