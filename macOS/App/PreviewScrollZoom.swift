import AppKit
import SwiftUI

// Observe only scroll events over this plot. SwiftUI still handles clicking and scrubbing.
struct PreviewScrollZoom: NSViewRepresentable {
    let zoom: (Double, Double) -> Void

    func makeNSView(context: Context) -> ScrollRegion { ScrollRegion() }

    func updateNSView(_ view: ScrollRegion, context: Context) { view.zoom = zoom }

    static func dismantleNSView(_ view: ScrollRegion, coordinator: ()) { view.stopMonitoring() }

    final class ScrollRegion: NSView {
        var zoom: ((Double, Double) -> Void)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                let consumed = MainActor.assumeIsolated {
                    guard let self else { return false }
                    return self.handle(event)
                }
                return consumed ? nil : event
            }
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func handle(_ event: NSEvent) -> Bool {
            guard let window, window === event.window, !isHiddenOrHasHiddenAncestor,
                  bounds.width > 0, let zoom else { return false }
            let point = convert(event.locationInWindow, from: nil)
            guard visibleRect.contains(point), abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX) else { return false }
            guard event.momentumPhase.isEmpty else { return true }
            let delta = Double(event.scrollingDeltaY)
            let unit = event.hasPreciseScrollingDeltas ? 0.012 : 0.18
            zoom(exp(min(1, max(-1, -delta * unit))), Double(point.x / bounds.width))
            return true
        }
    }
}
