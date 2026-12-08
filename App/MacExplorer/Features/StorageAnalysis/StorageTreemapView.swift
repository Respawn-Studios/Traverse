import SwiftUI

struct TreemapNode: Identifiable {
    let id: String
    let label: String
    let bytes: Int64
    let color: Color
    let url: URL?
    let isDirectory: Bool
    let fileCount: Int
    let children: [TreemapNode]

    init(
        id: String,
        label: String,
        bytes: Int64,
        color: Color,
        url: URL?,
        isDirectory: Bool = false,
        fileCount: Int = 1,
        children: [TreemapNode] = []
    ) {
        self.id = id
        self.label = label
        self.bytes = bytes
        self.color = color
        self.url = url
        self.isDirectory = isDirectory
        self.fileCount = fileCount
        self.children = children
    }
}

/// WizTree-inspired squarified cushion treemap rendered in native SwiftUI Canvas.
struct StorageTreemapView: View {
    let nodes: [TreemapNode]
    var onHover: ((TreemapNode?) -> Void)? = nil
    let onSelect: (TreemapNode) -> Void

    @State private var hoveredID: String?

    private struct PlacedRect: Identifiable {
        let id: String
        let node: TreemapNode
        let rect: CGRect
    }

    var body: some View {
        GeometryReader { geo in
            let placed = layout(nodes: nodes.filter { $0.bytes > 0 }.sorted { $0.bytes > $1.bytes },
                                in: CGRect(origin: .zero, size: geo.size))
            ZStack(alignment: .topLeading) {
                Canvas { context, _ in
                    for item in placed {
                        let inset = item.rect.insetBy(dx: 1.5, dy: 1.5)
                        guard inset.width > 2, inset.height > 2 else { continue }
                        let path = Path(roundedRect: inset, cornerRadius: 4)
                        let isHovered = hoveredID == item.id
                        let gradient = Gradient(colors: [
                            item.node.color.opacity(isHovered ? 0.94 : 0.80),
                            item.node.color.opacity(isHovered ? 0.68 : 0.52)
                        ])
                        context.fill(
                            path,
                            with: .linearGradient(gradient, startPoint: inset.origin, endPoint: CGPoint(x: inset.maxX, y: inset.maxY))
                        )
                        context.stroke(path, with: .color(isHovered ? .white.opacity(0.92) : .black.opacity(0.25)), lineWidth: isHovered ? 1.5 : 0.75)
                    }
                }
                ForEach(placed) { item in
                    let inset = item.rect.insetBy(dx: 4, dy: 4)
                    if inset.width > 54, inset.height > 26 {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.node.label)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            if inset.height > 40 {
                                Text(ByteCountFormatter.string(fromByteCount: item.node.bytes, countStyle: .file))
                                    .font(.system(size: 10))
                                    .foregroundStyle(.white.opacity(0.88))
                                    .lineLimit(1)
                            }
                        }
                        .frame(width: inset.width, height: inset.height, alignment: .topLeading)
                        .offset(x: inset.minX, y: inset.minY)
                        .allowsHitTesting(false)
                    }
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let pt):
                    let hit = placed.first(where: { $0.rect.contains(pt) })?.node
                    if hoveredID != hit?.id {
                        hoveredID = hit?.id
                        onHover?(hit)
                    }
                case .ended:
                    hoveredID = nil
                    onHover?(nil)
                }
            }
            .onTapGesture { location in
                if let hit = placed.first(where: { $0.rect.contains(location) }) {
                    onSelect(hit.node)
                }
            }
        }
    }

    private func layout(nodes: [TreemapNode], in bounds: CGRect) -> [PlacedRect] {
        guard !nodes.isEmpty, bounds.width > 4, bounds.height > 4 else { return [] }
        let total = Double(nodes.reduce(0) { $0 + max(0, $1.bytes) })
        guard total > 0 else { return [] }
        var out: [PlacedRect] = []
        slice(nodes: nodes[...], total: total, rect: bounds, into: &out)
        return out
    }

    private func slice(nodes: ArraySlice<TreemapNode>, total: Double, rect: CGRect, into out: inout [PlacedRect]) {
        guard !nodes.isEmpty else { return }
        if nodes.count == 1, let single = nodes.first {
            out.append(PlacedRect(id: single.id, node: single, rect: rect))
            return
        }
        var sum = 0.0
        var split = nodes.startIndex
        let half = total * 0.5
        while split < nodes.endIndex - 1 {
            sum += Double(nodes[split].bytes)
            split += 1
            if sum >= half { break }
        }
        let ratio = max(0.05, min(0.95, sum / total))
        let firstRect: CGRect
        let secondRect: CGRect
        if rect.width >= rect.height {
            let w = rect.width * ratio
            firstRect = CGRect(x: rect.minX, y: rect.minY, width: w, height: rect.height)
            secondRect = CGRect(x: rect.minX + w, y: rect.minY, width: rect.width - w, height: rect.height)
        } else {
            let h = rect.height * ratio
            firstRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: h)
            secondRect = CGRect(x: rect.minX, y: rect.minY + h, width: rect.width, height: rect.height - h)
        }
        slice(nodes: nodes[nodes.startIndex..<split], total: sum, rect: firstRect, into: &out)
        slice(nodes: nodes[split..<nodes.endIndex], total: total - sum, rect: secondRect, into: &out)
    }
}

/// DaisyDisk-inspired concentric multi-ring sunburst visualization supporting
/// 2 concentric rings (immediate children + nested subdirectories) with hover & drill-down.
struct StorageSunburstView: View {
    let nodes: [TreemapNode]
    let centerTitle: String
    let centerSubtitle: String
    var onHover: ((TreemapNode?) -> Void)? = nil
    let onSelect: (TreemapNode) -> Void

    @State private var hoveredID: String?

    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            let center = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            let hasNested = nodes.contains { !$0.children.isEmpty }
            let ring1Inner = side * 0.20
            let ring1Outer = hasNested ? side * 0.34 : side * 0.46
            let ring2Inner = ring1Outer + 2
            let ring2Outer = side * 0.47
            let total = Double(nodes.reduce(0) { $0 + max(0, $1.bytes) })
            let ring1Arcs = buildArcs(nodes: nodes, total: total, startDeg: -90.0, spanDeg: 360.0, inner: ring1Inner, outer: ring1Outer, depth: 0)
            let ring2Arcs: [ArcSlice] = hasNested ? ring1Arcs.flatMap { parentArc -> [ArcSlice] in
                let parentSpan = parentArc.end.degrees - parentArc.start.degrees
                guard parentSpan >= 4.0, !parentArc.node.children.isEmpty else { return [] }
                let childTotal = Double(parentArc.node.children.reduce(0) { $0 + max(0, $1.bytes) })
                return buildArcs(
                    nodes: parentArc.node.children,
                    total: max(childTotal, Double(parentArc.node.bytes)),
                    startDeg: parentArc.start.degrees,
                    spanDeg: parentSpan,
                    inner: ring2Inner,
                    outer: ring2Outer,
                    depth: 1
                )
            } : []
            let allArcs = ring1Arcs + ring2Arcs

            ZStack {
                Canvas { context, _ in
                    for arc in allArcs {
                        let isHovered = hoveredID == arc.node.id
                        let hoverExpansion: CGFloat = (arc.depth == 0 && hasNested) ? 1.2 : 3.5
                        var path = Path()
                        path.addArc(center: center, radius: isHovered ? arc.outer + hoverExpansion : arc.outer,
                                    startAngle: arc.start, endAngle: arc.end, clockwise: false)
                        path.addArc(center: center, radius: arc.inner,
                                    startAngle: arc.end, endAngle: arc.start, clockwise: true)
                        path.closeSubpath()
                        let baseOpacity: Double = arc.depth == 0 ? 0.80 : 0.62
                        context.fill(path, with: .color(arc.node.color.opacity(isHovered ? 0.96 : baseOpacity)))
                        context.stroke(path, with: .color(.black.opacity(0.22)), lineWidth: 0.9)
                    }
                }
                VStack(spacing: 2) {
                    if let hovered = allArcs.first(where: { $0.node.id == hoveredID }) {
                        Text(hovered.node.label)
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                        Text(ByteCountFormatter.string(fromByteCount: hovered.node.bytes, countStyle: .file))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    } else {
                        Text(centerTitle)
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                        Text(centerSubtitle)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: ring1Inner * 1.8)
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let pt):
                    let hit = hitTest(point: pt, center: center, arcs: allArcs)
                    if hoveredID != hit?.id {
                        hoveredID = hit?.id
                        onHover?(hit)
                    }
                case .ended:
                    hoveredID = nil
                    onHover?(nil)
                }
            }
            .onTapGesture { pt in
                if let hit = hitTest(point: pt, center: center, arcs: allArcs) {
                    onSelect(hit)
                }
            }
        }
    }

    private struct ArcSlice {
        let node: TreemapNode
        let start: Angle
        let end: Angle
        let inner: CGFloat
        let outer: CGFloat
        let depth: Int
    }

    private func buildArcs(
        nodes: [TreemapNode],
        total: Double,
        startDeg: Double,
        spanDeg: Double,
        inner: CGFloat,
        outer: CGFloat,
        depth: Int
    ) -> [ArcSlice] {
        guard total > 0, spanDeg > 0.5 else { return [] }
        let positive = nodes.filter { $0.bytes > 0 }
        guard !positive.isEmpty else { return [] }
        let limitDeg = startDeg + spanDeg
        var current = startDeg
        var slices: [ArcSlice] = []
        for node in positive {
            let remaining = limitDeg - current
            guard remaining > 0.35 else { break }
            let rawSweep = (Double(node.bytes) / total) * spanDeg
            let sweep = min(remaining, max(0.75, rawSweep))
            let start = Angle(degrees: current)
            let end = Angle(degrees: current + sweep)
            current += sweep
            slices.append(ArcSlice(node: node, start: start, end: end, inner: inner, outer: outer, depth: depth))
        }
        return slices
    }

    private func hitTest(point: CGPoint, center: CGPoint, arcs: [ArcSlice]) -> TreemapNode? {
        let dx = point.x - center.x
        let dy = point.y - center.y
        let dist = hypot(dx, dy)
        var deg = atan2(dy, dx) * 180.0 / .pi
        if deg < -90 { deg += 360 }
        let maxDepth = arcs.map(\.depth).max() ?? 0
        return arcs.first(where: {
            let outerAllowance: CGFloat = ($0.depth == maxDepth) ? 4 : 0
            return dist >= $0.inner && dist <= ($0.outer + outerAllowance) && deg >= $0.start.degrees && deg <= $0.end.degrees
        })?.node
    }
}
