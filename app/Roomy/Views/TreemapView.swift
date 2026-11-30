import AppKit
import SwiftUI

/// How the Space Map shows the disk.
enum MapMode: String, CaseIterable {
    case list, picture, largeFiles

    var title: String {
        switch self {
        case .list: "List"
        case .picture: "Picture"
        case .largeFiles: "Large files"
        }
    }
}

/// The Space Map as a picture: every folder and big file is a block sized by
/// its bytes, with its own contents drawn inside when there's room. Click a
/// folder to zoom in; the green band is what Roomy can free.
struct TreemapView: View {
    let nodes: [MapNode]
    @Binding var trail: [MapNode]
    @Binding var inspected: MapNode?

    /// Layout is worked out once per level and size, not on every hover.
    @State private var cache = TreemapCache()
    @State private var hovered: TreemapTile?
    @State private var pointer: CGPoint = .zero

    var body: some View {
        GeometryReader { geo in
            let tiles = cache.tiles(for: nodes, size: geo.size)
            Canvas { ctx, _ in
                for t in tiles { draw(t, in: &ctx) }
                if let h = hovered {
                    ctx.stroke(Path(h.rect.insetBy(dx: 1, dy: 1)), with: .color(.primary), lineWidth: 2)
                }
            }
            .overlay(alignment: .topLeading) { tooltip(in: geo.size) }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let p):
                    pointer = p
                    let t = tile(at: p, in: tiles)
                    if t != hovered { hovered = t }
                case .ended:
                    hovered = nil
                }
            }
            .gesture(SpatialTapGesture().onEnded { tap($0.location, in: tiles) })
            .contextMenu {
                if let t = hovered {
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: t.node.path)])
                    }
                    Button("Inspect") { inspected = t.node }
                }
            }
            .onChange(of: nodes) { hovered = nil }
        }
        .padding(8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Picture of the space each folder takes")
    }

    // MARK: Layout

    /// The innermost block under a point.
    private func tile(at p: CGPoint, in tiles: [TreemapTile]) -> TreemapTile? {
        tiles.last { $0.parent != nil && $0.rect.contains(p) } ?? tiles.first { $0.rect.contains(p) }
    }

    // MARK: Drawing

    static func color(_ kind: MapKind) -> Color {
        switch kind {
        case .folder: .blue
        case .bundle: .purple
        case .personal: .orange
        case .file: .teal
        case .files, .other, .unreadable: .gray
        }
    }

    private func draw(_ t: TreemapTile, in ctx: inout GraphicsContext) {
        let r = t.rect
        let inner = t.parent != nil
        let tint = Self.color(t.node.kind)
        let opacity = t.node.kind == .unreadable ? 0.25 : (inner ? 0.5 : 0.35)
        ctx.fill(Path(r), with: .color(tint.opacity(opacity)))
        if t.node.bytes > 0, t.node.cleanable > 0 {
            let share = min(Double(t.node.cleanable) / Double(t.node.bytes), 1)
            let h = max(r.height * share, 2)
            ctx.fill(Path(CGRect(x: r.minX, y: r.maxY - h, width: r.width, height: h)), with: .color(.green.opacity(0.75)))
        }
        ctx.stroke(Path(r), with: .color(Color(nsColor: .windowBackgroundColor)), lineWidth: inner ? 1 : 2)

        let (minW, minH): (CGFloat, CGFloat) = inner ? (50, 20) : (70, 28)
        // Top-level blocks with their contents inside show just a title strip.
        let strip = !inner && t.node.canOpen && r.width >= 60 && r.height >= 40
        guard r.width >= minW, r.height >= (strip ? 16 : minH) else { return }
        let title = trail.isEmpty && !inner ? rootTitle(t.node.path) : t.node.name
        let label = Text("\(Text(title).fontWeight(.semibold))  \(Text(formatBytes(t.node.bytes)).foregroundStyle(.secondary))")
            .font(inner ? .caption2 : .caption)
        let box = CGRect(x: r.minX + 4, y: r.minY + 2, width: r.width - 8, height: strip ? 15 : r.height - 4)
        ctx.draw(ctx.resolve(label), in: box)
    }

    // MARK: Interaction

    private func tap(_ p: CGPoint, in tiles: [TreemapTile]) {
        guard let t = tile(at: p, in: tiles) else { return }
        withAnimation(.snappy(duration: 0.25)) {
            if t.node.canOpen {
                trail += [t.parent, t.node].compactMap { $0 }
            } else {
                inspected = t.node
            }
        }
    }

    @ViewBuilder private func tooltip(in size: CGSize) -> some View {
        if let t = hovered {
            VStack(alignment: .leading, spacing: 3) {
                Text(t.node.kind == .files || t.node.kind == .other ? t.node.name : friendlyPath(t.node.path))
                    .fontWeight(.semibold)
                    .lineLimit(2)
                    .truncationMode(.middle)
                Text(formatBytes(t.node.bytes)).monospacedDigit()
                if t.node.cleanable > 0 {
                    Text("Roomy can free \(formatBytes(t.node.cleanable))").foregroundStyle(.green)
                }
                if let known = t.node.known {
                    Text(known.what).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.callout)
            .padding(8)
            .frame(width: 280, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .shadow(radius: 4, y: 2)
            .offset(x: min(pointer.x + 14, max(size.width - 290, 0)),
                    y: pointer.y + 120 > size.height ? max(pointer.y - 110, 0) : pointer.y + 16)
            .allowsHitTesting(false)
        }
    }
}

/// Plain facts about a block that isn't a folder to explain: a big file, a
/// group like "Smaller items", an app, or your own library.
struct MapFactsView: View {
    let node: MapNode

    private var grouped: Bool { node.kind == .files || node.kind == .other }

    private var what: String {
        switch node.kind {
        case .file: "A single big file."
        case .files: "The files sitting directly in \(friendlyPath(node.path)), added up."
        case .other: "Folders and files in \(friendlyPath(node.path)) too small to show on their own, added up."
        case .bundle: "An app or package, counted whole."
        case .personal: "Your own files. Roomy shows them but never suggests removing them."
        case .unreadable: "macOS didn't let Roomy look inside."
        case .folder: "A folder."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: node.path))
                    .resizable()
                    .frame(width: 32, height: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(node.name).font(.headline).lineLimit(2)
                    Text(formatBytes(node.bytes)).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            Text(what).fixedSize(horizontal: false, vertical: true)
            if let known = node.known {
                Text(known.what).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if node.cleanable > 0 {
                Text("Roomy can free \(formatBytes(node.cleanable)) of it in Clean.").foregroundStyle(.green)
            }
            if !grouped {
                Text(friendlyPath(node.path))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .lineLimit(3)
                    .truncationMode(.middle)
            }
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: node.path)])
            }
            Spacer()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
