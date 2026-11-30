import AppKit
import SwiftUI

/// The biggest files anywhere on the mapped disk, from the same map run.
/// Facts only (size, where, last changed): Roomy doesn't call them junk.
struct LargeFilesView: View {
    @Environment(CleanerStore.self) private var store
    let files: [LargeFile]

    @State private var sort = [KeyPathComparator(\LargeFile.bytes, order: .reverse)]
    @State private var selection: LargeFile.ID?
    @State private var search = ""
    @State private var confirming: LargeFile?
    @State private var problem: String?

    private let home = NSHomeDirectory()

    private var rows: [LargeFile] {
        let q = search.trimmingCharacters(in: .whitespaces)
        let shown = q.isEmpty ? files : files.filter { $0.name.localizedCaseInsensitiveContains(q) }
        return shown.sorted(using: sort)
    }

    var body: some View {
        if files.isEmpty {
            ContentUnavailableView("No big files", systemImage: "doc",
                                   description: Text("Nothing on the disk is 100 MB or more."))
        } else {
            VStack(spacing: 0) {
                HStack {
                    TextField("Search by name", text: $search)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 260)
                    if let f = files.first(where: { $0.id == selection }) {
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: f.path)])
                        }
                        Button("Move to Trash…") { confirming = f }
                            .disabled(!f.canTrash(home: home))
                            .help(f.canTrash(home: home) ? "Asks first" : "Only files in your home folder")
                    }
                    Spacer()
                    Text("\(files.count) files of 100 MB or more")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                table
            }
            .alert("Move to the Trash?", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                   presenting: confirming) { file in
                Button("Move to Trash", role: .destructive) {
                    Task { problem = await store.trashLargeFile(file) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { file in
                Text("Move \"\(file.name)\" (\(formatBytes(file.bytes))) to the Trash? The space is freed when you empty the Trash.")
            }
            .alert("Couldn't move it", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("OK") {}
            } message: {
                Text(problem ?? "")
            }
        }
    }

    private var table: some View {
        Table(rows, selection: $selection, sortOrder: $sort) {
            TableColumn("Name", value: \.name) { f in
                HStack(spacing: 6) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: f.path))
                        .resizable()
                        .frame(width: 16, height: 16)
                    Text(f.name).lineLimit(1).truncationMode(.middle)
                }
                .help(f.path)
            }
            .width(min: 180, ideal: 260)
            TableColumn("Size", value: \.bytes) { f in
                Text(formatBytes(f.bytes)).monospacedDigit()
            }
            .width(min: 70, ideal: 80)
            TableColumn("Where") { f in
                Text(friendlyPath(f.folder)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
            }
            .width(min: 140, ideal: 260)
            TableColumn("Last changed", value: \.modified) { f in
                Text(f.modified, format: .relative(presentation: .named)).foregroundStyle(.secondary)
            }
            .width(min: 90, ideal: 110)
            TableColumn("Note") { f in
                note(f)
            }
            .width(min: 100, ideal: 180)
        }
        .contextMenu(forSelectionType: LargeFile.ID.self) { ids in
            if let id = ids.first, let f = files.first(where: { $0.id == id }) {
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: f.path)])
                }
                if f.canTrash(home: home) {
                    Divider()
                    Button("Move to Trash…") { confirming = f }
                }
            }
        } primaryAction: { ids in
            if let id = ids.first, let f = files.first(where: { $0.id == id }) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: f.path)])
            }
        }
    }

    @ViewBuilder private func note(_ f: LargeFile) -> some View {
        if f.cleanable > 0 {
            Text("Roomy can free this").foregroundStyle(.green)
        } else if let known = f.known, !known.isGeneral {
            Text(known.name).foregroundStyle(.secondary).help(known.what)
        } else if !f.canTrash(home: home) {
            Text("Managed by macOS or a tool").foregroundStyle(.secondary)
        }
    }
}
