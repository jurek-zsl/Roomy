import Foundation
import Observation

struct SummaryLine: Equatable, Identifiable, Sendable {
    var id: String { path }
    let name: String
    let path: String
    let reason: String
}

/// What happened in the last clean.
struct CleanSummary: Equatable, Sendable {
    var cleaned = 0
    var skipped: [SummaryLine] = []
    var failed: [SummaryLine] = []
    var freeBefore: Int64?
    var freeAfter: Int64?
    var trashedBytes: Int64 = 0
    /// Set when the engine stopped or sent something unexpected.
    var error: String?

    var freed: Int64? {
        guard let b = freeBefore, let a = freeAfter else { return nil }
        return max(0, a - b)
    }
}

/// Everything the window and the menu bar show. One scan or clean at a time.
@MainActor @Observable
final class CleanerStore {
    enum Phase: Equatable {
        case idle
        case scanning
        case cleaning(done: Int, total: Int, current: String)
        case error(String)
    }

    private(set) var phase: Phase = .idle
    private(set) var result: ScanResult?
    private(set) var lastScan: Date?
    private(set) var freeBytes: Int64?
    private(set) var totalBytes: Int64?
    var summary: CleanSummary?

    enum MapState: Equatable {
        case none
        case loading
        case ready
        case failed(String)
    }

    private(set) var mapState: MapState = .none
    private(set) var diskMap: DiskMap?
    private(set) var mapDate: Date?
    /// Something was cleaned since the map was made.
    private(set) var mapIsStale = false

    enum Insight: Equatable {
        case loading
        /// Roomy's facts, and the AI's reading of them when it's available.
        case ready(FolderClues, FolderAdvice?)
        case failed(String)
    }

    /// Explanations of folders, by path. Kept until the app quits.
    private(set) var insights: [String: Insight] = [:]
    /// Folders you agreed to review (as rules), by path.
    private(set) var accepted: Set<String> = []
    /// The AI tools Roomy can ask (Claude, Codex, Gemini).
    private(set) var advisors: [any FolderAdvisor]
    /// Which one explains folders; remembered.
    var advisorID: String {
        didSet {
            defaults.set(advisorID, forKey: Keys.advisor)
            adviceError = nil
            for (path, insight) in insights {
                // Roomy's own answers don't depend on which AI is picked.
                if case .ready(let clues, let a?) = insight, !a.fromRoomy { insights[path] = .ready(clues, nil) }
            }
        }
    }
    var advisor: any FolderAdvisor { advisors.first { $0.id == advisorID } ?? advisors[0] }

    /// Look for the tools again, after one was installed.
    func reloadAdvisors() {
        guard advisors.allSatisfy({ $0 is CLIAdvisor }) else { return }
        advisors = CLIAdvisor.all
    }
    enum AIScanState: Equatable {
        case idle
        case working(AIScanStep)
        case ready
        case failed(String)
    }

    private(set) var aiScanState: AIScanState = .idle
    /// The last result. It stays between launches.
    private(set) var aiScan: AIScanResult?
    /// When the scan that's running started.
    private(set) var aiScanStarted: Date?
    /// Suggestions ticked for cleaning.
    var aiSelected: Set<String> = []
    @ObservationIgnored private var aiTask: Task<Void, Never>?
    @ObservationIgnored private var mapTask: Task<Void, Never>?
    /// What the last clean really removed.
    @ObservationIgnored private var cleanedPaths: Set<String> = []
    /// Send the contents of Documents, Desktop and media folders too.
    var aiScanIncludesPersonal: Bool {
        didSet { defaults.set(aiScanIncludesPersonal, forKey: Keys.aiPersonal) }
    }

    /// Folders waiting for an answer from the advisor.
    private(set) var asking: Set<String> = []
    @ObservationIgnored let userRules: UserRules

    /// Notify when free space drops under `lowSpaceThreshold` (once a day at most).
    var lowSpaceAlerts: Bool {
        didSet { defaults.set(lowSpaceAlerts, forKey: Keys.lowSpace) }
    }
    let lowSpaceThreshold: Int64 = 10_000_000_000

    /// Move everything to the Trash instead of deleting.
    var trashInstead: Bool {
        didSet { defaults.set(trashInstead, forKey: Keys.trash) }
    }

    /// The intro explains folder-access prompts; no scan starts on its own before it.
    var hasSeenIntro: Bool {
        didSet { defaults.set(hasSeenIntro, forKey: Keys.intro) }
    }

    private struct Choice: Equatable {
        let section: Section
        let on: Bool
    }

    private enum Keys {
        static let trash = "trashInstead"
        static let intro = "seenIntro"
        static let lowSpace = "lowSpaceAlerts"
        static let lastAlert = "lastLowSpaceAlert"
        static let advisor = "advisor"
        static let aiPersonal = "aiScanIncludesPersonal"
    }

    /// Ticks the user changed, by path. A choice counts only while the item
    /// stays in the section it was made in.
    private var choices: [String: Choice] = [:]
    @ObservationIgnored private let engine: any CleanEngine
    /// The Uninstall tab.
    @ObservationIgnored let uninstaller: Uninstaller
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var busy = false
    @ObservationIgnored private var freeTask: Task<Void, Never>?
    @ObservationIgnored private let notify: @Sendable (String) -> Void

    init(engine: any CleanEngine, defaults: UserDefaults = .standard, notify: @escaping @Sendable (String) -> Void = { _ in },
         advisors: [any FolderAdvisor] = CLIAdvisor.all, userRules: UserRules = .standard) {
        self.engine = engine
        self.uninstaller = Uninstaller(engine: engine)
        self.advisors = advisors
        advisorID = defaults.string(forKey: Keys.advisor)
            ?? (advisors.first { $0.status() == .ready } ?? advisors[0]).id
        self.userRules = userRules
        self.defaults = defaults
        self.notify = notify
        trashInstead = defaults.bool(forKey: Keys.trash)
        hasSeenIntro = defaults.bool(forKey: Keys.intro)
        lowSpaceAlerts = defaults.bool(forKey: Keys.lowSpace)
        aiScanIncludesPersonal = defaults.bool(forKey: Keys.aiPersonal)
        if let saved = AIScanResult.load(userRules.scanFile) {
            aiScan = saved
            aiScanState = .ready
            aiSelected = Set(saved.items(.suggested).map(\.path))
        }
    }

    var storage: StorageBreakdown? {
        guard let disk = totalBytes, let free = freeBytes else { return nil }
        return StorageBreakdown(total: disk, free: free, safe: total(.safeNow), review: total(.review))
    }

    func checkLowSpace(free: Int64, now: Date = .now) {
        guard lowSpaceAlerts, free < lowSpaceThreshold else { return }
        if let last = defaults.object(forKey: Keys.lastAlert) as? Date, now.timeIntervalSince(last) < 86_400 { return }
        defaults.set(now, forKey: Keys.lastAlert)
        let safe = total(.safeNow)
        let extra = safe > 0 ? " Roomy can free \(formatBytes(safe)) safely." : " Open Roomy to see what can go."
        notify("Only \(formatBytes(free)) free on this Mac.\(extra)")
    }

    var isWorking: Bool {
        switch phase {
        case .scanning, .cleaning: true
        case .idle, .error: false
        }
    }

    // MARK: - What's found

    /// Biggest first.
    func items(_ section: Section) -> [Finding] {
        (result?.findings ?? []).filter { $0.section == section }.sorted { $0.bytesFreed > $1.bytesFreed }
    }

    func total(_ section: Section) -> Int64 {
        items(section).reduce(0) { $0 + $1.bytesFreed }
    }

    func isSelected(_ f: Finding) -> Bool {
        guard f.section != .blocked else { return false }
        if let c = choices[f.path], c.section == f.section { return c.on }
        return f.section == .safeNow
    }

    var selectedItems: [Finding] {
        (result?.findings ?? []).filter(isSelected).sorted { $0.bytesFreed > $1.bytesFreed }
    }

    var selectedBytes: Int64 {
        selectedItems.reduce(0) { $0 + $1.bytesFreed }
    }

    func toggle(_ f: Finding) {
        guard f.section != .blocked else { return }
        choices[f.path] = Choice(section: f.section, on: !isSelected(f))
    }

    func setAll(_ section: Section, _ on: Bool) {
        guard section != .blocked else { return }
        for f in items(section) { choices[f.path] = Choice(section: section, on: on) }
    }

    // MARK: - Actions

    func scan() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        await performScan()
    }

    func scanIfStale(maxAge: TimeInterval) async {
        guard hasSeenIntro else { return }
        if let lastScan, Date.now.timeIntervalSince(lastScan) < maxAge { return }
        await scan()
    }

    /// Clean these items, then scan again: cleaning one thing can make
    /// another freeable (deleting node_modules frees the pnpm store).
    func clean(_ items: [Finding]) async {
        let items = items.filter { $0.section != .blocked }
        guard !busy, !items.isEmpty else { return }
        busy = true
        defer { busy = false }
        summary = nil
        cleanedPaths = []
        let names = Dictionary(items.map { ($0.path, $0.name) }, uniquingKeysWith: { first, _ in first })
        var s = CleanSummary()
        var total = items.count
        phase = .cleaning(done: 0, total: total, current: "")
        do {
            for try await event in engine.clean(paths: items.map(\.path), trash: trashInstead) {
                switch event {
                case .plan(let n, _):
                    total = n
                    phase = .cleaning(done: 0, total: n, current: "")
                case .item(let it):
                    let name = !it.name.isEmpty ? it.name : names[it.path] ?? URL(fileURLWithPath: it.path).lastPathComponent
                    switch it.outcome {
                    case .cleaned:
                        s.cleaned += 1
                        cleanedPaths.insert(it.path)
                    case .skipped(let reason): s.skipped.append(SummaryLine(name: name, path: it.path, reason: reason))
                    case .failed(_, let error): s.failed.append(SummaryLine(name: name, path: it.path, reason: error))
                    }
                    phase = .cleaning(done: it.index, total: total, current: it.path)
                case .done(let d):
                    s.cleaned = d.cleaned
                    s.freeBefore = d.freeBefore
                    s.freeAfter = d.freeAfter
                    s.trashedBytes = d.trashedBytes
                case .error(let message):
                    s.error = message
                }
            }
        } catch {
            s.error = error.localizedDescription
        }
        summary = s
        if diskMap != nil { mapIsStale = true }
        await performScan()
    }

    var advisorStatus: AdvisorStatus { advisor.status() }

    func isAccepted(_ path: String) -> Bool {
        accepted.contains(path) || userRules.contains(path)
    }

    /// Gather the facts about a folder, then ask the on-device AI what it is.
    /// An advisor that sends facts off the Mac waits for `ask`.
    func explain(_ path: String) async {
        if case .ready(_, let advice) = insights[path], advice != nil || !autoAsk { return }
        if insights[path] == .loading { return }
        insights[path] = .loading
        do {
            let clues = try await engine.inspect(path: path)
            // A folder on Roomy's list is answered at once, offline.
            if let known = AdvisorPrompt.known(clues, home: userRules.home) {
                insights[path] = .ready(clues, known)
                return
            }
            insights[path] = .ready(clues, nil)
            if autoAsk { await ask(path) }
        } catch {
            insights[path] = .failed(error.localizedDescription)
        }
    }

    private var autoAsk: Bool { advisor.status() == .ready && !advisor.sendsOffMac }

    func advice(for path: String) -> FolderAdvice? {
        if case .ready(_, let advice?) = insights[path] { return advice }
        return nil
    }

    /// Exactly what the advisor gets for this folder.
    func outgoing(_ path: String) -> String? {
        guard case .ready(let clues, _) = insights[path] else { return nil }
        return AdvisorPrompt.facts(clues)
    }

    /// Ask the advisor about a folder whose facts are in.
    func ask(_ path: String) async {
        guard case .ready(let clues, nil) = insights[path], advisor.status() == .ready, !asking.contains(path) else { return }
        let advisor = advisor
        asking.insert(path)
        adviceError = nil
        defer { asking.remove(path) }
        do {
            let advice = try await advisor.advise(clues)
            if advisor.id == advisorID { insights[path] = .ready(clues, advice) }
        } catch {
            adviceError = error.localizedDescription
        }
    }

    /// Set when the AI failed after the facts came in.
    var adviceError: String?

    /// You agree: list this folder under Review first from now on. It is
    /// cleaned like any rule (checked, confirmed, to the Trash).
    func acceptSuggestion(_ path: String) async {
        guard case .ready(let clues, let advice?) = insights[path] else { return }
        let name: String
        if let k = clues.known, !k.isGeneral, k.inside != true {
            name = k.name
        } else {
            name = clues.owner.map { "\($0.name) \(advice.kind.title.lowercased())" } ?? clues.name
        }
        let by = advice.fromRoomy ? "From Roomy's list of known folders"
            : "Suggested by \(advisor.name)\(advisor.sendsOffMac ? "" : " on this Mac")"
        let explain = "\(advice.summary) \(advice.why) (\(by); you agreed to review it.)"
        do {
            try userRules.add(path: path, name: name, explain: explain)
            accepted.insert(path)
            if diskMap != nil { mapIsStale = true }
            await scan()
        } catch {
            adviceError = "Couldn't save the rule: \(error.localizedDescription)"
        }
    }

    func removeSuggestion(_ path: String) async {
        try? userRules.remove(path)
        accepted.remove(path)
        if diskMap != nil { mapIsStale = true }
        await scan()
    }

    // MARK: AI scan

    /// Exactly what the AI scan sends, once there's a map.
    var aiScanPreview: String? {
        guard let map = diskMap else { return nil }
        return AIScanPrompt.outline(map, home: userRules.home, includePersonal: aiScanIncludesPersonal,
                                    apps: AIScanPrompt.installedApps(home: userRules.home))
    }

    /// Ask the AI about a folder Roomy already knows, for more detail. If
    /// that fails, Roomy's own answer comes back.
    func askAI(_ path: String) async {
        guard case .ready(let clues, let known?) = insights[path], known.fromRoomy else { return }
        insights[path] = .ready(clues, nil)
        await ask(path)
        if case .ready(_, nil) = insights[path], adviceError != nil { insights[path] = .ready(clues, known) }
    }

    /// Map the disk ahead of time, so a scan rarely has to wait for it.
    func prepareAIScan() async {
        if diskMap == nil || mapIsStale { await loadMap() }
    }

    func startAIScan() {
        guard beginAIScan() else { return }
        aiTask = Task { await performAIScan() }
    }

    /// Stop waiting and stop the AI tool. The last result stays.
    func cancelAIScan() {
        guard case .working = aiScanState else { return }
        aiTask?.cancel()
        aiTask = nil
        aiScanState = aiScan == nil ? .idle : .ready
    }

    func runAIScan() async {
        guard beginAIScan() else { return }
        await performAIScan()
    }

    private func beginAIScan() -> Bool {
        if case .working = aiScanState { return false }
        aiScanState = .working(.mapping)
        aiScanStarted = .now
        return true
    }

    /// Map the disk if needed, let the AI read all of it in one request, then
    /// look into each folder it names and decide. A cancelled scan changes
    /// nothing after the moment it was cancelled.
    private func performAIScan() async {
        await prepareAIScan()
        guard !Task.isCancelled else { return }
        guard let map = diskMap, let prompt = aiScanPreview else {
            aiScanState = .failed("Roomy couldn't map the disk, so there's nothing to send.")
            return
        }
        let advisor = advisor
        let home = userRules.home
        aiScanState = .working(.reading)
        do {
            let data = try await advisor.request(system: AIScanPrompt.instructions, prompt: prompt,
                                                 schema: AIScanPrompt.schema, timeout: 600)
            guard !Task.isCancelled else { return }
            let reply = try JSONDecoder().decode(AIScanReply.self, from: data)
            aiScanState = .working(.checking)
            let listed = result?.findings ?? []
            let isNew = { (n: MapNode) in !AIScanPrompt.isListed(n.path, bytes: n.bytes, in: listed) }
            let named = AIScanPrompt.validate(reply, map: map, home: home).filter { isNew($0.node) }
            // Known folders the scan for Clean stays out of (app containers) or the AI missed.
            let more = AIScanPrompt.knownCandidates(map, home: home).filter { n in
                isNew(n) && !named.contains { $0.node.path == n.path || n.path.hasPrefix($0.node.path + "/") || $0.node.path.hasPrefix(n.path + "/") }
            }
            let clues = await inspectAll(named.map(\.node.path) + more.map(\.path))
            guard !Task.isCancelled else { return }
            var found = named.map { node, item in
                AISuggestion.judge(path: node.path, name: suggestionName(node, clues[node.path]?.known), bytes: node.bytes,
                                   what: item.what, kind: item.kind, regrows: item.regrows, clues: clues[node.path], home: home)
            }
            found += more.compactMap { n in
                guard let c = clues[n.path], let k = c.known, let known = AdvisorPrompt.known(c, home: home) else { return nil }
                return AISuggestion.judge(path: n.path, name: suggestionName(n, k), bytes: n.bytes, what: known.summary,
                                          kind: known.kind, regrows: known.regrows, clues: c, home: home)
            }
            found.sort { $0.bytes > $1.bytes }
            let scan = AIScanResult(overview: reply.overview, suggestions: found, advisor: advisor.name, date: .now)
            aiScan = scan
            aiSelected = Set(scan.items(.suggested).map(\.path))
            aiScanState = .ready
            try? scan.save(userRules.scanFile)
        } catch {
            guard !Task.isCancelled else { return }
            aiScanState = .failed(error.localizedDescription)
        }
    }

    /// Look into several folders, a few at a time.
    private func inspectAll(_ paths: [String]) async -> [String: FolderClues] {
        let engine = engine
        return await withTaskGroup(of: (String, FolderClues?).self) { group in
            var rest = paths.makeIterator()
            func next() {
                if let p = rest.next() { group.addTask { (p, try? await engine.inspect(path: p)) } }
            }
            for _ in 0..<6 { next() }
            var out: [String: FolderClues] = [:]
            for await (path, c) in group {
                out[path] = c
                next()
            }
            return out
        }
    }

    private func suggestionName(_ n: MapNode, _ known: KnownFolder?) -> String {
        if let known, !known.isGeneral, known.inside != true { return known.name }
        return n.kind == .bundle ? (n.name as NSString).deletingPathExtension : n.name
    }

    /// Look at a suggestion again, after its app was quit.
    func recheckAISuggestion(_ path: String) async {
        guard let s = aiScan?.suggestions.first(where: { $0.path == path }),
              let clues = try? await engine.inspect(path: path) else { return }
        let again = AISuggestion.judge(path: path, name: s.name, bytes: s.bytes, what: s.advice.summary, kind: s.advice.kind,
                                       regrows: s.advice.regrows, clues: clues, home: userRules.home)
        guard let i = aiScan?.suggestions.firstIndex(where: { $0.path == path }) else { return }
        aiScan?.suggestions[i] = again
        if again.group == .suggested { aiSelected.insert(path) }
        try? aiScan?.save(userRules.scanFile)
    }

    /// The ticked suggestions, as items to confirm. Biggest first.
    var aiFindings: [Finding] {
        (aiScan?.suggestions ?? []).filter { $0.choosable && aiSelected.contains($0.path) }.map(\.finding)
    }

    /// Clean suggestions you ticked and confirmed: each becomes a Review rule,
    /// then goes through the engine like everything else (checked again, to
    /// the Trash). What it skips stays in the list.
    func cleanAISuggestions(_ items: [Finding]) async {
        guard !busy, let scan = aiScan else { return }
        let picked = scan.suggestions.filter { s in s.choosable && items.contains { $0.path == s.path } }
        guard !picked.isEmpty else { return }
        do {
            for s in picked {
                let by = s.advice.fromRoomy ? "From Roomy's list of known folders" : "Suggested by \(scan.advisor) in an AI scan"
                try userRules.add(path: s.path, name: s.name,
                                  explain: "\(s.advice.summary) \(s.advice.why) (\(by); you agreed to review it.)")
                accepted.insert(s.path)
            }
        } catch {
            aiScanState = .failed("Couldn't save the rules: \(error.localizedDescription)")
            return
        }
        await clean(picked.map(\.finding))
        aiScan?.suggestions.removeAll { cleanedPaths.contains($0.path) }
        aiSelected.subtract(cleanedPaths)
        try? aiScan?.save(userRules.scanFile)
    }

    /// Map where the disk space goes. Read-only, so it may run next to a
    /// scan. Asking again while it runs waits for the same map.
    func loadMap() async {
        if let mapTask { return await mapTask.value }
        let task = Task { await performMap() }
        mapTask = task
        await task.value
    }

    private func performMap() async {
        defer { mapTask = nil }
        mapState = .loading
        do {
            diskMap = try await engine.map()
            mapDate = .now
            mapIsStale = false
            mapState = .ready
        } catch {
            mapState = .failed(error.localizedDescription)
        }
    }

    /// Move one of the map's large files to the Trash. Only files in the home
    /// folder; returns why it didn't work, or nil. A file that's already gone
    /// leaves the list too.
    func trashLargeFile(
        _ file: LargeFile,
        home: String = NSHomeDirectory(),
        trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    ) async -> String? {
        guard file.canTrash(home: home) else {
            return "Roomy only moves files from your home folder to the Trash."
        }
        let url = URL(fileURLWithPath: file.path)
        guard FileManager.default.fileExists(atPath: file.path) else {
            diskMap?.largeFiles.removeAll { $0.id == file.id }
            return "\(file.name) isn't there anymore."
        }
        do {
            try trash(url)
        } catch {
            return error.localizedDescription
        }
        diskMap?.largeFiles.removeAll { $0.id == file.id }
        mapIsStale = true
        refreshFree()
        return nil
    }

    /// Everything in "Safe now" from the last scan (the menu bar button).
    func cleanSafe() async {
        await clean(items(.safeNow))
    }

    func refreshFree() {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let values = try? home.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTotalCapacityKey])
        if let total = values?.volumeTotalCapacity { totalBytes = Int64(total) }
        if let free = values?.volumeAvailableCapacity {
            freeBytes = Int64(free)
            checkLowSpace(free: Int64(free))
        }
    }

    /// Free space every minute, for the menu bar. Started by the app, not
    /// `init`, so tests don't run timers.
    func startFreeSpaceUpdates() {
        guard freeTask == nil else { return }
        freeTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.refreshFree()
                // Keep "safe to clean" fresh for the menu bar: rescan every 6 hours.
                await self?.scanIfStale(maxAge: 6 * 3600)
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    private func performScan() async {
        phase = .scanning
        do {
            apply(try await engine.scan())
            phase = .idle
        } catch {
            phase = .error(error.localizedDescription)
        }
    }

    private func apply(_ r: ScanResult) {
        let sections = Dictionary(r.findings.map { ($0.path, $0.section) }, uniquingKeysWith: { first, _ in first })
        choices = choices.filter { sections[$0.key] == $0.value.section }
        result = r
        lastScan = .now
        if let free = r.freeBytes { freeBytes = free }
    }
}

extension CleanerStore {
    /// What Clean will really do with this item, with the Trash setting applied.
    func method(for f: Finding) -> Method {
        trashInstead ? (f.trashMethod ?? .trash) : f.method
    }
}
