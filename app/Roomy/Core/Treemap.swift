import CoreGraphics

/// Squarified treemap layout (Bruls, Huizing and van Wijk): rectangles whose
/// areas match the sizes, kept close to square so they're easy to compare.
enum Treemap {
    /// One rectangle per size, in the same order. Sizes of zero or less, and
    /// everything when the frame is empty, get `.zero`.
    static func layout(_ sizes: [Int64], in rect: CGRect) -> [CGRect] {
        var out = Array(repeating: CGRect.zero, count: sizes.count)
        let total = sizes.reduce(0) { $0 + max($1, 0) }
        guard total > 0, rect.width > 0, rect.height > 0 else { return out }

        let scale = Double(rect.width * rect.height) / Double(total)
        let items = sizes.indices
            .filter { sizes[$0] > 0 }
            .sorted { sizes[$0] > sizes[$1] }
            .map { (index: $0, area: Double(sizes[$0]) * scale) }

        var free = rect
        var row: [(index: Int, area: Double)] = []
        var i = 0
        while i < items.count {
            let side = Double(min(free.width, free.height))
            let next = row + [items[i]]
            if row.isEmpty || worst(next, side: side) <= worst(row, side: side) {
                row = next
                i += 1
            } else {
                free = place(row, in: free, into: &out)
                row = []
            }
        }
        if !row.isEmpty { _ = place(row, in: free, into: &out, last: true) }
        return out
    }

    /// The worst aspect ratio in a row laid along a side of this length.
    private static func worst(_ row: [(index: Int, area: Double)], side: Double) -> Double {
        let s = row.reduce(0) { $0 + $1.area }
        guard s > 0, side > 0 else { return .infinity }
        let big = row.map(\.area).max()!, small = row.map(\.area).min()!
        let w2 = side * side
        return max(w2 * big / (s * s), (s * s) / (w2 * small))
    }

    /// Lay a row along the shorter side of `free`; returns what's left.
    /// The last row takes the whole remaining rect, so rounding never leaves a gap.
    private static func place(_ row: [(index: Int, area: Double)], in free: CGRect,
                              into out: inout [CGRect], last: Bool = false) -> CGRect {
        let s = row.reduce(0) { $0 + $1.area }
        let horizontal = free.width >= free.height  // row is a column on the left
        let length = Double(horizontal ? free.height : free.width)
        let thick = last ? Double(horizontal ? free.width : free.height) : s / length
        var offset = 0.0
        for (n, item) in row.enumerated() {
            let along = n == row.count - 1 ? length - offset : item.area / thick
            out[item.index] = horizontal
                ? CGRect(x: free.minX, y: free.minY + offset, width: thick, height: along)
                : CGRect(x: free.minX + offset, y: free.minY, width: along, height: thick)
            offset += along
        }
        return horizontal
            ? CGRect(x: free.minX + thick, y: free.minY, width: max(Double(free.width) - thick, 0), height: free.height)
            : CGRect(x: free.minX, y: free.minY + thick, width: free.width, height: max(Double(free.height) - thick, 0))
    }
}

/// One block of the Space Map picture.
struct TreemapTile: Identifiable, Equatable {
    let node: MapNode
    /// The top-level block this one is drawn inside (nil for top-level).
    let parent: MapNode?
    let rect: CGRect
    var id: String { node.id }
}

extension Treemap {
    /// Top-level blocks for `nodes`, each with its own contents inside below
    /// a title strip when it's a folder and there's room (two levels).
    static func tiles(_ nodes: [MapNode], in size: CGSize) -> [TreemapTile] {
        var out: [TreemapTile] = []
        let rects = layout(nodes.map(\.bytes), in: CGRect(origin: .zero, size: size))
        for (node, rect) in zip(nodes, rects) where rect.width > 0 && rect.height > 0 {
            out.append(TreemapTile(node: node, parent: nil, rect: rect))
            let inner = CGRect(x: rect.minX + 2, y: rect.minY + 18, width: rect.width - 4, height: rect.height - 20)
            guard node.canOpen, rect.width >= 60, rect.height >= 40, inner.width > 0, inner.height > 0 else { continue }
            let kids = layout(node.children.map(\.bytes), in: inner)
            for (child, r) in zip(node.children, kids) where r.width > 0 && r.height > 0 {
                out.append(TreemapTile(node: child, parent: node, rect: r))
            }
        }
        return out
    }
}

/// Lays out once per map and size, not on every hover. Keyed on the nodes
/// themselves, so a new map with the same folders is laid out again.
final class TreemapCache {
    private var nodes: [MapNode]?
    private var size: CGSize = .zero
    private var tiles: [TreemapTile] = []

    func tiles(for nodes: [MapNode], size: CGSize) -> [TreemapTile] {
        if nodes != self.nodes || size != self.size {
            self.nodes = nodes
            self.size = size
            tiles = Treemap.tiles(nodes, in: size)
        }
        return tiles
    }
}

extension MapNode {
    /// Only a real folder gets the "what is this?" panel; a file, a group
    /// ("Smaller items"), an app or your own library gets plain facts.
    var opensInsight: Bool { kind == .folder }
}
