import SwiftUI

// Two control groups share a row when they fit. Keeping the same subviews also keeps keyboard focus.
struct TransportLayout: Layout {
    private let horizontalSpacing: CGFloat = 8
    private let verticalSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        guard sizes.count == 2 else { return .zero }
        let combinedWidth = sizes[0].width + horizontalSpacing + sizes[1].width
        let width = proposal.width ?? combinedWidth
        let height = width >= combinedWidth ? max(sizes[0].height, sizes[1].height)
            : sizes[0].height + verticalSpacing + sizes[1].height
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        guard sizes.count == 2 else { return }
        if bounds.width >= sizes[0].width + horizontalSpacing + sizes[1].width {
            subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: .unspecified)
            subviews[1].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: .unspecified)
        } else {
            subviews[0].place(at: bounds.origin, anchor: .topLeading, proposal: .unspecified)
            subviews[1].place(at: CGPoint(x: bounds.minX, y: bounds.minY + sizes[0].height + verticalSpacing),
                              anchor: .topLeading, proposal: .unspecified)
        }
    }
}
