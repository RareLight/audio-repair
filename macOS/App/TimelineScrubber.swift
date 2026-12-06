import AudioRepairCore
import SwiftUI

struct TimelineScrubber: View {
    let title: String
    let duration: Double
    let position: Double
    let step: Double
    let display: AudioVisualizationMode?
    let compact: Bool
    let image: CGImage?
    let highlightedRange: ClosedRange<Double>?
    let availability: String?
    var progress: TimelineArtwork.Progress? = nil
    var zoomResetID: Passage? = nil
    let seek: (Double) -> Void
    @State private var drag: Double?
    @State private var zoom = PreviewZoom()
    @State private var plotWidth: CGFloat = 0
    @Environment(\.displayScale) private var displayScale

    private var shown: Double { min(duration, max(0, drag ?? position)) }
    private var viewportPixels: Int { max(1, Int((plotWidth * displayScale).rounded())) }
    private var minimumSpan: Double {
        guard plotWidth > 0, let image else { return 1 / PreviewZoom.maximumMagnification }
        return PreviewZoom.nativeSpan(viewportPixels: viewportPixels, sourcePixels: image.width)
    }
    private var visibleZoom: PreviewZoom {
        guard plotWidth > 0, let image else { return zoom }
        return zoom.pixelAligned(sourcePixels: image.width, viewportPixels: viewportPixels)
    }
    private var remainingLabel: String? {
        guard let seconds = progress?.remainingSeconds else { return nil }
        return seconds < 1 ? "Less than 1 s remaining" : "About \(Int(ceil(seconds))) s remaining"
    }

    private var plotHint: String {
        if let availability {
            return [availability, remainingLabel].compactMap { $0 }.joined(separator: ". ")
        }
        return "Use the left and right arrow keys to scrub. Scroll over the plot to zoom."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if display == nil {
                Slider(value: Binding(get: { shown }, set: { value in
                    if drag == nil { seek(value) } else { drag = value }
                }), in: 0...max(0.01, duration)) { editing in
                    if editing { drag = shown }
                    else if let drag { self.drag = nil; seek(drag) }
                }
                .accessibilityLabel(title)
                .accessibilityValue(TimeLabel.format(shown, tenths: step < 1))
                if let highlightedRange {
                    GeometryReader { geometry in
                        Capsule().fill(Color.accentColor)
                            .frame(width: max(3, geometry.size.width *
                                (ratio(highlightedRange.upperBound) - ratio(highlightedRange.lowerBound))))
                            .offset(x: geometry.size.width * ratio(highlightedRange.lowerBound))
                    }
                    .frame(height: 2)
                    .padding(.horizontal, 8)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            } else {
                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 5).fill(.quaternary)
                        if let image {
                            plot(image)
                            .accessibilityHidden(true)
                        }
                        if let availability {
                            VStack(spacing: 4) {
                                Text(availability)
                                if let progress {
                                    ProgressView(value: progress.fraction)
                                        .frame(width: 106)
                                    if let remainingLabel { Text(remainingLabel) }
                                }
                            }
                                .font(.caption).padding(5)
                                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4))
                                .frame(width: geometry.size.width)
                                .allowsHitTesting(false)
                        }
                        let playhead = visibleZoom.location(of: ratio(shown))
                        if (0...1).contains(playhead) {
                            Rectangle().fill(.white).shadow(color: .black, radius: 1)
                                .frame(width: 2).offset(x: max(0, (geometry.size.width - 2) * playhead))
                        }
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height, alignment: .leading)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                    .background { PreviewScrollZoom { factor, anchor in changeZoom(by: factor, at: anchor) } }
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                        drag = time(at: value.location.x, width: geometry.size.width)
                    }.onEnded { value in
                        drag = nil
                        seek(time(at: value.location.x, width: geometry.size.width))
                    })
                    .onChange(of: geometry.size.width, initial: true) { _, width in plotWidth = width }
                }
                .frame(height: display == .spectrogram ? (compact ? 144 : 232) : (compact ? 104 : 168))
                .focusable()
                .onKeyPress(.leftArrow) { adjust(-step); return .handled }
                .onKeyPress(.rightArrow) { adjust(step); return .handled }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(title)
                .accessibilityIdentifier(image == nil ? "preview-plot-pending" : "preview-plot-ready")
                .accessibilityValue(TimeLabel.format(shown, tenths: step < 1))
                .accessibilityHint(plotHint)
                .help("Click or drag to scrub. Scroll over the plot to zoom around the pointer.")
                .accessibilityAction(named: Text("Zoom In")) { changeZoom(by: 0.5, at: 0.5) }
                .accessibilityAction(named: Text("Zoom Out")) { changeZoom(by: 2, at: 0.5) }
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: adjust(step)
                    case .decrement: adjust(-step)
                    @unknown default: break
                    }
                }
            }
            if display != nil, visibleZoom.span < 1 {
                HStack {
                    Text("\(TimeLabel.format(duration * visibleZoom.start, tenths: true))–\(TimeLabel.format(duration * (visibleZoom.start + visibleZoom.span), tenths: true))")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Spacer()
                    Button("Reset Zoom") { zoom = PreviewZoom() }
                        .controlSize(.small)
                        .help("Show the full preview passage")
                }
            }
            HStack {
                Text(TimeLabel.format(shown, padded: true, tenths: step < 1))
                if display == .spectrogram, image != nil, !compact {
                    Spacer()
                    Text("40 Hz–20 kHz")
                }
                Spacer()
                Text(TimeLabel.format(duration, padded: true))
            }
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            .accessibilityHidden(true)
        }
        .disabled(duration <= 0)
        .onChange(of: zoomResetID) { zoom = PreviewZoom(); drag = nil }
    }

    private func plot(_ image: CGImage) -> some View {
        let zoom = visibleZoom
        let oneToOne = plotWidth > 0 && abs(zoom.span - minimumSpan) < 1e-9 && viewportPixels <= image.width
        // Keep close-up detail even when a scroll gesture stops just short of the native pixel grid.
        let closeUp = display == .spectrogram && plotWidth > 0
            && zoom.span * Double(image.width) <= Double(viewportPixels) * 1.125
        let start = CGFloat(image.width) * zoom.start
        let first = Int(oneToOne ? start.rounded() : floor(start))
        let last = min(image.width, Int(ceil(start + CGFloat(image.width) * zoom.span)))
        return Canvas { context, size in
            guard last > first else { return }
            let count = oneToOne ? min(viewportPixels, image.width - first) : last - first
            let bounds = CGRect(x: first, y: 0, width: count, height: image.height)
            guard let crop = image.cropping(to: bounds) else { return }
            let scale = oneToOne ? 1 / displayScale : size.width / (CGFloat(image.width) * zoom.span)
            let target = CGRect(x: oneToOne ? 0 : (CGFloat(first) - start) * scale,
                                y: 0, width: CGFloat(crop.width) * scale, height: size.height)
            let interpolation: Image.Interpolation = oneToOne || closeUp ? .none : .high
            context.draw(Image(decorative: crop, scale: displayScale).interpolation(interpolation), in: target)
        }
    }

    private func changeZoom(by factor: Double, at anchor: Double) {
        zoom = visibleZoom
        zoom.change(by: factor, at: anchor, minimumSpan: minimumSpan)
    }

    private func ratio(_ value: Double) -> Double { min(1, max(0, value / max(duration, 0.01))) }
    private func time(at x: CGFloat, width: CGFloat) -> Double { duration * visibleZoom.fraction(at: x / max(1, width)) }
    private func adjust(_ delta: Double) { seek(min(duration, max(0, shown + delta))) }
}
