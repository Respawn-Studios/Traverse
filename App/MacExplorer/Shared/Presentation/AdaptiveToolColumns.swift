import SwiftUI

private struct IntrinsicToolColumnLayout: Layout {
    let breakpoint: CGFloat
    private let columns: AnyLayout
    private let rows: AnyLayout

    struct Cache {
        var columns: AnyLayout.Cache
        var rows: AnyLayout.Cache
    }

    init(breakpoint: CGFloat, spacing: CGFloat) {
        self.breakpoint = breakpoint
        columns = AnyLayout(HStackLayout(alignment: .top, spacing: spacing))
        rows = AnyLayout(VStackLayout(alignment: .leading, spacing: spacing))
    }

    func makeCache(subviews: Subviews) -> Cache {
        .init(columns: columns.makeCache(subviews: subviews), rows: rows.makeCache(subviews: subviews))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        if (proposal.width ?? .infinity) < breakpoint {
            return rows.sizeThatFits(proposal: proposal, subviews: subviews, cache: &cache.rows)
        }
        return columns.sizeThatFits(proposal: proposal, subviews: subviews, cache: &cache.columns)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        if (proposal.width ?? .infinity) < breakpoint {
            rows.placeSubviews(in: bounds, proposal: proposal, subviews: subviews, cache: &cache.rows)
        } else {
            columns.placeSubviews(in: bounds, proposal: proposal, subviews: subviews, cache: &cache.columns)
        }
    }
}

/// Move the same two child trees between columns and rows. Native controls,
/// focus and chart state survive reflow. Measure and place within one pass.
struct AdaptiveToolColumns<Leading: View, Trailing: View>: View {
    enum Sizing { case content, viewport }

    let minimumWidth: CGFloat
    let sizing: Sizing
    var onArrangementChanged: ((Bool) -> Void)?
    let leading: Leading
    let trailing: Trailing
    @Environment(\.interfaceScale) private var scale

    init(minimumWidth: CGFloat, sizing: Sizing = .content,
         onArrangementChanged: ((Bool) -> Void)? = nil,
         @ViewBuilder leading: () -> Leading, @ViewBuilder trailing: () -> Trailing) {
        self.minimumWidth = minimumWidth
        self.sizing = sizing
        self.onArrangementChanged = onArrangementChanged
        self.leading = leading(); self.trailing = trailing()
    }

    private let spacing: CGFloat = 16
    private var breakpoint: CGFloat { minimumWidth * scale + spacing }

    var body: some View {
        switch sizing {
        case .content: intrinsicColumns
        case .viewport: viewportColumns
        }
    }

    private func arrangement(stacked: Bool) -> AnyLayout {
        stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: spacing))
            : AnyLayout(HStackLayout(alignment: .top, spacing: spacing))
    }

    private var viewportColumns: some View {
        GeometryReader { geometry in
            // Compute both slots in this layout pass. Native scroll views must
            // receive the same dimensions that their arrangement reserves.
            let size = geometry.size
            let stacks = size.width < breakpoint
            let width = stacks ? size.width : max(0, (size.width - spacing) / 2)
            let height = stacks ? max(0, (size.height - spacing) / 2) : size.height
            let layout = arrangement(stacked: stacks)
            layout {
                leading.frame(width: width, height: height).clipped()
                trailing.frame(width: width, height: height).clipped()
            }
            .onChange(of: stacks, initial: true) { _, value in onArrangementChanged?(value) }
        }
    }

    private var intrinsicColumns: some View {
        IntrinsicToolColumnLayout(breakpoint: breakpoint, spacing: spacing) {
            leading.frame(maxWidth: .infinity, alignment: .leading)
            trailing.frame(maxWidth: .infinity, alignment: .leading)
        }
        .onGeometryChange(for: Bool.self) { [breakpoint] in $0.size.width < breakpoint }
            action: { onArrangementChanged?($0) }
    }
}

/// Measure controls at their natural size and move them to another row when
/// needed without replacing views, losing focus or abbreviating their labels.
struct AdaptiveToolActionRows: Layout {
    var spacing: CGFloat = 12
    var rowSpacing: CGFloat = 8

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    func makeCache(subviews: Subviews) -> [CGSize] {
        subviews.map { $0.sizeThatFits(.unspecified) }
    }

    func updateCache(_ cache: inout [CGSize], subviews: Subviews) {
        cache = makeCache(subviews: subviews)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout [CGSize]) -> CGSize {
        let rows = rows(fitting: proposal.width ?? .infinity, sizes: cache)
        return CGSize(width: rows.map(\.width).max() ?? 0,
                      height: rows.reduce(0) { $0 + $1.height } + CGFloat(max(0, rows.count - 1)) * rowSpacing)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout [CGSize]) {
        var y = bounds.minY
        for row in rows(fitting: bounds.width, sizes: cache) {
            var x = bounds.maxX - row.width
            for index in row.indices {
                let size = cache[index]
                subviews[index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2),
                    anchor: .topLeading, proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + rowSpacing
        }
    }

    private func rows(fitting width: CGFloat, sizes: [CGSize]) -> [Row] {
        var rows: [Row] = [], row = Row()
        for (index, size) in sizes.enumerated() {
            if !row.indices.isEmpty, row.width + spacing + size.width > width {
                rows.append(row)
                row = Row()
            }
            if !row.indices.isEmpty { row.width += spacing }
            row.indices.append(index)
            row.width += size.width
            row.height = max(row.height, size.height)
        }
        if !row.indices.isEmpty { rows.append(row) }
        return rows
    }
}
