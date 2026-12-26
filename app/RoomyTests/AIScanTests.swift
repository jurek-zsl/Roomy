import Foundation
import Testing

private func n(_ p: String, _ gb: Double, kind: MapKind = .folder, cleanable: Double = 0, _ kids: [MapNode] = []) -> MapNode {
    MapNode(path: p, name: (p as NSString).lastPathComponent, kind: kind, bytes: Int64(gb * 1e9),
            cleanable: Int64(cleanable * 1e9), children: kids)
}

private let map = DiskMap(totalBytes: 500_000_000_000, usedBytes: 300_000_000_000, freeBytes: 200_000_000_000,
                          mappedBytes: 250_000_000_000, cleanableBytes: 0, elapsedMs: 1, roots: [
    n("/", 250, [
        n("/Users", 200, [n("/Users/me", 200, [
            n("/Users/me/Documents", 50, kind: .personal, [n("/Users/me/Documents/secret-project", 50)]),
            n("/Users/me/.cache", 20, [n("/Users/me/.cache/uv", 12), n("/Users/me/.cache/uv/wheels", 8)]),
            n("/Users/me/Library/Caches", 5, cleanable: 4),
            n("/Users/me", 0.5, kind: .files),
            n("/Users/me", 0.2, kind: .other),
        ])]),
        n("/Applications", 30, [n("/Applications/Xcode.app", 30, kind: .bundle)]),
    ]),
])

@Test func outlineIsTheWholeDiskInPlainLines() {
    let o = AIScanPrompt.outline(map, home: "/Users/me", includePersonal: false, apps: ["Xcode", "Safari"])
    #expect(o.contains("Disk: 300.0 GB used of 500.0 GB, 200.0 GB free"))
    #expect(o.contains("    ~/.cache 20.0 GB"))
    #expect(o.contains("~/Library/Caches 5.0 GB [Roomy frees 4.0 GB]"))
    #expect(o.contains("~/Documents 50.0 GB (your files; contents not shared)"))
    #expect(!o.contains("secret-project"), "personal folders stay private by default")
    #expect(o.contains("/Applications/Xcode.app 30.0 GB (app)"))
    #expect(!o.contains("Smaller items") && !o.contains("other"))
    #expect(o.contains("Installed apps: Safari, Xcode"))
    #expect(AIScanPrompt.outline(map, home: "/Users/me", includePersonal: true, apps: []).contains("secret-project"))
}

@Test func onlyPathsFromTheMapSurvive() throws {
    let reply = try JSONDecoder().decode(AIScanReply.self, from: Data(#"""
    {"overview":"o","suggestions":[
      {"path":"~/.cache/uv/wheels","what":"w","kind":"cache","regrows":"yes"},
      {"path":"~/.cache/uv","what":"uv's cache","kind":"cache","regrows":"yes"},
      {"path":"/Users/me/made-up","what":"x","kind":"cache","regrows":"yes"},
      {"path":"~/.cache/uv","what":"again","kind":"cache","regrows":"yes"},
      {"path":"/Users/me","what":"loose files","kind":"cache","regrows":"yes"}
    ]}
    """#.utf8))
    let kept = AIScanPrompt.validate(reply, map: map, home: "/Users/me")
    #expect(kept.map(\.node.path) == ["/Users/me/.cache/uv"], "made-up paths, duplicates, nested ones and home itself go")
    #expect(kept.first?.item.what == "uv's cache")
}


// MARK: - Groups, cancelling, the saved result and cleaning

private let home = "/h"

private func node(_ path: String, _ bytes: Int64 = 1_000) -> MapNode {
    MapNode(path: path, name: (path as NSString).lastPathComponent, kind: .folder, bytes: bytes, cleanable: 0, children: [])
}

private func smallMap(_ nodes: [MapNode]) -> DiskMap {
    DiskMap(totalBytes: 10_000, usedBytes: 9_000, freeBytes: 1_000, mappedBytes: 9_000, cleanableBytes: 0, elapsedMs: 1, roots: [
        MapNode(path: "/", name: "/", kind: .folder, bytes: 9_000, cleanable: 0, children: nodes)])
}

private func facts(_ path: String, owner: FolderOwner? = nil, markers: [String] = []) -> FolderClues {
    FolderClues(path: path, name: (path as NSString).lastPathComponent, bytes: 1_000, files: 3, folders: 1, newestDays: 9,
                types: [], biggest: [], owner: owner, markers: markers)
}

private func reply(_ items: [(path: String, kind: String, regrows: String)]) -> Data {
    let list = items.map { #"{"path":"\#($0.path)","what":"About \#($0.path).","kind":"\#($0.kind)","regrows":"\#($0.regrows)"}"# }
    return Data(#"{"overview":"o","suggestions":[\#(list.joined(separator: ","))]}"#.utf8)
}

/// A store whose AI names these folders of the map.
@MainActor private func aiStore(_ items: [(path: String, kind: String, regrows: String)], clues: [FolderClues] = [],
                                findings: [Finding] = [], events: [CleanEvent] = [], rules: UserRules = tempRules())
    -> (store: CleanerStore, engine: FakeEngine, advisor: FakeAdvisor, rules: UserRules) {
    let engine = FakeEngine(scans: [.success(scanResult(findings))], events: events)
    engine.mapResult = .success(smallMap(items.map { node($0.path) }))
    for i in items { engine.cluesByPath[i.path] = facts(i.path) }
    for c in clues { engine.cluesByPath[c.path] = c }
    let advisor = FakeAdvisor()
    advisor.scanReply = reply(items)
    return (CleanerStore(engine: engine, defaults: freshDefaults(), advisors: [advisor], userRules: rules), engine, advisor, rules)
}

@MainActor @Test func suggestionsComeInThreeGroups() async throws {
    let open = FolderOwner(name: "Notes", kind: "app", installed: true, running: true)
    let (store, _, _, _) = aiStore([
        ("/h/agreed", "cache", "yes"), ("/h/unsure", "cache", "unsure"), ("/h/what", "unknown", "unsure"),
        ("/h/mine", "userFiles", "no"), ("/h/open", "cache", "yes"), ("/h/db", "unknown", "unsure"),
        ("/h/Documents/env", "unknown", "no"), ("/opt/thing", "cache", "yes"),
    ], clues: [facts("/h/open", owner: open), facts("/h/db", markers: ["It has databases inside."])])
    await store.runAIScan()
    let scan = try #require(store.aiScan)
    #expect(scan.items(.suggested).map(\.path) == ["/h/agreed"])
    #expect(Set(scan.items(.unsure).map(\.path)) == ["/h/unsure", "/h/what"])
    #expect(Set(scan.items(.kept).map(\.path)) == ["/h/mine", "/h/open", "/h/db", "/h/Documents/env", "/opt/thing"])
    #expect(store.aiSelected == ["/h/agreed"], "unsure ones are never ticked for you")
    #expect(scan.suggestions.first { $0.path == "/h/open" }?.holder == "Notes")
    #expect(scan.suggestions.first { $0.path == "/opt/thing" }?.advice.override?.contains("outside your home folder") == true)
    store.aiSelected = Set(scan.suggestions.map(\.path))
    #expect(Set(store.aiFindings.map(\.path)) == ["/h/agreed", "/h/unsure", "/h/what"], "kept folders can't be cleaned, even when ticked")
}

@MainActor @Test func whatCleanListsIsntSuggestedAgain() async throws {
    let (store, _, _, _) = aiStore([("/h/same", "cache", "yes"), ("/h/mostly", "cache", "yes"), ("/h/new", "cache", "yes"),
                                    ("/private/var/folders/x/clang", "cache", "yes")],
                                   findings: [finding("/h/same", .review), finding("/h/mostly/part", .safeNow, bytes: 700),
                                              finding("/h/new/bit", .safeNow, bytes: 100), finding("/var/folders/x/clang", .safeNow)])
    await store.scan()
    await store.runAIScan()
    #expect(store.aiScan?.suggestions.map(\.path) == ["/h/new"])
}

@MainActor @Test func mainFoldersAreNeverSuggestedWhole() async throws {
    let (store, _, _, _) = aiStore([("/h/Library/Caches", "cache", "yes"), ("/h/.cache", "cache", "yes"), ("/h/.cache/x", "cache", "yes")])
    await store.runAIScan()
    #expect(store.aiScan?.suggestions.map(\.path) == ["/h/.cache/x"])
}

@MainActor @Test func cancellingKeepsTheLastResult() async throws {
    let (store, _, advisor, _) = aiStore([("/h/a", "cache", "yes")])
    await store.runAIScan()
    let first = try #require(store.aiScan)
    advisor.scanDelay = .milliseconds(150)
    advisor.scanReply = reply([])
    store.startAIScan()
    #expect(store.aiScanState == .working(.mapping))
    store.startAIScan()
    try await Task.sleep(for: .milliseconds(50))
    #expect(store.aiScanState == .working(.reading))
    store.cancelAIScan()
    #expect(store.aiScanState == .ready)
    try await Task.sleep(for: .milliseconds(200))
    #expect(store.aiScan == first, "a cancelled scan changes nothing later")
    #expect(store.aiScanState == .ready)
    #expect(advisor.scanRequests == 2, "a second click doesn't start another scan")
}

@MainActor @Test func scanAgainAfterCancellingWhileMapping() async throws {
    let (store, engine, _, _) = aiStore([("/h/a", "cache", "yes")])
    engine.mapDelay = .milliseconds(100)
    store.startAIScan()
    try await Task.sleep(for: .milliseconds(20))
    store.cancelAIScan()
    #expect(store.aiScanState == .idle)
    await store.runAIScan()
    #expect(store.aiScanState == .ready)
    #expect(store.aiScan?.suggestions.count == 1)
    #expect(engine.mapCount == 1, "the map that was already being made is used")
}

@MainActor @Test func theLastResultSurvivesQuitting() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "roomy-\(UUID().uuidString)")
    let real = dir.appending(path: "home/cache")
    try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
    let rules = UserRules(file: dir.appending(path: "support/rules.toml"), home: dir.appending(path: "home").path)
    let (store, _, _, _) = aiStore([(real.path, "cache", "yes"), (rules.home + "/gone", "cache", "yes")], rules: rules)
    await store.runAIScan()
    #expect(store.aiScan?.suggestions.count == 2)
    let again = CleanerStore(engine: FakeEngine(scans: []), defaults: freshDefaults(), advisors: [FakeAdvisor()], userRules: rules)
    #expect(again.aiScanState == .ready)
    #expect(again.aiScan?.overview == "o")
    #expect(again.aiScan?.suggestions.map(\.path) == [real.path], "folders that are gone leave the list")
    #expect(again.aiSelected == [real.path])
    try Data("not json".utf8).write(to: rules.scanFile)
    #expect(CleanerStore(engine: FakeEngine(scans: []), defaults: freshDefaults(), advisors: [FakeAdvisor()], userRules: rules).aiScan == nil)
}

@MainActor @Test func cleaningFromAIScanUsesTheSamePath() async throws {
    let done = CleanItem(index: 1, path: "/h/a", rule: "r", name: "a", bytes: 1_000, outcome: .cleaned(.trash, note: nil))
    let skipped = CleanItem(index: 2, path: "/h/b", rule: "r", name: "b", bytes: 1_000, outcome: .skipped(reason: "Notes is running"))
    let (store, engine, _, rules) = aiStore([("/h/a", "cache", "yes"), ("/h/b", "logs", "yes"), ("/h/c", "cache", "unsure")],
                                            events: [.item(done), .item(skipped)])
    await store.runAIScan()
    let items = store.aiFindings
    #expect(items.allSatisfy { $0.section == .review && store.method(for: $0) == .trash })
    await store.cleanAISuggestions(items)
    #expect(engine.cleanCalls.map { Set($0.paths) } == [["/h/a", "/h/b"]])
    #expect(rules.contains("/h/a") && rules.contains("/h/b") && !rules.contains("/h/c"))
    #expect(Set(store.aiScan?.suggestions.map(\.path) ?? []) == ["/h/b", "/h/c"], "what was skipped stays")
    #expect(store.summary?.skipped.first?.reason == "Notes is running")
}

@MainActor @Test func quittingTheAppFreesItsFolder() async throws {
    let open = FolderOwner(name: "Notes", kind: "app", installed: true, running: true)
    let (store, engine, _, _) = aiStore([("/h/x", "cache", "yes")], clues: [facts("/h/x", owner: open)])
    await store.runAIScan()
    #expect(store.aiScan?.suggestions.first?.group == .kept)
    engine.cluesByPath["/h/x"] = facts("/h/x")
    await store.recheckAISuggestion("/h/x")
    #expect(store.aiScan?.suggestions.first?.group == .suggested)
    #expect(store.aiSelected == ["/h/x"])
}
