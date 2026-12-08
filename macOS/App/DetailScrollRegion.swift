import AppKit
import SwiftUI

/// Route the wheel to the visible plot under the pointer or to the recording’s scroll view.
struct DetailScrollRegion: NSViewRepresentable {
    let viewportFrame: CGRect
    let inspector: InspectorTarget?

    func makeNSView(context: Context) -> Region { Region() }

    func updateNSView(_ view: Region, context: Context) {
        view.viewportFrame = viewportFrame
        view.inspector = inspector
    }

    static func dismantleNSView(_ view: Region, coordinator: ()) { view.stopMonitoring() }

    @MainActor final class InspectorTarget {
        weak var view: NSView?

        func contains(_ event: NSEvent) -> Bool {
            guard let view, view.window === event.window, !view.isHiddenOrHasHiddenAncestor else { return false }
            return view.visibleRect.contains(view.convert(event.locationInWindow, from: nil))
        }
    }

    struct InspectorViewport: NSViewRepresentable {
        let target: InspectorTarget

        func makeNSView(context: Context) -> NSView { Viewport() }
        func updateNSView(_ view: NSView, context: Context) { target.view = view }

        private final class Viewport: NSView {
            override func hitTest(_ point: NSPoint) -> NSView? { nil }
        }
    }

    final class Region: NSView {
        var viewportFrame = CGRect.null
        var inspector: InspectorTarget?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                let handled = MainActor.assumeIsolated { self?.route(event) == true }
                return handled ? nil : event
            }
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func route(_ event: NSEvent) -> Bool {
            guard let window, window.isKeyWindow, event.window === window, !isHiddenOrHasHiddenAncestor,
                  let scroll = enclosingScrollView else { return false }
            if inspector?.contains(event) == true { return false }
            if let content = window.contentView {
                let local = content.convert(event.locationInWindow, from: nil)
                let point = CGPoint(x: local.x - content.bounds.minX,
                                    y: content.isFlipped ? local.y - content.bounds.minY : content.bounds.maxY - local.y)
                if PreviewScrollZoom.ScrollRegion.handleIfOverPlot(event, at: point, in: viewportFrame) { return true }
            }
            guard abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX),
                  let document = scroll.documentView,
                  document.frame.height > scroll.contentView.bounds.height - scroll.contentInsets.top - scroll.contentInsets.bottom
            else { return false }
            let viewport = scroll.contentView
            let points = event.hasPreciseScrollingDeltas ? 1.0 : 12.0
            let direction = viewport.isFlipped ? -1.0 : 1.0
            let proposed = viewport.bounds.offsetBy(dx: 0, dy: event.scrollingDeltaY * points * direction)
            let origin = viewport.constrainBoundsRect(proposed).origin
            guard origin != viewport.bounds.origin else { return false }
            viewport.scroll(to: origin)
            scroll.reflectScrolledClipView(viewport)
            return true
        }
    }
}
