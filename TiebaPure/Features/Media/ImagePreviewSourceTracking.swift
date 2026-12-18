import SwiftUI
import UIKit
import Combine

struct ImagePreviewSession: Identifiable {
    let id = UUID()
    let images: [ImageContent]
    let initialIndex: Int
    let sourceFrame: CGRect?
    let sourceImage: UIImage?
    let sourceAnchor: ImagePreviewSourceAnchor?
    let sourceToken: ImagePreviewSourceToken?
    /// Stable content identity of the originating thumbnail. The transition
    /// resolves the live source view through this, never through a cached
    /// view reference, so cell recycling cannot redirect it to another post.
    let sourceIdentity: String?
    let prefetchesAdjacentPages: Bool

    @MainActor
    init(
        images: [ImageContent],
        initialIndex: Int,
        sourceFrame: CGRect? = nil,
        sourceImage: UIImage? = nil,
        sourceAnchor: ImagePreviewSourceAnchor? = nil,
        sourceIdentity: String? = nil,
        prefetchesAdjacentPages: Bool = true
    ) {
        self.images = images
        self.initialIndex = ImagePreviewIndexPolicy.clampedIndex(
            initialIndex,
            totalCount: images.count
        )
        self.sourceFrame = ImagePreviewTransitionGeometry.validSourceFrame(sourceFrame)
        self.sourceImage = sourceImage
        self.sourceAnchor = sourceAnchor
        sourceToken = sourceAnchor?.transitionToken
        self.sourceIdentity = sourceIdentity ?? sourceAnchor?.sourceIdentity
        self.prefetchesAdjacentPages = prefetchesAdjacentPages
    }
}

/// Identity-keyed registry of the thumbnails that are currently on screen.
///
/// A lazy feed destroys, recreates and recycles its cells while a preview is
/// open, so a transition may not hold a reference to any particular cell view:
/// by dismissal time that view can be gone, moved, or reused by another post.
/// Cells register themselves under a stable content identity and the
/// transition resolves the *current* owner of that identity on demand. When
/// nobody owns it, the transition degrades to a cross dissolve instead of
/// flying into a stale rectangle.
@MainActor
final class ImagePreviewSourceRegistry {
    static let shared = ImagePreviewSourceRegistry()

    private struct Entry {
        weak var view: ImagePreviewSourceView?
    }

    private struct SuppressedEntry {
        weak var view: ImagePreviewSourceView?
        let wasHidden: Bool
    }

    private var entries: [String: [Entry]] = [:]
    private var suppressionCounts: [String: Int] = [:]
    private var suppressedEntries: [String: [ObjectIdentifier: SuppressedEntry]] = [:]
    private init() {}

    func register(_ view: ImagePreviewSourceView, identity: String) {
        guard identity.isEmpty == false else { return }
        var live = (entries[identity] ?? []).filter { $0.view != nil && $0.view !== view }
        live.append(Entry(view: view))
        entries[identity] = live
        if isSuppressed(identity) {
            suppress(view, identity: identity)
        }
    }

    func unregister(_ view: ImagePreviewSourceView, identity: String) {
        guard identity.isEmpty == false else { return }
        restore(view, identity: identity)
        let live = (entries[identity] ?? []).filter { $0.view != nil && $0.view !== view }
        if live.isEmpty {
            entries[identity] = nil
        } else {
            entries[identity] = live
        }
    }

    /// Keeps every live owner of one content identity hidden while the app-owned
    /// hero proxy is visible. Lazy stacks may dismantle and recreate a cell in
    /// the middle of a transition; newly registered owners are suppressed too,
    /// so a remount cannot reintroduce a second thumbnail below the proxy.
    func beginSuppression(identity: String, including view: ImagePreviewSourceView) {
        guard identity.isEmpty == false else { return }
        suppressionCounts[identity, default: 0] += 1
        let live = (entries[identity] ?? []).compactMap(\.view)
        for candidate in live where candidate !== view {
            suppress(candidate, identity: identity)
        }
        suppress(view, identity: identity)
    }

    func endSuppression(identity: String) {
        guard identity.isEmpty == false,
              let count = suppressionCounts[identity] else {
            return
        }
        if count > 1 {
            suppressionCounts[identity] = count - 1
            return
        }
        suppressionCounts[identity] = nil
        let suppressed = suppressedEntries.removeValue(forKey: identity) ?? [:]
        UIView.performWithoutAnimation {
            for entry in suppressed.values {
                entry.view?.isHidden = entry.wasHidden
            }
        }
    }

    private func isSuppressed(_ identity: String) -> Bool {
        (suppressionCounts[identity] ?? 0) > 0
    }

    private func suppress(_ view: ImagePreviewSourceView, identity: String) {
        let identifier = ObjectIdentifier(view)
        if suppressedEntries[identity]?[identifier] == nil {
            suppressedEntries[identity, default: [:]][identifier] = SuppressedEntry(
                view: view,
                wasHidden: view.isHidden
            )
        }
        UIView.performWithoutAnimation {
            view.isHidden = true
        }
    }

    private func restore(_ view: ImagePreviewSourceView, identity: String) {
        let identifier = ObjectIdentifier(view)
        guard let entry = suppressedEntries[identity]?.removeValue(forKey: identifier) else {
            return
        }
        UIView.performWithoutAnimation {
            view.isHidden = entry.wasHidden
        }
        if suppressedEntries[identity]?.isEmpty == true {
            suppressedEntries[identity] = nil
        }
    }

    /// The thumbnail that currently represents `identity` and is genuinely
    /// visible. Resolved fresh on every call — never cached across the
    /// preview's lifetime.
    func liveView(for identity: String?) -> ImagePreviewSourceView? {
        guard let identity, identity.isEmpty == false else { return nil }
        let live = (entries[identity] ?? []).filter { $0.view != nil }
        entries[identity] = live.isEmpty ? nil : live
        // Later registrations win: that is the most recently attached cell.
        for entry in live.reversed() {
            guard let view = entry.view,
                  let window = view.window,
                  view.image != nil,
                  view.isHidden == false,
                  view.alpha > 0.01,
                  view.bounds.width >= 2,
                  view.bounds.height >= 2 else {
                continue
            }
            guard ImagePreviewTransitionGeometry.fullyVisibleFrame(
                of: view,
                in: window
            ) != nil else {
                continue
            }
            return view
        }
        return nil
    }

    func frameInWindow(for identity: String?) -> CGRect? {
        guard let view = liveView(for: identity), let window = view.window else { return nil }
        return ImagePreviewTransitionGeometry.validSourceFrame(
            view.convert(view.bounds, to: window)
        )
    }

    /// Replays the first thumbnail tap delivered immediately after the
    /// previous full-screen viewer has completed dismissal. UIKit freezes
    /// input during its modal transition; at completion the source hierarchy
    /// is restored, but SwiftUI can still miss that first button action.
    ///
    /// Resolving through live registered source views keeps this independent
    /// of SwiftUI's recycled button hierarchy and prevents a cached cell from
    /// opening the wrong image.
    @discardableResult
    func activateSource(at point: CGPoint, in window: UIWindow) -> Bool {
        var candidates: [(view: ImagePreviewSourceView, frame: CGRect)] = []
        var cleanedEntries: [String: [Entry]] = [:]

        for (identity, registeredEntries) in entries {
            let live = registeredEntries.filter { $0.view != nil }
            if live.isEmpty == false {
                cleanedEntries[identity] = live
            }

            for entry in live.reversed() {
                guard let view = entry.view,
                      view.window === window,
                      view.image != nil,
                      view.isHidden == false,
                      view.alpha > 0.01,
                      let frame = ImagePreviewTransitionGeometry.fullyVisibleFrame(
                          of: view,
                          in: window
                      ),
                      frame.contains(point),
                      view.canActivateDuringTransition else {
                    continue
                }
                candidates.append((view, frame))
            }
        }
        entries = cleanedEntries

        // Media cells do not normally overlap, but picking the smallest hit
        // frame makes the result deterministic if a compact thumbnail sits
        // inside a larger tappable image container.
        guard let target = candidates.min(by: {
            ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height)
        }) else {
            return false
        }
        return target.view.activateDuringTransition()
    }
}

@MainActor
final class ImagePreviewSourceAnchor: ObservableObject {
    weak var view: ImagePreviewSourceView?
    private(set) var sourceIdentity: String
    private(set) var sourceGeneration = UUID()
    private(set) var image: UIImage?

    init(sourceIdentity: String = "") {
        self.sourceIdentity = sourceIdentity
    }

    var frameInWindow: CGRect? {
        guard let view, let window = view.window, view.bounds.isEmpty == false else { return nil }
        return ImagePreviewTransitionGeometry.fullyVisibleFrame(
            of: view,
            in: window
        )
    }

    var transitionToken: ImagePreviewSourceToken {
        ImagePreviewSourceToken(
            sourceIdentity: sourceIdentity,
            generation: sourceGeneration
        )
    }

    func store(image: UIImage, sourceIdentity: String) {
        bind(to: sourceIdentity)
        if self.image !== image {
            self.image = image
        }
        if view?.image !== image {
            view?.image = image
        }
    }

    func clearImage(sourceIdentity: String) {
        guard self.sourceIdentity == sourceIdentity else { return }
        image = nil
        view?.image = nil
    }

    func prepareForReuse(sourceIdentity: String) {
        bind(to: sourceIdentity)
    }

#if DEBUG
    func visibleImageObservation(
        token: ImagePreviewSourceToken?
    ) -> (view: UIView, imageIdentifier: ObjectIdentifier)? {
        guard token == transitionToken,
              let view,
              let image = view.image,
              view.window != nil,
              view.bounds.width >= 2,
              view.bounds.height >= 2 else {
            return nil
        }
        return (view, ObjectIdentifier(image))
    }
#endif

    func attach(_ view: ImagePreviewSourceView, sourceIdentity: String) {
        bind(to: sourceIdentity)
        if self.view !== view {
            self.view?.image = nil
            self.view = view
        }
        if view.image !== image {
            view.image = image
        }
    }

    func detach(_ view: ImagePreviewSourceView, sourceIdentity: String) {
        guard self.sourceIdentity == sourceIdentity, self.view === view else {
            return
        }
        self.view = nil
    }

    func transitionSourceView(token: ImagePreviewSourceToken?) -> UIView? {
        guard token == transitionToken,
              let view,
              let window = view.window,
              view.image != nil,
              view.isHidden == false,
              view.alpha > 0.01,
              view.bounds.width >= 2,
              view.bounds.height >= 2 else {
            return nil
        }
        guard ImagePreviewTransitionGeometry.fullyVisibleFrame(
            of: view,
            in: window
        ) != nil else {
            return nil
        }
        return view
    }

    func transitionSourceFrame(token: ImagePreviewSourceToken?) -> CGRect? {
        guard transitionSourceView(token: token) != nil else { return nil }
        return frameInWindow
    }

    private func bind(to identity: String) {
        guard sourceIdentity != identity else { return }
        view?.image = nil
        view = nil
        image = nil
        sourceIdentity = identity
        sourceGeneration = UUID()
    }
}

struct ImagePreviewSourceToken: Equatable {
    let sourceIdentity: String
    let generation: UUID
}

@MainActor
enum ImagePreviewSourceResolver {
    static func view(
        exactAnchor: ImagePreviewSourceAnchor?,
        token: ImagePreviewSourceToken?,
        sourceIdentity: String?
    ) -> UIView? {
        if let exactSource = exactAnchor?.transitionSourceView(token: token) {
            return exactSource
        }
        return ImagePreviewSourceRegistry.shared.liveView(for: sourceIdentity)
    }

    static func frameInWindow(
        exactAnchor: ImagePreviewSourceAnchor?,
        token: ImagePreviewSourceToken?,
        sourceIdentity: String?
    ) -> CGRect? {
        if let exactFrame = exactAnchor?.transitionSourceFrame(token: token) {
            return exactFrame
        }
        guard let sourceView = ImagePreviewSourceRegistry.shared.liveView(for: sourceIdentity),
              let window = sourceView.window else {
            return nil
        }
        return ImagePreviewTransitionGeometry.validSourceFrame(
            sourceView.convert(sourceView.bounds, to: window)
        )
    }
}

struct ImagePreviewSourceAnchorReader: UIViewRepresentable {
    let anchor: ImagePreviewSourceAnchor
    let sourceIdentity: String
    var onTransitionTap: (() -> Void)? = nil

    func makeUIView(context: Context) -> ImagePreviewSourceView {
        let view = ImagePreviewSourceView()
        view.onTransitionTap = onTransitionTap
        anchor.attach(view, sourceIdentity: sourceIdentity)
        ImagePreviewSourceRegistry.shared.register(view, identity: sourceIdentity)
        context.coordinator.registeredIdentity = sourceIdentity
        return view
    }

    func updateUIView(_ uiView: ImagePreviewSourceView, context: Context) {
        context.coordinator.update(
            uiView,
            anchor: anchor,
            sourceIdentity: sourceIdentity,
            onTransitionTap: onTransitionTap
        )
    }

    static func dismantleUIView(_ uiView: ImagePreviewSourceView, coordinator: Coordinator) {
        uiView.onTransitionTap = nil
        guard let identity = coordinator.registeredIdentity else { return }
        coordinator.anchor?.detach(uiView, sourceIdentity: identity)
        ImagePreviewSourceRegistry.shared.unregister(uiView, identity: identity)
        coordinator.registeredIdentity = nil
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(anchor: anchor)
    }

    @MainActor
    final class Coordinator {
        weak var anchor: ImagePreviewSourceAnchor?
        var registeredIdentity: String?

        init(anchor: ImagePreviewSourceAnchor) {
            self.anchor = anchor
        }

        func update(
            _ uiView: ImagePreviewSourceView,
            anchor: ImagePreviewSourceAnchor,
            sourceIdentity: String,
            onTransitionTap: (() -> Void)?
        ) {
            // A recycled cell keeps its UIView but can be handed a different post's
            // image, so the registry entry has to follow the new identity.
            let previousIdentity = registeredIdentity
            let anchorChanged = self.anchor !== anchor
            let identityChanged = previousIdentity != sourceIdentity

            if anchorChanged {
                if let previousIdentity {
                    self.anchor?.detach(
                        uiView,
                        sourceIdentity: previousIdentity
                    )
                }
                self.anchor = anchor
            }

            if identityChanged {
                if let previousIdentity {
                    ImagePreviewSourceRegistry.shared.unregister(
                        uiView,
                        identity: previousIdentity
                    )
                }
                registeredIdentity = sourceIdentity
            }
            uiView.onTransitionTap = onTransitionTap
            if anchorChanged || identityChanged || anchor.view !== uiView {
                anchor.attach(uiView, sourceIdentity: sourceIdentity)
            }
            if identityChanged {
                ImagePreviewSourceRegistry.shared.register(uiView, identity: sourceIdentity)
            }
        }
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: ImagePreviewSourceView,
        context: Context
    ) -> CGSize? {
        guard let width = proposal.width,
              let height = proposal.height,
              width.isFinite,
              height.isFinite,
              width > 0,
              height > 0 else {
            return nil
        }
        return CGSize(width: width, height: height)
    }
}

@MainActor
final class ImagePreviewSourceView: UIImageView {
    var onTransitionTap: (() -> Void)?

    var canActivateDuringTransition: Bool {
        onTransitionTap != nil
    }

    @discardableResult
    func activateDuringTransition() -> Bool {
        guard let onTransitionTap else { return false }
        onTransitionTap()
        return true
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: UIView.noIntrinsicMetric)
    }

    init() {
        super.init(frame: .zero)
        backgroundColor = .clear
        contentMode = .scaleAspectFill
        clipsToBounds = true
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        layer.cornerCurve = .continuous
        layer.cornerRadius = TiebaPureTheme.Radius.media
        layer.allowsEdgeAntialiasing = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

#if DEBUG
/// Verifies the custom hero transition's ownership contract, then drives the
/// real feed in the first runloop after transition cleanup. XCUITest waits for
/// application quiescence and cannot independently prove that the temporary
/// bitmap was removed before the source page became scrollable.
@MainActor
final class ImageDismissScrollRaceProbe: NSObject {
    static let shared = ImageDismissScrollRaceProbe()

    private static let argument = "UITEST_IMAGE_DISMISS_SCROLL_RACE"
    private static let visualHoldArgument = "UITEST_IMAGE_DISMISS_SCROLL_RACE_VISUAL_HOLD"
    private weak var sourceView: ImagePreviewSourceView?
    private weak var visibleImageView: UIView?
    private weak var sourceAnchor: ImagePreviewSourceAnchor?
    private weak var scrollView: UIScrollView?
    private weak var window: UIWindow?
    private weak var openingSourceSuperview: UIView?
    private var sourceToken: ImagePreviewSourceToken?
    private var visibleImageIdentifier: ObjectIdentifier?
    private var sessionID: UUID?
    private var openingFrameInSuperview = CGRect.zero
    private var openingVisibleFrameInSource = CGRect.zero
    private var openingBoundsOrigin = CGPoint.zero
    private var openingSourceAlpha: CGFloat = 1
    private var openingSourceHidden = false
    private var openingSourceTransform = CGAffineTransform.identity
    private var openingSourceLayerTransform = CATransform3DIdentity
    private var openingSourceLayerOpacity: Float = 1
    private var displayLink: CADisplayLink?
    private var dismissalStart: CFTimeInterval?
    private var dismissalFinish: CFTimeInterval?
    private var scrollStart: CFTimeInterval?
    private var firstScroll: CFTimeInterval?
    private var cycle = 0
    private var sampleCountBeforeFinish = 0
    private var maxModelError: CGFloat = 0
    private var maxPostFinishPresentationError: CGFloat = 0
    private var maxVisibleModelError: CGFloat = 0
    private var maxVisiblePresentationError: CGFloat = 0
    private var visiblePresentationSamples = 0
    private var maxSourceContentsRectError: CGFloat = 0
    private var sourcePresentationSamples = 0
    private var maxBitmapSourceCount = 0
    private var bitmapSourceSamples = 0
    private var visibleImageStayedBound = true
    private var sourceHadBitmap = false
    private var maxHeroProxyCount = 0
    private var heroProxySamples = 0
    private var sourceVisibleWhileProxy = false
    private var scrollBeforeProxyCleanup = false
    private var proxyCountAtFirstScroll = -1
    private var sourceVisibleAtFirstScroll = false
    private var resultLabel: UILabel?

    private var isEnabled: Bool {
        ProcessInfo.processInfo.arguments.contains(Self.argument)
    }

    func prepare(session: ImagePreviewSession) {
        guard isEnabled else { return }
        stopSampling()
        guard let sourceView = ImagePreviewSourceResolver.view(
            exactAnchor: session.sourceAnchor,
            token: session.sourceToken,
            sourceIdentity: session.sourceIdentity
        ) as? ImagePreviewSourceView,
        let visibleObservation = session.sourceAnchor?.visibleImageObservation(
            token: session.sourceToken
        ),
        let window = sourceView.window,
        visibleObservation.view.window === window,
        let scrollView = Self.ancestorScrollView(of: sourceView) else {
            publish("completed=1;error=missing-visible-source")
            return
        }

        cycle += 1
        self.sourceView = sourceView
        visibleImageView = visibleObservation.view
        sourceAnchor = session.sourceAnchor
        self.scrollView = scrollView
        self.window = window
        openingSourceSuperview = sourceView.superview
        sourceToken = session.sourceToken
        visibleImageIdentifier = visibleObservation.imageIdentifier
        sessionID = session.id
        openingFrameInSuperview = sourceView.frame
        openingVisibleFrameInSource = visibleObservation.view.convert(
            visibleObservation.view.bounds,
            to: sourceView
        )
        openingBoundsOrigin = scrollView.bounds.origin
        openingSourceAlpha = sourceView.alpha
        openingSourceHidden = sourceView.isHidden
        openingSourceTransform = sourceView.transform
        openingSourceLayerTransform = sourceView.layer.transform
        openingSourceLayerOpacity = sourceView.layer.opacity
        dismissalStart = nil
        dismissalFinish = nil
        scrollStart = nil
        firstScroll = nil
        sampleCountBeforeFinish = 0
        maxModelError = 0
        maxPostFinishPresentationError = 0
        maxVisibleModelError = 0
        maxVisiblePresentationError = 0
        visiblePresentationSamples = 0
        maxSourceContentsRectError = 0
        sourcePresentationSamples = 0
        maxBitmapSourceCount = 0
        bitmapSourceSamples = 0
        visibleImageStayedBound = true
        sourceHadBitmap = sourceView.image != nil
        maxHeroProxyCount = 0
        heroProxySamples = 0
        sourceVisibleWhileProxy = false
        scrollBeforeProxyCleanup = false
        proxyCountAtFirstScroll = -1
        sourceVisibleAtFirstScroll = false
        installResultLabel(in: window)
        publish("cycle=\(cycle);completed=0;prepared=1")
    }

    func dismissalDidBegin(sessionID: UUID) {
        guard isEnabled, self.sessionID == sessionID, displayLink == nil else { return }
        let start = CACurrentMediaTime()
        dismissalStart = start
        let displayLink = CADisplayLink(target: self, selector: #selector(sampleFrame(_:)))
        let maximumFramesPerSecond = Float(UIScreen.main.maximumFramesPerSecond)
        displayLink.preferredFrameRateRange = CAFrameRateRange(
            minimum: min(60, maximumFramesPerSecond),
            maximum: maximumFramesPerSecond,
            preferred: maximumFramesPerSecond
        )
        self.displayLink = displayLink
        displayLink.add(to: .main, forMode: .common)
    }

    func dismissalDidFinish(sessionID: UUID) {
        guard isEnabled, self.sessionID == sessionID else { return }
        let finish = CACurrentMediaTime()
        dismissalFinish = finish
        // `dismissalDidFinish` is published only after the custom animator has
        // removed its proxy and restored the stable source in a committed
        // transaction. This is the first safe point at which the feed may
        // actually change contentOffset.
        beginScroll(at: finish)
    }

    @objc private func sampleFrame(_ displayLink: CADisplayLink) {
        guard let dismissalStart,
              let sourceView,
              let visibleImageView,
              let scrollView else {
            complete(error: "lost-source")
            return
        }

        let now = CACurrentMediaTime()
        let elapsed = now - dismissalStart
        let heroProxyCount = ImagePreviewHeroProxyView.activeCount
        maxHeroProxyCount = max(maxHeroProxyCount, heroProxyCount)
        if heroProxyCount > 0 {
            heroProxySamples += 1
            sourceVisibleWhileProxy = sourceVisibleWhileProxy
                || sourceView.isHidden == false
            scrollBeforeProxyCleanup = scrollBeforeProxyCleanup
                || abs(scrollView.bounds.origin.y - openingBoundsOrigin.y) >= 0.5
        }
        if scrollStart != nil,
           firstScroll == nil,
           abs(scrollView.bounds.origin.y - openingBoundsOrigin.y) >= 1 {
            // This timestamp is recorded only after reading an actually changed
            // UIScrollView offset, rather than copying the planned start time.
            firstScroll = now
            proxyCountAtFirstScroll = heroProxyCount
            sourceVisibleAtFirstScroll = sourceView.isHidden == false
        }
        if let scrollStart {
            let maximumY = max(
                -scrollView.adjustedContentInset.top,
                scrollView.contentSize.height
                    - scrollView.bounds.height
                    + scrollView.adjustedContentInset.bottom
            )
            let targetY = min(openingBoundsOrigin.y + 120, maximumY)
            let progress = min(max((now - scrollStart) / 0.12, 0), 1)
            let interpolatedY = openingBoundsOrigin.y
                + (targetY - openingBoundsOrigin.y) * CGFloat(progress)
            let nextY = min(targetY, max(openingBoundsOrigin.y + 2, interpolatedY))
            if abs(nextY - scrollView.bounds.origin.y) > 0.1 {
                scrollView.setContentOffset(
                    CGPoint(x: openingBoundsOrigin.x, y: nextY),
                    animated: false
                )
            }
        }

        // Measure the source relative to its immediate card/container. Window-space
        // presentation coordinates intentionally lag while the entire scroll view
        // commits a new contentOffset; that is not a thumbnail alignment defect.
        let modelFrame = sourceView.frame
        maxModelError = max(
            maxModelError,
            Self.maximumFrameDelta(modelFrame, openingFrameInSuperview)
        )

        let visibleModelFrame = visibleImageView.convert(
            visibleImageView.bounds,
            to: sourceView
        )
        maxVisibleModelError = max(
            maxVisibleModelError,
            Self.maximumFrameDelta(visibleModelFrame, openingVisibleFrameInSource)
        )
        if let observation = sourceAnchor?.visibleImageObservation(token: sourceToken) {
            visibleImageStayedBound = visibleImageStayedBound
                && observation.view === visibleImageView
                && observation.imageIdentifier == visibleImageIdentifier
        } else {
            visibleImageStayedBound = false
        }

        if dismissalFinish == nil {
            sampleCountBeforeFinish += 1
        } else if
            let presentation = sourceView.layer.presentation(),
            let superPresentation = sourceView.superview?.layer.presentation()
        {
            let presentationFrame = presentation.convert(
                presentation.bounds,
                to: superPresentation
            )
            maxPostFinishPresentationError = max(
                maxPostFinishPresentationError,
                Self.maximumFrameDelta(presentationFrame, openingFrameInSuperview)
            )
        }

        if dismissalFinish != nil {
            if let visiblePresentation = visibleImageView.layer.presentation(),
               let sourcePresentation = sourceView.layer.presentation() {
                let visibleFrameInSource = visiblePresentation.convert(
                    visiblePresentation.bounds,
                    to: sourcePresentation
                )
                visiblePresentationSamples += 1
                maxVisiblePresentationError = max(
                    maxVisiblePresentationError,
                    Self.maximumFrameDelta(
                        visibleFrameInSource,
                        openingVisibleFrameInSource
                    )
                )
            }
        }

        if let sourcePresentation = sourceView.layer.presentation() {
            sourcePresentationSamples += 1
            maxSourceContentsRectError = max(
                maxSourceContentsRectError,
                Self.maximumFrameDelta(
                    sourcePresentation.contentsRect,
                    sourceView.layer.contentsRect
                )
            )
        }
        bitmapSourceSamples += 1
        maxBitmapSourceCount = max(
            maxBitmapSourceCount,
            Self.countBitmapImageViews(in: sourceView)
        )

        if let dismissalFinish, now - dismissalFinish >= 0.18 {
            complete(error: nil)
        // Leave enough time for a loaded simulator to run the custom animator
        // and collect post-cleanup samples without reporting a false timeout.
        } else if elapsed >= 2.0 {
            complete(error: "timeout")
        }
    }

    private func complete(error: String?) {
        let firstScrollMilliseconds: Int
        if let dismissalStart, let firstScroll {
            firstScrollMilliseconds = Int(((firstScroll - dismissalStart) * 1_000).rounded())
        } else {
            firstScrollMilliseconds = -1
        }
        let firstScrollAfterFinishMilliseconds: Int
        if let dismissalFinish, let firstScroll {
            firstScrollAfterFinishMilliseconds = Int(
                ((firstScroll - dismissalFinish) * 1_000).rounded()
            )
        } else {
            firstScrollAfterFinishMilliseconds = -1
        }
        let scrollDelta = Int((abs(
            (scrollView?.bounds.origin.y ?? openingBoundsOrigin.y) - openingBoundsOrigin.y
        ) * 1_000).rounded())
        let sourceRestored: Bool
        if let sourceView,
           let image = sourceView.image,
           let visibleImageIdentifier {
            sourceRestored = sourceView.superview === openingSourceSuperview
                && ObjectIdentifier(image) == visibleImageIdentifier
                && sourceView.isHidden == openingSourceHidden
                && abs(sourceView.alpha - openingSourceAlpha) <= 0.001
                && sourceView.transform == openingSourceTransform
                && CATransform3DEqualToTransform(
                    sourceView.layer.transform,
                    openingSourceLayerTransform
                )
                && abs(sourceView.layer.opacity - openingSourceLayerOpacity) <= 0.001
        } else {
            sourceRestored = false
        }
        var components = [
            "cycle=\(cycle)",
            "completed=1",
            "firstScrollMs=\(firstScrollMilliseconds)",
            "firstScrollAfterFinishMs=\(firstScrollAfterFinishMilliseconds)",
            "scrollDeltaMilli=\(scrollDelta)",
            "samplesBeforeFinish=\(sampleCountBeforeFinish)",
            "maxModelErrorMilli=\(Int((maxModelError * 1_000).rounded()))",
            "maxPostPresentationErrorMilli=\(Int((maxPostFinishPresentationError * 1_000).rounded()))",
            "maxVisibleModelErrorMilli=\(Int((maxVisibleModelError * 1_000).rounded()))",
            "maxVisiblePresentationErrorMilli=\(Int((maxVisiblePresentationError * 1_000).rounded()))",
            "visiblePresentationSamples=\(visiblePresentationSamples)",
            "maxSourceContentsRectErrorMilli=\(Int((maxSourceContentsRectError * 1_000).rounded()))",
            "sourcePresentationSamples=\(sourcePresentationSamples)",
            "maxBitmapSourceCount=\(maxBitmapSourceCount)",
            "bitmapSourceSamples=\(bitmapSourceSamples)",
            "singleVisibleSource=\(sourceHadBitmap && maxBitmapSourceCount == 1 ? 1 : 0)",
            "visibleImageStable=\(visibleImageStayedBound ? 1 : 0)",
            "sourceRestored=\(sourceRestored ? 1 : 0)",
            "sourceBitmap=\(sourceHadBitmap ? 1 : 0)",
            "maxHeroProxyCount=\(maxHeroProxyCount)",
            "heroProxySamples=\(heroProxySamples)",
            "sourceVisibleWhileProxy=\(sourceVisibleWhileProxy ? 1 : 0)",
            "scrollBeforeProxyCleanup=\(scrollBeforeProxyCleanup ? 1 : 0)",
            "proxyCountAtFirstScroll=\(proxyCountAtFirstScroll)",
            "sourceVisibleAtFirstScroll=\(sourceVisibleAtFirstScroll ? 1 : 0)"
        ]
        if let error { components.append("error=\(error)") }
        let result = components.joined(separator: ";")
        stopSampling()
        let origin = openingBoundsOrigin
        if ProcessInfo.processInfo.arguments.contains(Self.visualHoldArgument) {
            // Keep the real, already-scrolled feed visible briefly after hero
            // cleanup. This DEBUG-only hold lets a 60 fps recording prove that
            // the returned thumbnail remains attached to its cell.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self, weak scrollView] in
                scrollView?.setContentOffset(origin, animated: false)
                self?.publish(result)
            }
        } else {
            publish(result)
            DispatchQueue.main.async { [weak scrollView] in
                scrollView?.setContentOffset(origin, animated: false)
            }
        }
    }

    private func beginScroll(at time: CFTimeInterval) {
        guard let scrollView else { return }
        let maximumY = max(
            -scrollView.adjustedContentInset.top,
            scrollView.contentSize.height
                - scrollView.bounds.height
                + scrollView.adjustedContentInset.bottom
        )
        let firstY = min(openingBoundsOrigin.y + 2, maximumY)
        guard firstY > openingBoundsOrigin.y else { return }
        scrollStart = time
        scrollView.setContentOffset(
            CGPoint(x: openingBoundsOrigin.x, y: firstY),
            animated: false
        )
        if abs(scrollView.bounds.origin.y - openingBoundsOrigin.y) >= 1 {
            // Verify UIKit committed the real scroll offset synchronously
            // after transition cleanup. CADisplayLink can be delayed by a busy
            // simulator and is not the input timestamp.
            firstScroll = CACurrentMediaTime()
            proxyCountAtFirstScroll = ImagePreviewHeroProxyView.activeCount
            sourceVisibleAtFirstScroll = sourceView?.isHidden == false
        }
    }

    private func stopSampling() {
        displayLink?.invalidate()
        displayLink = nil
    }

    private func installResultLabel(in window: UIWindow) {
        if resultLabel?.window !== window {
            resultLabel?.removeFromSuperview()
            let label = UILabel(frame: CGRect(x: 0, y: 0, width: 2, height: 2))
            label.isUserInteractionEnabled = false
            label.isAccessibilityElement = true
            label.accessibilityIdentifier = "image-dismiss-scroll-race-probe"
            label.textColor = .clear
            label.backgroundColor = .clear
            window.addSubview(label)
            resultLabel = label
        }
    }

    private func publish(_ value: String) {
        resultLabel?.accessibilityValue = value
        resultLabel?.accessibilityLabel = value
    }

    private static func ancestorScrollView(of view: UIView) -> UIScrollView? {
        var current = view.superview
        while let candidate = current {
            if let scrollView = candidate as? UIScrollView,
               scrollView.isScrollEnabled,
               scrollView.contentSize.height > scrollView.bounds.height {
                return scrollView
            }
            current = candidate.superview
        }
        return nil
    }

    private static func maximumFrameDelta(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        max(
            abs(lhs.minX - rhs.minX),
            abs(lhs.minY - rhs.minY),
            abs(lhs.width - rhs.width),
            abs(lhs.height - rhs.height)
        )
    }

    private static func countBitmapImageViews(in root: UIView) -> Int {
        let ownCount: Int
        if let imageView = root as? UIImageView, imageView.image != nil {
            ownCount = 1
        } else {
            ownCount = 0
        }
        return root.subviews.reduce(ownCount) {
            $0 + countBitmapImageViews(in: $1)
        }
    }
}
#endif
