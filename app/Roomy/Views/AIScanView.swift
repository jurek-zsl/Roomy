import AppKit
import SwiftUI

/// Let an AI read the map of the whole disk at once and find what could go.
/// Roomy checks every folder it names and decides; you tick, confirm and
/// clean right here.
struct AIScanView: View {
    @Environment(CleanerStore.self) private var store
    /// Ask to clean these: the same confirmation as in Clean.
    var confirm: ([Finding]) -> Void = { _ in }
    /// Rows showing their details.
    @State var open: Set<String> = []
    @State var showKept = false
    @State private var showSent = false

    private var installed: [any FolderAdvisor] { store.advisors.filter { $0.status() == .ready } }
    private var step: AIScanStep? {
        if case .working(let s) = store.aiScanState { return s }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let scan = store.aiScan, !installed.isEmpty || !scan.suggestions.isEmpty {
                results(scan)
            } else {
                empty.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let scan = store.aiScan, scan.suggestions.contains(where: \.choosable) { cleanBar }
        }
        .task {
            // Ready before you press Scan; mapping is read-only and local.
            if store.hasSeenIntro, !installed.isEmpty { await store.prepareAIScan() }
        }
    }

    // MARK: Header

    @ViewBuilder private var header: some View {
        @Bindable var store = store
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("AI Scan").font(.title.weight(.bold))
                    if !installed.isEmpty {
                        HStack(spacing: 4) {
                            Text("Sends folder names and sizes to \(company), never file contents.")
                                .foregroundStyle(.secondary)
                            Button("See what's sent") { showSent = true }
                                .buttonStyle(.link)
                                .popover(isPresented: $showSent, arrowEdge: .bottom) { SentPreview() }
                        }
                        .font(.callout)
                    }
                }
                Spacer(minLength: 12)
                if installed.isEmpty {
                    SettingsLink { Text("Set Up AI…") }.controlSize(.large)
                } else {
                    if installed.count > 1 {
                        Picker("AI", selection: $store.advisorID) {
                            ForEach(installed, id: \.id) { Text($0.name).tag($0.id) }
                        }
                        .labelsHidden()
                        .fixedSize()
                        .disabled(step != nil)
                    }
                    if step == nil {
                        Button { store.startAIScan() } label: {
                            Label(store.aiScan == nil ? "Scan" : "Scan Again", systemImage: "sparkles")
                        }
                        .modifier(ScanButtonStyle(first: store.aiScan == nil))
                        .controlSize(.large)
                        .disabled(store.advisorStatus != .ready)
                    } else {
                        Button("Cancel", role: .cancel) { store.cancelAIScan() }
                            .controlSize(.large)
                            .keyboardShortcut(.cancelAction)
                    }
                }
            }
            if let step {
                ScanSteps(step: step, advisor: store.advisor.name, started: store.aiScanStarted ?? .now)
            }
            if case .failed(let why) = store.aiScanState {
                Label(why, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 16)
    }

    private var company: String {
        (store.advisor as? CLIAdvisor)?.tool.company ?? store.advisor.name
    }

    // MARK: Nothing to show yet

    @ViewBuilder private var empty: some View {
        if installed.isEmpty {
            ContentUnavailableView {
                Label("No AI tool set up yet", systemImage: "sparkles")
            } description: {
                Text("AI Scan works with Claude Code, the Codex CLI and the Antigravity CLI, on your own account. The folders Roomy recognizes by itself are already in Clean.")
            }
        } else if step != nil {
            ContentUnavailableView {
                Label("Looking for more space", systemImage: "sparkles")
            } description: {
                Text("Usually under two minutes. You can use the other tabs meanwhile.")
            }
        } else {
            ContentUnavailableView {
                Label("Find what Roomy doesn't recognize", systemImage: "sparkles")
            } description: {
                Text("\(store.advisor.name) reads the map of your disk and points out folders that may not be needed. Roomy checks each one, and nothing is cleaned until you confirm.")
            }
        }
    }

    // MARK: Results

    private func results(_ scan: AIScanResult) -> some View {
        let suggested = scan.items(.suggested), unsure = scan.items(.unsure), kept = scan.items(.kept)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    ToolIcon(tool: CLIAdvisor.Tool.allCases.first { $0.title == scan.advisor }, size: 16)
                        .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(scan.overview).fixedSize(horizontal: false, vertical: true)
                        TimelineView(.periodic(from: .now, by: 30)) { context in
                            Text("\(scan.advisor), \(formatAgo(scan.date, now: context.date)). It sees names and sizes only and can be wrong.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.bottom, 16)
                if suggested.isEmpty && unsure.isEmpty {
                    Label("Nothing more to remove beyond what Clean already lists.", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .padding(.bottom, 16)
                }
                group("Probably not needed", suggested)
                group("Not sure: you decide", unsure)
                if !kept.isEmpty {
                    Button { withAnimation(.snappy(duration: 0.2)) { showKept.toggle() } } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .rotationEffect(.degrees(showKept ? 90 : 0))
                            Text("Roomy keeps these (\(kept.count))").font(.headline)
                            Spacer()
                        }
                        .foregroundStyle(.secondary)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.vertical, 6)
                    if showKept { rows(kept) }
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 16)
        }
    }

    @ViewBuilder private func group(_ title: String, _ items: [AISuggestion]) -> some View {
        if !items.isEmpty {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Text(formatBytes(items.reduce(0) { $0 + $1.bytes }))
                    .font(.headline).monospacedDigit().foregroundStyle(.secondary)
            }
            .padding(.bottom, 4)
            rows(items).padding(.bottom, 18)
        }
    }

    private func rows(_ items: [AISuggestion]) -> some View {
        VStack(spacing: 0) {
            ForEach(items) { s in
                SuggestionRow(suggestion: s, isOpen: open.contains(s.id)) {
                    withAnimation(.snappy(duration: 0.2)) {
                        if open.remove(s.id) == nil { open.insert(s.id) }
                    }
                }
                if s.id != items.last?.id { Divider() }
            }
        }
    }

    // MARK: Clean

    private var cleanBar: some View {
        let items = store.aiFindings
        let bytes = items.reduce(0) { $0 + $1.bytesFreed }
        return HStack(spacing: 12) {
            WorkStatus {
                Group {
                    if items.isEmpty {
                        Text("Tick what you want to clean.")
                    } else if let free = store.freeBytes {
                        Text("\(formatBytes(free + bytes)) free after you clean and empty the Trash.")
                    } else {
                        Text("Nothing is removed until you confirm.")
                    }
                }
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button { confirm(items) } label: {
                Text(items.isEmpty ? "Clean…" : "Clean \(formatBytes(bytes))…").frame(minWidth: 110)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .disabled(items.isEmpty || store.isWorking || step != nil)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}

/// The first scan is the main thing to do here; later, cleaning is.
private struct ScanButtonStyle: ViewModifier {
    let first: Bool
    func body(content: Content) -> some View {
        if first { content.buttonStyle(.borderedProminent) } else { content.buttonStyle(.bordered) }
    }
}

/// Mapped, reading, checking: where the scan is, and for how long.
private struct ScanSteps: View {
    let step: AIScanStep
    let advisor: String
    let started: Date

    var body: some View {
        HStack(spacing: 18) {
            ForEach(AIScanStep.allCases, id: \.self) { s in
                HStack(spacing: 6) {
                    if s.rawValue < step.rawValue {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    } else if s == step {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "circle").foregroundStyle(.tertiary)
                    }
                    Text(title(s)).foregroundStyle(s == step ? .primary : .secondary)
                }
            }
            Spacer()
            TimelineView(.periodic(from: started, by: 1)) { context in
                Text(Duration.seconds(max(0, context.date.timeIntervalSince(started))), format: .time(pattern: .minuteSecond))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout)
    }

    private func title(_ s: AIScanStep) -> String {
        switch s {
        case .mapping: s == step ? "Mapping the disk…" : "Mapped"
        case .reading: s == step ? "\(advisor) is reading…" : "\(advisor) reads it"
        case .checking: s == step ? "Checking each folder…" : "Roomy checks"
        }
    }
}

/// Exactly what a scan sends, and whether it includes your own folders.
private struct SentPreview: View {
    @Environment(CleanerStore.self) private var store

    var body: some View {
        @Bindable var store = store
        VStack(alignment: .leading, spacing: 12) {
            Text("What a scan sends").font(.headline)
            Toggle("Include what's inside Documents, Desktop, Movies, Pictures and Music", isOn: $store.aiScanIncludesPersonal)
            if let preview = store.aiScanPreview {
                ScrollView([.vertical, .horizontal]) {
                    Text(preview)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .fixedSize()
                        .padding(8)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Mapping the disk. The exact text shows here when it's done.").foregroundStyle(.secondary)
                }
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }
        .padding(16)
        .frame(width: 560, height: 420)
        .task { await store.prepareAIScan() }
    }
}

/// One line per folder; a click opens what it is and why.
private struct SuggestionRow: View {
    @Environment(CleanerStore.self) private var store
    let suggestion: AISuggestion
    let isOpen: Bool
    let toggleOpen: () -> Void

    var body: some View {
        let s = suggestion
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                if s.choosable {
                    Toggle(s.name, isOn: Binding(
                        get: { store.aiSelected.contains(s.path) },
                        set: { on in if on { store.aiSelected.insert(s.path) } else { store.aiSelected.remove(s.path) } }))
                        .toggleStyle(.checkbox)
                        .labelsHidden()
                } else {
                    Image(systemName: "lock.fill").font(.caption).foregroundStyle(.tertiary).frame(width: 16)
                }
                Button(action: toggleOpen) {
                    HStack(spacing: 10) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: s.path)).resizable().frame(width: 22, height: 22)
                        Text(s.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 12)
                        Text(s.holder.map { "\($0) is open" } ?? s.advice.kind.title)
                            .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                        Text(formatBytes(s.bytes)).fontWeight(.semibold).monospacedDigit().frame(minWidth: 68, alignment: .trailing)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(isOpen ? 90 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(isOpen ? "Hides details" : "Shows details")
            }
            .frame(minHeight: 36)
            if isOpen { details }
        }
    }

    private var details: some View {
        let s = suggestion
        return VStack(alignment: .leading, spacing: 6) {
            Text(s.advice.summary)
            Label(s.advice.override ?? s.advice.why, systemImage: s.advice.override == nil ? "info.circle" : "hand.raised.fill")
                .foregroundStyle(.secondary)
            if let how = s.advice.how {
                Label("Best way: \(how)", systemImage: "wrench.and.screwdriver")
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            HStack(spacing: 12) {
                Text(friendlyPath(s.path))
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer()
                if let holder = s.holder {
                    QuitButton(app: holder) { await store.recheckAISuggestion(s.path) }
                }
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: s.path)])
                }
                .controlSize(.small)
            }
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.leading, 58)
        .padding(.bottom, 12)
    }
}
