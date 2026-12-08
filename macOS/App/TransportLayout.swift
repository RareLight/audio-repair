import SwiftUI

// Wrap whole control groups while retaining each control's identity and keyboard focus.
struct TransportLayout: Layout {
    private let spacing: CGFloat = 8

    private struct Row {
        var groups: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let rows = rows(for: sizes, width: proposal.width ?? .infinity)
        let height = rows.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: proposal.width ?? (rows.first?.width ?? 0), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        var y = bounds.minY
        for row in rows(for: sizes, width: bounds.width) {
            var x = bounds.minX
            for (position, index) in row.groups.enumerated() {
                let size = sizes[index]
                subviews[index].place(at: CGPoint(x: x, y: y + row.height / 2),
                                      anchor: .leading, proposal: ProposedViewSize(size))
                x += size.width + spacing
                if position == 0 && row.groups.count > 1 {
                    x += max(0, bounds.width - row.width)
                }
            }
            y += row.height + spacing
        }
    }

    private func rows(for sizes: [CGSize], width: CGFloat) -> [Row] {
        var result: [Row] = []
        var row = Row()
        for (index, size) in sizes.enumerated() {
            if !row.groups.isEmpty && row.width + spacing + size.width > width {
                result.append(row)
                row = Row()
            }
            row.width += row.groups.isEmpty ? size.width : spacing + size.width
            row.height = max(row.height, size.height)
            row.groups.append(index)
        }
        if !row.groups.isEmpty { result.append(row) }
        return result
    }
}
