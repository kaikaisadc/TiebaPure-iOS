import SwiftUI

struct AvatarView: View {
    @Environment(\.displayScale) private var displayScale

    let url: URL?
    let title: String?
    let size: CGFloat

    init(url: URL?, title: String? = nil, size: CGFloat = TiebaPureTheme.AvatarSize.medium) {
        self.url = url
        self.title = title
        self.size = size
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(TiebaPureTheme.ColorToken.readerTertiarySurface)

            if let url {
                TiebaRemoteImage(
                    primaryURL: url,
                    targetPixelSize: TiebaImageDecodePolicy.previewTargetPixelSize(
                        for: CGSize(width: size, height: size),
                        displayScale: displayScale
                    ),
                    contentMode: .fill,
                    showsProgress: false,
                    showsRetryButton: false
                )
            } else {
                placeholder
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityLabel(title.map { "\($0)头像" } ?? "头像")
    }

    private var placeholder: some View {
        Image(systemName: "person.fill")
            .font(.system(size: max(13, size * 0.42), weight: .medium))
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
    }
}
