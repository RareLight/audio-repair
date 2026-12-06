public struct PreviewZoom: Equatable, Sendable {
    public static let maximumMagnification = 8.0
    public private(set) var start = 0.0
    public private(set) var span = 1.0

    public init() {}

    public mutating func change(by factor: Double, at anchor: Double,
                                minimumSpan: Double = 1 / Self.maximumMagnification) {
        guard factor.isFinite, factor > 0, anchor.isFinite else { return }
        let anchor = min(1, max(0, anchor))
        let nextSpan = min(1, max(minimumSpan, span * factor))
        start = min(1 - nextSpan, max(0, fraction(at: anchor) - anchor * nextSpan))
        span = nextSpan
    }

    public func fraction(at location: Double) -> Double { start + span * min(1, max(0, location)) }

    public func location(of fraction: Double) -> Double { (fraction - start) / span }

    public static func nativeSpan(viewportPixels: Int, sourcePixels: Int) -> Double {
        min(1, Double(max(1, viewportPixels)) / Double(max(1, sourcePixels)))
    }

    public func pixelAligned(sourcePixels: Int, viewportPixels: Int) -> Self {
        let minimum = Self.nativeSpan(viewportPixels: viewportPixels, sourcePixels: sourcePixels)
        var adjusted = self
        adjusted.change(by: 1, at: 0.5, minimumSpan: minimum)
        if abs(adjusted.span - minimum) < 1e-9 {
            let width = Double(max(1, sourcePixels))
            adjusted.start = min(max(0, width - Double(viewportPixels)), (adjusted.start * width).rounded()) / width
        }
        return adjusted
    }
}
