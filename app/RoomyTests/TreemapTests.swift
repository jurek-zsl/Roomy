import CoreGraphics
import Testing

private func area(_ r: CGRect) -> Double { Double(r.width * r.height) }

@Test func treemapAreasAreProportional() {
    let sizes: [Int64] = [6, 6, 4, 3, 2, 2, 1]
    let rects = Treemap.layout(sizes, in: CGRect(x: 0, y: 0, width: 600, height: 400))
    #expect(rects.count == sizes.count)
    for (s, r) in zip(sizes, rects) {
        let want = Double(s) / 24 * 240_000
        #expect(abs(area(r) - want) / want < 0.005, "size \(s): \(area(r)) vs \(want)")
    }
}

@Test func treemapRectsStayInsideAndDontOverlap() {
    let frame = CGRect(x: 10, y: 20, width: 600, height: 400)
    let rects = Treemap.layout([6, 6, 4, 3, 2, 2, 1], in: frame)
    for r in rects {
        #expect(r.minX >= frame.minX - 0.01 && r.maxX <= frame.maxX + 0.01)
        #expect(r.minY >= frame.minY - 0.01 && r.maxY <= frame.maxY + 0.01)
    }
    for i in rects.indices {
        for j in rects.indices where j > i {
            #expect(area(rects[i].intersection(rects[j])) < 0.01, "\(i) overlaps \(j)")
        }
    }
}

@Test func treemapSingleItemFillsTheFrame() {
    let frame = CGRect(x: 0, y: 0, width: 300, height: 200)
    #expect(Treemap.layout([42], in: frame) == [frame])
}

@Test func treemapZeroSizesAndEmptyFrame() {
    let rects = Treemap.layout([0, 5], in: CGRect(x: 0, y: 0, width: 100, height: 100))
    #expect(rects[0] == .zero)
    #expect(abs(area(rects[1]) - 10_000) < 0.01)
    #expect(Treemap.layout([3, 4], in: .zero) == [.zero, .zero])
    #expect(Treemap.layout([], in: CGRect(x: 0, y: 0, width: 10, height: 10)).isEmpty)
    #expect(Treemap.layout([0, 0], in: CGRect(x: 0, y: 0, width: 10, height: 10)) == [.zero, .zero])
}

@Test func treemapAspectRatiosStayReasonable() {
    let rects = Treemap.layout((1...20).map(Int64.init), in: CGRect(x: 0, y: 0, width: 800, height: 500))
    for r in rects {
        let ratio = max(r.width / r.height, r.height / r.width)
        #expect(ratio < 6, "\(r)")
    }
}

private func node(_ name: String, _ bytes: Int64, kind: MapKind = .folder, _ kids: [MapNode] = []) -> MapNode {
    MapNode(path: "/h/\(name)", name: name, kind: kind, bytes: bytes, cleanable: 0, children: kids)
}

@Test func treemapCacheRedrawsANewMapWithTheSameFolders() {
    let cache = TreemapCache()
    let size = CGSize(width: 400, height: 300)
    let before = cache.tiles(for: [node("a", 100), node("b", 100)], size: size)
    let after = cache.tiles(for: [node("a", 300), node("b", 100)], size: size)
    #expect(before[0].rect.width * before[0].rect.height < after[0].rect.width * after[0].rect.height,
            "same ids, new sizes: laid out again")
    #expect(cache.tiles(for: [node("a", 300), node("b", 100)], size: size) == after)
}

@Test func treemapTilesNestOnlyFoldersWithRoom() {
    let big = node("big", 900, [node("big/x", 600), node("big/y", 300)])
    let file = node("film.mov", 100, kind: .file)
    let tiles = Treemap.tiles([big, file], in: CGSize(width: 400, height: 300))
    #expect(tiles.filter { $0.parent == nil }.map(\.node.name) == ["big", "film.mov"])
    #expect(tiles.filter { $0.parent?.name == "big" }.count == 2)
}

@Test func onlyRealFoldersOpenTheInsightPanel() {
    #expect(node("f", 1).opensInsight)
    for kind in [MapKind.file, .files, .other, .bundle, .personal, .unreadable] {
        #expect(!node("x", 1, kind: kind).opensInsight, "\(kind)")
    }
}
