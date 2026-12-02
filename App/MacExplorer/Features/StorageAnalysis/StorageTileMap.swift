import SwiftUI

/// A bounded, area-proportional view of one completed chart level. The layout
/// never reads a catalog or uses a filesystem path as a navigation target.
struct StorageTileMapLayout {
    struct Tile: Identifiable {
        let id: Int
        let rect: CGRect
    }

    let tiles: [Tile]

    init(bytes: [UInt64?], size: CGSize) {
        // Largest Files can show 32 ranked rows plus their recorded remainder.
        guard bytes.count <= 33, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { tiles = []; return }
        let ordered = bytes.enumerated().compactMap { index, value -> (index: Int, bytes: UInt64)? in
            guard let value, value > 0 else { return nil }
            return (index, value)
        }.sorted { $0.bytes == $1.bytes ? $0.index < $1.index : $0.bytes > $1.bytes }
        guard let largest = ordered.first?.bytes else { tiles = []; return }
        let weights = ordered.map { CGFloat(Double($0.bytes) / Double(largest)) }
        var result: [Tile] = []

        func split(_ range: Range<Int>, total: CGFloat, rect: CGRect) {
            guard rect.width > 0, rect.height > 0 else { return }
            if range.count == 1 {
                result.append(.init(id: ordered[range.lowerBound].index, rect: rect))
                return
            }

            let half = total / 2
            var middle = range.lowerBound + 1
            var firstTotal = weights[range.lowerBound]
            while middle < range.upperBound - 1 {
                let next = firstTotal + weights[middle]
                guard abs(next - half) < abs(firstTotal - half) else { break }
                firstTotal = next
                middle += 1
            }
            let fraction = min(1, firstTotal / total)
            var first = rect, second = rect
            if rect.width >= rect.height {
                first.size.width = rect.width * fraction
                second.origin.x = first.maxX
                second.size.width = max(0, rect.maxX - first.maxX)
            } else {
                first.size.height = rect.height * fraction
                second.origin.y = first.maxY
                second.size.height = max(0, rect.maxY - first.maxY)
            }
            split(range.lowerBound..<middle, total: firstTotal, rect: first)
            split(middle..<range.upperBound, total: weights[middle..<range.upperBound].reduce(0, +), rect: second)
        }

        split(weights.indices, total: weights.reduce(0, +), rect: CGRect(origin: .zero, size: size))
        tiles = result
    }
}

struct StorageTileMap: View {
    let slices: [StorageChartSlice]
    var selectedTile: Int? = nil
    var actionHint = "Open breakdown"
    var accessibilityName = "Area by observed size. Use the adjacent list for exact sizes and navigation."
    var accessibilityID = "storage-size-map"
    let onOpen: (Int) -> Void
    @State private var hovered: Int?

    var body: some View {
        GeometryReader { geometry in
            let layout = StorageTileMapLayout(bytes: slices.map(\.bytes), size: geometry.size)
            if layout.tiles.isEmpty {
                Text("No observed sizes to map.")
                    .interfaceFont(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ZStack(alignment: .topLeading) {
                    ForEach(layout.tiles) { tile in
                        let slice = slices[tile.id]
                        let gap = min(1.5, min(tile.rect.width, tile.rect.height) * 0.12)
                        let inset = tile.rect.insetBy(dx: gap, dy: gap)
                        let help = "\(slice.title) · \(slice.amount)" + (slice.canOpen ? " · " + actionHint : "")
                        Group {
                            if slice.canOpen {
                                Button { onOpen(tile.id) } label: {
                                    surface(slice, size: inset.size, highlighted: selectedTile == tile.id || hovered == tile.id)
                                }
                                    .buttonStyle(.plain)
                            } else { surface(slice, size: inset.size, highlighted: false) }
                        }
                        .frame(width: inset.width, height: inset.height)
                        .offset(x: inset.minX, y: inset.minY)
                        .help(help)
                        .onHover { inside in
                            if inside { hovered = tile.id }
                            else if hovered == tile.id { hovered = nil }
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityName)
        .accessibilityIdentifier(accessibilityID)
        .onChange(of: slices.map(\.id)) { _, _ in hovered = nil }
    }

    private func surface(_ slice: StorageChartSlice, size: CGSize, highlighted: Bool) -> some View {
        let tint = slice.tint
        let luminance = 0.213 * tint.red + 0.715 * tint.green + 0.072 * tint.blue
        let ink: Color = luminance >= 0.56 ? .black : .white
        let shape = RoundedRectangle(cornerRadius: min(8, min(size.width, size.height) * 0.18))
        return ZStack(alignment: .topLeading) {
            shape.fill(Color(nsColor: tint.nsColor).gradient)
            shape.strokeBorder(ink.opacity(highlighted ? 0.72 : 0.22), lineWidth: highlighted ? 1.5 : 0.75)
            if size.width >= InterfaceMetrics.points(64), size.height >= InterfaceMetrics.points(29) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(slice.title).interfaceFont(.caption.weight(.semibold)).lineLimit(1)
                    if size.height >= InterfaceMetrics.points(45) {
                        Text(slice.amount).interfaceFont(.caption2).monospacedDigit().lineLimit(1)
                    }
                }.foregroundStyle(ink).padding(7)
            }
        }.frame(width: size.width, height: size.height).contentShape(shape).clipped()
    }
}
