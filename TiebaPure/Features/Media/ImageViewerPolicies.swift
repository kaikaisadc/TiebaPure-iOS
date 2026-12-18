import CoreGraphics
import Foundation

enum ImagePreviewIndexPolicy {
    static func clampedIndex(_ index: Int, totalCount: Int) -> Int {
        guard totalCount > 0 else { return 0 }
        return min(max(index, 0), totalCount - 1)
    }
}

enum FullScreenImageZoomPolicy {
    static let minimumScale: CGFloat = 1
    static let maximumScale: CGFloat = 4
    static let doubleTapScale: CGFloat = 2
    private static let minimumZoomDelta: CGFloat = 0.01

    static func clampedScale(_ scale: CGFloat) -> CGFloat {
        min(max(scale, minimumScale), maximumScale)
    }

    static func normalizedScale(_ scale: CGFloat) -> CGFloat {
        let clamped = clampedScale(scale)
        return clamped <= minimumScale + minimumZoomDelta ? minimumScale : clamped
    }

    static func isZoomed(_ scale: CGFloat) -> Bool {
        normalizedScale(scale) > minimumScale
    }

    static func doubleTapTarget(currentScale: CGFloat) -> CGFloat {
        isZoomed(currentScale) ? minimumScale : doubleTapScale
    }
}

enum FullScreenImageDismissAxis: Equatable {
    case horizontalRight
    case vertical
}

enum FullScreenImageDismissGesturePolicy {
    private static let horizontalPagingDominance: CGFloat = 1.15

    static func axis(
        velocity: CGPoint,
        isFirstImage: Bool,
        isZoomed: Bool
    ) -> FullScreenImageDismissAxis? {
        guard isZoomed == false else { return nil }
        let horizontalSpeed = abs(velocity.x)
        let verticalSpeed = abs(velocity.y)
        if horizontalSpeed > verticalSpeed * horizontalPagingDominance {
            return isFirstImage && velocity.x > 0 ? .horizontalRight : nil
        }
        return verticalSpeed > 0 ? .vertical : nil
    }

    static func adjustedTranslation(
        _ translation: CGPoint,
        for axis: FullScreenImageDismissAxis
    ) -> CGPoint {
        switch axis {
        case .horizontalRight:
            return CGPoint(x: max(translation.x, 0), y: translation.y)
        case .vertical:
            return translation
        }
    }

    static func shouldDismiss(
        translation: CGPoint,
        velocity: CGPoint,
        axis: FullScreenImageDismissAxis,
        viewportSize: CGSize
    ) -> Bool {
        switch axis {
        case .horizontalRight:
            let distanceThreshold = min(max(viewportSize.width * 0.24, 88), 160)
            return translation.x >= distanceThreshold
                || (translation.x >= 44 && velocity.x >= 900)
        case .vertical:
            let distanceThreshold = min(max(viewportSize.height * 0.18, 120), 180)
            return abs(translation.y) >= distanceThreshold
                || (abs(translation.y) >= 60 && abs(velocity.y) >= 1_000)
        }
    }
}

enum FullScreenImageFileSizePolicy {
    static func displayString(byteCount: Int64) -> String? {
        guard byteCount > 0 else { return nil }
        let kibibyte = 1_024.0
        let mebibyte = kibibyte * kibibyte
        let value = Double(byteCount)
        if value >= mebibyte {
            return compactDecimal(value / mebibyte) + "MB"
        }
        if value >= kibibyte {
            return compactDecimal(value / kibibyte) + "KB"
        }
        return "\(byteCount)B"
    }

    private static func compactDecimal(_ value: Double) -> String {
        let formatted = String(format: "%.1f", value)
        return formatted.hasSuffix(".0") ? String(formatted.dropLast(2)) : formatted
    }
}

enum FullScreenImageSwipeAction: Equatable {
    case previous
    case next
    case none
}

enum FullScreenImageSwipePolicy {
    static func action(for translation: CGSize, currentIndex: Int, totalCount: Int) -> FullScreenImageSwipeAction {
        let horizontal = translation.width
        let vertical = abs(translation.height)
        guard totalCount > 1, abs(horizontal) > 80, abs(horizontal) > vertical * 1.4 else {
            return .none
        }
        if horizontal < 0 {
            return currentIndex < totalCount - 1 ? .next : .none
        }
        return currentIndex > 0 ? .previous : .none
    }
}
