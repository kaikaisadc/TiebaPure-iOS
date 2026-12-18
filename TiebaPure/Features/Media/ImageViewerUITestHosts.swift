import SwiftUI
import UIKit

#if DEBUG
struct ImageViewerUITestHost: View {
    private static let sourceIdentity = "image-viewer-ui-test-source"
    @StateObject private var previewSource = ImagePreviewSourceAnchor(
        sourceIdentity: Self.sourceIdentity
    )
    @State private var didPresent = false

    private var fixtureImage: ImageContent {
        let usesLowResolutionPreview = ProcessInfo.processInfo.arguments.contains(
            "UITEST_IMAGE_VIEWER_LOW_RESOLUTION_PREVIEW"
        )
        return ImageContent(
            thumbnailURL: URL(string: usesLowResolutionPreview
                ? "https://fixture-success.invalid/viewer-lowres-thumbnail.png"
                : "https://fixture-success.invalid/viewer-thumbnail.png"),
            originalURL: URL(string: "https://fixture-success.invalid/viewer-original.png"),
            width: 120,
            height: 480,
            showOriginalButton: true
        )
    }
    private let secondFixtureImage = ImageContent(
        thumbnailURL: URL(string: "https://fixture-success.invalid/viewer-second-thumbnail.png"),
        originalURL: URL(string: "https://fixture-success.invalid/viewer-second-original.png"),
        width: 480,
        height: 240,
        showOriginalButton: true
    )

    private static let croppedThumbnailFixture: UIImage = {
        let size = CGSize(width: 240, height: 240)
        return UIGraphicsImageRenderer(size: size).image { context in
            let bounds = CGRect(origin: .zero, size: size)
            context.cgContext.setFillColor(UIColor.systemOrange.cgColor)
            context.cgContext.fill(bounds)
            context.cgContext.setFillColor(UIColor.systemPink.cgColor)
            context.cgContext.fill(CGRect(
                x: size.width * 0.58,
                y: 0,
                width: size.width * 0.42,
                height: size.height
            ))
            context.cgContext.setFillColor(UIColor.white.cgColor)
            context.cgContext.fillEllipse(in: CGRect(x: 20, y: 20, width: 64, height: 64))
            context.cgContext.setFillColor(UIColor.black.cgColor)
            context.cgContext.fill(CGRect(x: 24, y: 172, width: 192, height: 32))
        }
    }()

    private static let regularThumbnailFixture: UIImage = {
        let size = CGSize(width: 120, height: 480)
        return UIGraphicsImageRenderer(size: size).image { context in
            let bounds = CGRect(origin: .zero, size: size)
            context.cgContext.setFillColor(UIColor.systemBlue.cgColor)
            context.cgContext.fill(bounds)
            context.cgContext.setFillColor(UIColor.systemTeal.cgColor)
            context.cgContext.fill(CGRect(
                x: 0,
                y: size.height * 0.58,
                width: size.width,
                height: size.height * 0.42
            ))
            context.cgContext.setFillColor(UIColor.white.cgColor)
            context.cgContext.fillEllipse(in: CGRect(x: 24, y: 36, width: 72, height: 72))
        }
    }()

    private var usesCroppedThumbnailFixture: Bool {
        ProcessInfo.processInfo.arguments.contains("UITEST_IMAGE_VIEWER_CROPPED_THUMBNAIL")
    }

    private var fixtureImages: [ImageContent] {
        if ProcessInfo.processInfo.arguments.contains("UITEST_IMAGE_VIEWER_MULTIPLE") {
            return [fixtureImage, secondFixtureImage]
        }
        return [fixtureImage]
    }

    var body: some View {
        VStack(spacing: TiebaPureTheme.Spacing.md) {
            Text("图片来源页")
                .accessibilityIdentifier("image-viewer-source")

            Button(action: presentPreview) {
                sourceThumbnail
                .frame(width: 96, height: 180)
                .contentShape(Rectangle())
                .clipShape(RoundedRectangle(
                    cornerRadius: TiebaPureTheme.Radius.media,
                    style: .continuous
                ))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("image-viewer-source-image")
            .accessibilityLabel("查看测试图片")
        }
        .task {
            guard didPresent == false else { return }
            for _ in 0..<50 {
                if previewSource.frameInWindow != nil, previewSource.image != nil {
                    didPresent = true
                    presentPreview()
                    return
                }
                do {
                    try await Task.sleep(nanoseconds: 20_000_000)
                } catch {
                    return
                }
            }
        }
    }

    @ViewBuilder
    private var sourceThumbnail: some View {
        let image = usesCroppedThumbnailFixture
            ? Self.croppedThumbnailFixture
            : Self.regularThumbnailFixture
        ImagePreviewSourceAnchorReader(
            anchor: previewSource,
            sourceIdentity: Self.sourceIdentity
        )
            .onAppear {
                previewSource.store(
                    image: image,
                    sourceIdentity: Self.sourceIdentity
                )
            }
    }

    private func presentPreview() {
        guard let sourceFrame = previewSource.frameInWindow else { return }
        ImagePreviewCoordinator.shared.present(
            ImagePreviewSession(
                images: fixtureImages,
                initialIndex: 0,
                sourceFrame: sourceFrame,
                sourceImage: previewSource.image,
                sourceAnchor: previewSource
            ),
            saveAction: { _ in }
        )
    }
}

struct ReaderMediaPolicyUITestHost: View {
    @State private var mediaGridAction = "等待媒体网格操作"

    private let image = ImageContent(
        thumbnailURL: URL(string: "https://fixture.invalid/media-policy-thumbnail.png"),
        originalURL: URL(string: "https://fixture-success.invalid/media-policy-original.png"),
        width: 640,
        height: 400,
        showOriginalButton: true
    )
    private var video: VideoContent {
        let successfulCover = ProcessInfo.processInfo.arguments.contains(
            "UITEST_VIDEO_PREVIEW_HERO"
        )
        return VideoContent(
            videoURL: URL(string: "https://fixture-success.invalid/media-policy-video.mp4"),
            coverURL: URL(string: successfulCover
                ? "https://fixture-success.invalid/media-policy-video-cover.png"
                : "https://fixture.invalid/media-policy-video-cover.png"),
            webURL: nil,
            width: 640,
            height: 360,
            duration: 12
        )
    }

    private var mediaGridVideoItem: ReaderMediaItem {
        ReaderMediaItem(
            id: "policy-video",
            kind: .video,
            thumbnailURL: video.coverURL,
            video: video,
            aspectRatio: CGFloat(video.aspectRatio),
            accessibilityLabel: "测试视频"
        )
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: TiebaPureTheme.Spacing.lg) {
                ImageViewer(image: image)
                VideoPlayerView(video: video)
                MediaGridView(items: [mediaGridVideoItem]) { _, _, _, _ in
                    mediaGridAction = "已打开媒体网格目标"
                }
                Text(mediaGridAction)
                    .accessibilityIdentifier("reader-media-grid-action")
            }
            .padding()
        }
        .accessibilityIdentifier("reader-media-policy-host")
    }
}
#endif
