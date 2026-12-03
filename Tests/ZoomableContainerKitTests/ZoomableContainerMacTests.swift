//
//  ZoomableContainerMacTests.swift
//  ZoomableContainerKitTests
//
//  Drives the native Mac container (its NSScrollView, hosted by SwiftUI in
//  a window) and reads back what AppKit would put on screen. No mocks.
//

#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import Testing
import SwiftUI
import AppKit
@testable import ZoomableContainerKit

@MainActor
@Suite("ZoomableContainer on the Mac", .serialized)
struct ZoomableContainerMacTests {

    /// Hosts a container in a borderless window of `size` and returns its
    /// scroll view once AppKit has laid it out.
    private func host<V: View>(_ view: V, size: CGSize) -> (NSWindow, NSScrollView) {
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        // Swift owns the window; AppKit's own release on close would free it
        // twice (the autorelease-pool crash this guards against).
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        window.contentView?.layoutSubtreeIfNeeded()
        window.layoutIfNeeded()
        let scrollView = Self.find(NSScrollView.self, in: window.contentView)
        scrollView?.layoutSubtreeIfNeeded()
        return (window, scrollView!)
    }

    private static func find<T: NSView>(_ type: T.Type, in view: NSView?) -> T? {
        guard let view else { return nil }
        if let match = view as? T { return match }
        for sub in view.subviews { if let match = find(type, in: sub) { return match } }
        return nil
    }

    @Test("A free-floating world starts at the zoom that fits it")
    func startsAtFit() {
        let (window, scrollView) = host(
            ZoomableContainer(contentSize: CGSize(width: 1000, height: 500), config: ZoomConfig(maxZoom: 5)) {
                Color.red
            },
            size: CGSize(width: 500, height: 500)
        )
        defer { window.close() }
        #expect(abs(scrollView.magnification - 0.5) < 0.001)
        #expect(abs(scrollView.minMagnification - 0.5) < 0.001)
        #expect(scrollView.maxMagnification == 5)
    }

    @Test("A world shorter than the view sits in its middle")
    func centresShortWorld() {
        let (window, scrollView) = host(
            ZoomableContainer(contentSize: CGSize(width: 1000, height: 500)) { Color.red },
            size: CGSize(width: 500, height: 500)
        )
        defer { window.close() }
        // At 0.5 the world is 500 by 250 in a 500 by 500 view: 125 points
        // of margin above, so the clip's origin is -250 content points.
        let origin = scrollView.contentView.bounds.origin
        #expect(abs(origin.x) < 0.5)
        #expect(abs(origin.y - -250) < 0.5)
    }

    @Test("The drone camera pins the world's bottom to the anchor line")
    func pinsBottomToAnchor() {
        let (window, scrollView) = host(
            ZoomableContainer(
                contentSize: CGSize(width: 1200, height: 1800),
                config: ZoomConfig(maxZoom: 3, initialZoom: 1),
                hooks: ZoomHooks(bottomAnchorY: { 400 })
            ) { Color.green },
            size: CGSize(width: 600, height: 500)
        )
        defer { window.close() }
        let clip = scrollView.contentView
        // Bottom of the visible rect at the anchor (400 of 500 view points)
        // equals the world's bottom.
        let zoom = scrollView.magnification
        let worldBottomInView = (1800 - clip.bounds.origin.y) * zoom
        #expect(abs(worldBottomInView - 400) < 1)
        // A scroll upward is constrained back onto the line.
        let moved = clip.constrainBoundsRect(CGRect(origin: CGPoint(x: clip.bounds.origin.x, y: 0), size: clip.bounds.size))
        #expect(abs(moved.origin.y - clip.bounds.origin.y) < 0.5)
    }
}

#endif
