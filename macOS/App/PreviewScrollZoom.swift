import AppKit
import SwiftUI

// Register this plot for the recording window’s wheel handler.
struct PreviewScrollZoom: NSViewRepresentable {
    let plotFrame: CGRect
    let zoom: (Double, Double) -> Void

    func makeNSView(context: Context) -> ScrollRegion { ScrollRegion() }

    func updateNSView(_ view: ScrollRegion, context: Context) {
        view.plotFrame = plotFrame
        view.zoom = zoom
    }

    static func dismantleNSView(_ view: ScrollRegion, coordinator: ()) { view.unregister() }

    final class ScrollRegion: NSView {
        var plotFrame = CGRect.null
        var zoom: ((Double, Double) -> Void)?
        private static let plots = NSHashTable<ScrollRegion>.weakObjects()

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            unregister()
            if window != nil { Self.plots.add(self) }
        }

        func unregister() { Self.plots.remove(self) }

        static func handleIfOverPlot(_ event: NSEvent, at point: CGPoint, in viewport: CGRect) -> Bool {
            guard viewport.contains(point) else { return false }
            return plots.allObjects.contains { $0.handle(event, at: point) }
        }

        private func handle(_ event: NSEvent, at point: CGPoint) -> Bool {
            guard let window, window === event.window, !isHiddenOrHasHiddenAncestor,
                  plotFrame.width > 0, plotFrame.contains(point), let zoom else { return false }
            guard abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX), event.momentumPhase.isEmpty else { return true }
            let delta = Double(event.scrollingDeltaY)
            let unit = event.hasPreciseScrollingDeltas ? 0.012 : 0.18
            zoom(exp(min(1, max(-1, -delta * unit))), Double((point.x - plotFrame.minX) / plotFrame.width))
            return true
        }
    }
}
