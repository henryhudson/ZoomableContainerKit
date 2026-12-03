//
//  ZoomableContainer+macOS.swift
//  ZoomableContainerKit
//
//  The native Mac twin of the UIScrollView container: an NSScrollView with
//  magnification, hosting the SwiftUI content in an NSHostingView. Same
//  public surface (`contentSize`, `ZoomConfig`, `ZoomHooks`, `refitKey`), so
//  a host calls `ZoomableContainer` identically on both platforms.
//
//  Why NSScrollView (not MagnifyGesture + scaleEffect)
//    The same reason as on iOS: `magnification` scales the clip view's
//    bounds, off the SwiftUI update graph, so a 650-seat chamber or a
//    52-card table is not re-evaluated every gesture tick.
//
//  How the Mac reads the hooks
//    - Trackpad pinch and smart zoom (two-finger double tap) are the
//      scroll view's own magnification, anchored at the pointer.
//    - Command-scroll zooms at the pointer, for a mouse with no trackpad.
//    - A mouse drag never pans an NSScrollView (two-finger scroll does), so
//      a SwiftUI DragGesture on an element always gets the drag: `panVeto`
//      and `elementIdAtPoint` have nothing to arbitrate and are not read.
//    - `pinchAllowed` gates magnification; `hitTestBypass` gets the point in
//      top-left window coordinates, as SwiftUI's global space has it.
//    - Free-floating content is centred while smaller than the view; the
//      drone camera pins the world's bottom to `bottomAnchorY` and centres
//      horizontally — both enforced in the clip view's bounds constraint,
//      which AppKit consults on every scroll and magnification.
//

#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
import SwiftUI

public struct ZoomableContainer<Content: View>: NSViewRepresentable {
    /// Unscaled size of the content world. Drives fit-zoom and the
    /// bottom-anchor reference height.
    public let contentSize: CGSize
    public var config: ZoomConfig
    public var hooks: ZoomHooks
    /// When this value changes (after the first layout), the camera re-frames
    /// to `config.initialZoom`.
    public var refitKey: AnyHashable?
    @ViewBuilder public var content: () -> Content

    public init(
        contentSize: CGSize,
        config: ZoomConfig = ZoomConfig(),
        hooks: ZoomHooks = ZoomHooks(),
        refitKey: AnyHashable? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.contentSize = contentSize
        self.config = config
        self.hooks = hooks
        self.refitKey = refitKey
        self.content = content
    }

    public func makeCoordinator() -> Coordinator { Coordinator() }

    public func makeNSView(context: Context) -> NSScrollView {
        let coordinator = context.coordinator
        sync(coordinator)

        let scrollView = MagnifyingScrollView()
        let clipView = CameraClipView()
        clipView.drawsBackground = false
        scrollView.contentView = clipView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.allowsMagnification = true
        scrollView.minMagnification = 0.1
        scrollView.maxMagnification = config.maxZoom
        scrollView.horizontalScrollElasticity = .allowed
        scrollView.verticalScrollElasticity = coordinator.hooks.bottomAnchorY == nil ? .allowed : .none

        let hosting = NSHostingView(rootView: content())
        hosting.sizingOptions = []
        hosting.frame = CGRect(origin: .zero, size: coordinator.hostedSize)
        scrollView.documentView = hosting
        coordinator.hostingView = hosting
        coordinator.scrollView = scrollView

        clipView.worldSize = { [weak coordinator] in coordinator?.contentWorldSize ?? .zero }
        clipView.anchorY = { [weak coordinator] in coordinator?.anchorY() }
        scrollView.pinchAllowed = { [weak coordinator] in coordinator?.hooks.pinchAllowed?() ?? true }
        scrollView.hitTestBypass = { [weak coordinator] point in coordinator?.hooks.hitTestBypass?(point) ?? false }
        scrollView.onLayout = { [weak coordinator] in coordinator?.didLayout() }

        clipView.postsBoundsChangedNotifications = true
        let centre = NotificationCenter.default
        centre.addObserver(coordinator, selector: #selector(Coordinator.boundsChanged),
                           name: NSView.boundsDidChangeNotification, object: clipView)
        centre.addObserver(coordinator, selector: #selector(Coordinator.userMoved),
                           name: NSScrollView.willStartLiveMagnifyNotification, object: scrollView)
        centre.addObserver(coordinator, selector: #selector(Coordinator.userMoved),
                           name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        centre.addObserver(coordinator, selector: #selector(Coordinator.liveMagnifyEnded),
                           name: NSScrollView.didEndLiveMagnifyNotification, object: scrollView)

        coordinator.seenRefitKey = refitKey
        return scrollView
    }

    public func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.hostingView?.rootView = content()
        sync(coordinator)
        scrollView.maxMagnification = config.maxZoom
        if coordinator.seenRefitKey != refitKey, !coordinator.isMagnifying {
            coordinator.seenRefitKey = refitKey
            coordinator.hasSetInitialZoom = false
        }
        coordinator.settle()
    }

    public static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
    }

    private func sync(_ coordinator: Coordinator) {
        coordinator.config = config
        coordinator.hooks = hooks
        coordinator.contentWorldSize = contentSize
    }
}

extension ZoomableContainer {
    @MainActor
    public final class Coordinator: NSObject {
        var hostingView: NSHostingView<Content>?
        weak var scrollView: NSScrollView?
        var hasSetInitialZoom = false
        var seenRefitKey: AnyHashable?
        var isMagnifying = false

        var config = ZoomConfig()
        var hooks = ZoomHooks()
        var contentWorldSize: CGSize = .zero

        var hostedSize: CGSize {
            CGSize(width: contentWorldSize.width, height: config.hostedContentHeight ?? contentWorldSize.height)
        }

        /// The view size and world the camera was last framed for.
        private var framedFor: (viewport: CGSize, world: CGSize, hosted: CGSize)?
        /// False until the user zooms or scrolls: a resize before then
        /// frames afresh rather than carrying a placeholder framing.
        private var userHasMoved = false
        private var realMinZoom: CGFloat = 0
        private var hasPulsedAtLimit = false

        // MARK: Settling

        func didLayout() {
            guard let scrollView else { return }
            let viewport = scrollView.contentView.frame.size
            if !hasSetInitialZoom || framedFor?.viewport != viewport { settle() }
        }

        func settle() {
            guard let scrollView, let hostingView else { return }
            if hostingView.frame.size != hostedSize {
                hostingView.setFrameSize(hostedSize)
            }
            let viewport = scrollView.contentView.frame.size
            guard viewport.width > 0, viewport.height > 0,
                  contentWorldSize.width > 0, contentWorldSize.height > 0 else { return }

            let floor = syncLimits(viewport: viewport)
            let changed = framedFor.map {
                $0.viewport != viewport || $0.world != contentWorldSize || $0.hosted != hostedSize
            } ?? true

            if !hasSetInitialZoom || (changed && !userHasMoved) {
                let start = config.initialZoom.map { min(config.maxZoom, max(floor, $0)) } ?? floor
                scrollView.magnification = start
                hasSetInitialZoom = true
                userHasMoved = false
                if hooks.bottomAnchorY != nil { frameBottomRight() }
            } else if changed {
                let oldFloor = realMinZoomBefore ?? floor
                let carried = ZoomMath.carriedZoom(scrollView.magnification, oldFloor: oldFloor,
                                                   newFloor: floor, ceiling: config.maxZoom)
                if carried != scrollView.magnification {
                    let middle = CGPoint(x: scrollView.contentView.bounds.midX, y: scrollView.contentView.bounds.midY)
                    scrollView.setMagnification(carried, centeredAt: middle)
                }
            }
            realMinZoomBefore = floor
            framedFor = (viewport, contentWorldSize, hostedSize)
            reconstrain()
        }

        private var realMinZoomBefore: CGFloat?

        /// The floor is the zoom at which the world fits the play area, or
        /// the caller's floor if higher.
        @discardableResult
        private func syncLimits(viewport: CGSize) -> CGFloat {
            guard let scrollView else { return 1 }
            let playArea = CGSize(width: viewport.width, height: anchorY() ?? viewport.height)
            let floor = max(config.minZoom, ZoomMath.fitZoom(content: contentWorldSize, viewport: playArea))
            scrollView.minMagnification = floor
            scrollView.maxMagnification = max(floor, config.maxZoom)
            realMinZoom = floor
            return floor
        }

        /// Drone: frame the world's bottom-right corner, where freshly dealt
        /// cards land. The clip view's constraint pins the vertical.
        private func frameBottomRight() {
            guard let scrollView else { return }
            let clip = scrollView.contentView
            let visibleWidth = clip.bounds.width
            let origin = CGPoint(x: contentWorldSize.width - visibleWidth, y: clip.bounds.origin.y)
            clip.setBoundsOrigin(clip.constrainBoundsRect(CGRect(origin: origin, size: clip.bounds.size)).origin)
        }

        /// Re-applies the centring or the bottom pin after anything that
        /// moves the limits without a scroll.
        private func reconstrain() {
            guard let scrollView else { return }
            let clip = scrollView.contentView
            let constrained = clip.constrainBoundsRect(clip.bounds)
            if constrained.origin != clip.bounds.origin { clip.setBoundsOrigin(constrained.origin) }
            scrollView.reflectScrolledClipView(clip)
            notifyTransform()
        }

        /// The anchor line in view points, when the host pins the bottom.
        func anchorY() -> CGFloat? {
            guard let provider = hooks.bottomAnchorY else { return nil }
            let value = provider()
            return value > 0 ? value : nil
        }

        // MARK: Notifications

        @objc func boundsChanged(_ note: Notification) {
            notifyTransform()
            fireLimitHaptic()
        }

        @objc func userMoved(_ note: Notification) {
            userHasMoved = true
            if note.name == NSScrollView.willStartLiveMagnifyNotification {
                isMagnifying = true
                hasPulsedAtLimit = false
            }
        }

        @objc func liveMagnifyEnded(_ note: Notification) {
            isMagnifying = false
            hasPulsedAtLimit = false
        }

        /// Mirrors UIKit's terms for the host: the zoom, and the offset of
        /// the view's top-left corner in scaled content points.
        private func notifyTransform() {
            guard let scrollView else { return }
            let zoom = scrollView.magnification
            let origin = scrollView.contentView.bounds.origin
            hooks.onTransformChange?(zoom, CGPoint(x: origin.x * zoom, y: origin.y * zoom))
        }

        private func fireLimitHaptic() {
            guard config.hapticsAtLimits, isMagnifying, let scrollView else { return }
            let zoom = scrollView.magnification
            let atLimit = zoom >= config.maxZoom - 0.0001 || zoom <= realMinZoom + 0.0001
            if atLimit, !hasPulsedAtLimit {
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                hasPulsedAtLimit = true
            } else if !atLimit {
                hasPulsedAtLimit = false
            }
        }
    }
}

/// Gates magnification, adds Command-scroll zoom, bypasses hit-testing where
/// the host asks, and reports layout so a size-only change re-frames.
final class MagnifyingScrollView: NSScrollView {
    var pinchAllowed: (@MainActor () -> Bool)?
    var hitTestBypass: (@MainActor (CGPoint) -> Bool)?
    var onLayout: (() -> Void)?

    override func layout() {
        super.layout()
        if bounds.width > 0, bounds.height > 0 { onLayout?() }
    }

    override func magnify(with event: NSEvent) {
        guard pinchAllowed?() ?? true else { return }
        super.magnify(with: event)
    }

    override func smartMagnify(with event: NSEvent) {
        guard pinchAllowed?() ?? true else { return }
        super.smartMagnify(with: event)
    }

    /// Command-scroll zooms at the pointer, so a mouse can zoom too.
    override func scrollWheel(with event: NSEvent) {
        guard event.modifierFlags.contains(.command), allowsMagnification else {
            super.scrollWheel(with: event)
            return
        }
        guard pinchAllowed?() ?? true else { return }
        let step = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 200 : event.scrollingDeltaY / 20
        let target = min(maxMagnification, max(minMagnification, magnification * (1 + step)))
        let point = contentView.convert(event.locationInWindow, from: nil)
        setMagnification(target, centeredAt: point)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if let bypass = hitTestBypass, let window, let superview {
            let inWindow = superview.convert(point, to: nil)
            let height = window.contentView?.bounds.height ?? window.frame.height
            if bypass(CGPoint(x: inWindow.x, y: height - inWindow.y)) { return nil }
        }
        return super.hitTest(point)
    }
}

/// Keeps the camera honest on every scroll and magnification: a world
/// smaller than the view sits in its middle; the drone camera's world sits
/// with its bottom on the anchor line and cannot be panned off it.
final class CameraClipView: NSClipView {
    var worldSize: (@MainActor () -> CGSize)?
    var anchorY: (@MainActor () -> CGFloat?)?

    override var isFlipped: Bool { true }

    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        let world = worldSize?() ?? documentView?.frame.size ?? .zero
        guard world.width > 0, world.height > 0, frame.width > 0, frame.height > 0 else { return rect }

        if world.width < rect.width {
            rect.origin.x = (world.width - rect.width) / 2
        }
        if let anchor = anchorY?() {
            // View points to content points at the current magnification.
            let anchorInContent = anchor * rect.height / frame.height
            rect.origin.y = world.height - anchorInContent
        } else if world.height < rect.height {
            rect.origin.y = (world.height - rect.height) / 2
        }
        return rect
    }
}

#endif
