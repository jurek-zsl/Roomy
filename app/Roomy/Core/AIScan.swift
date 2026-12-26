import Foundation

/// What the AI answers for a whole-disk scan.
struct AIScanReply: Decodable, Sendable {
    struct Item: Decodable, Sendable, Equatable {
        let path: String
        let what: String
        let kind: FolderKind
        let regrows: Regrows
    }
    let overview: String
    let suggestions: [Item]
}

/// One folder the AI suggested, after Roomy looked at it and decided.
struct AISuggestion: Identifiable, Equatable, Codable, Sendable {
    enum Group: Sendable { case suggested, unsure, kept }

    var id: String { path }
    let path: String
    let name: String
    let bytes: Int64
    let advice: FolderAdvice
    /// You may tick it: no limit of Roomy's stands in the way.
    let choosable: Bool
    /// The app or tool that has it open; quitting it may free the folder.
    var holder: String? = nil

    var group: Group {
        if !choosable { return .kept }
        return advice.verdict == .review ? .suggested : .unsure
    }

    /// Kinds that are yours to decide when Roomy can't tell if they come back.
    private static let undecided: Set<FolderKind> = [.cache, .aiModels, .buildOutput, .toolchain, .unknown]

    /// Roomy's decision about a folder the AI named, from what's really in it.
    static func judge(path: String, name: String, bytes: Int64, what: String, kind: FolderKind, regrows: Regrows,
                      clues: FolderClues?, home: String) -> AISuggestion {
        guard let clues else {
            let advice = FolderAdvice(summary: what, kind: kind, regrows: regrows, verdict: .keep,
                                      why: "Roomy couldn't look inside it, so it stays.")
            return AISuggestion(path: path, name: name, bytes: bytes, advice: advice, choosable: false)
        }
        // A folder Roomy knows by name keeps Roomy's own label.
        var advice = clues.known?.isGeneral == false
            ? AdvisorPrompt.known(clues, home: home)!
            : AdvisorPrompt.advice(summary: what, kind: kind, regrows: regrows, clues: clues, home: home)
        let holder = clues.known?.running == true ? clues.known?.owner : clues.owner.flatMap { $0.running ? $0.name : nil }
        let outside = path.hasPrefix(home + "/") ? nil : "It's outside your home folder, and Roomy only cleans inside it."
        let limit = outside ?? advice.override ?? AdvisorPrompt.limit(advice.kind, clues, home: home)
            ?? holder.map { "\($0) is running; quit it first." }
        if let limit {
            advice.verdict = .keep
            advice.override = limit
        }
        // Tools Roomy knows are removed with the tool itself.
        let yours = undecided.contains(advice.kind) && !(advice.fromRoomy && advice.kind == .toolchain)
        return AISuggestion(path: path, name: name, bytes: bytes, advice: advice,
                            choosable: limit == nil && (advice.verdict == .review || yours),
                            holder: outside == nil ? holder : nil)
    }

    /// As an item to confirm and clean. Review items go to the Trash.
    var finding: Finding {
        Finding(rule: UserRules.id(for: path), name: name, category: "ai", risk: .review, status: .ready, section: .review,
                reason: nil, path: path, bytesOnDisk: bytes, bytesFreed: bytes, files: 0, clean: nil,
                explain: advice.summary, method: .trash)
    }
}

struct AIScanResult: Equatable, Codable, Sendable {
    let overview: String
    var suggestions: [AISuggestion]
    let advisor: String
    let date: Date

    func items(_ group: AISuggestion.Group) -> [AISuggestion] { suggestions.filter { $0.group == group } }

    /// The last result, kept between launches, without folders that are gone.
    static func load(_ file: URL, exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> AIScanResult? {
        guard let data = try? Data(contentsOf: file),
              var saved = try? JSONDecoder().decode(AIScanResult.self, from: data) else { return nil }
        saved.suggestions.removeAll { !exists($0.path) }
        return saved
    }

    func save(_ file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: file, options: .atomic)
    }
}

/// Where an AI scan is.
enum AIScanStep: Int, CaseIterable, Sendable {
    case mapping, reading, checking
}

/// The AI sees the whole disk map in one request, so a person doesn't have
/// to ask about folders one by one. Roomy checks every answer.
enum AIScanPrompt {
    static let instructions = """
    You help someone free disk space on their Mac. You get a map of the whole disk from Roomy, a cleaning app: \
    folders with their sizes, nested by indentation. [Roomy frees X] means Roomy's own rules already handle that much there. \
    A name after a dash (— uv cache) is what Roomy's own list of known folders says the folder is; Roomy already reviews those itself.
    Find the folders that are most likely safe to remove, or worth reviewing, that Roomy doesn't already handle or know. \
    Use what you know about macOS, developer tools, AI tools and common apps.
    Rules:
    - Copy each path exactly as it's written in the map. Don't invent paths or folders the map doesn't list.
    - Pick the most specific folder that holds the removable data, not a parent that also holds data the person needs.
    - Never suggest the person's own files (documents, photos, music, videos, projects, code) or apps in /Applications.
    - Never suggest data an installed app needs: databases, chat history, sessions, settings, saved games, mail, messages, libraries, backups.
    - Never suggest macOS itself or what it manages (/System, /usr, /private/var/vm, /private/var/db).
    - Good candidates: caches, logs, downloaded AI models, package manager caches, old installers and disk images, \
    build output, simulator runtimes, and leftovers of apps that aren't installed anymore (the installed apps are listed).
    - For each, say in one or two plain sentences what it is and whose it is, its kind, and whether it comes back \
    by itself if removed. Don't say whether to delete it; Roomy decides that.
    - Biggest first, at most 25. If nothing is worth it, return an empty list.
    - overview: two or three plain sentences on where the space goes and the biggest opportunities.
    """

    static let schema = """
    {"type":"object","properties":{"overview":{"type":"string"},"suggestions":{"type":"array","items":\
    {"type":"object","properties":{"path":{"type":"string"},"what":{"type":"string"},\
    "kind":{"type":"string","enum":[\(FolderKind.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: ","))]},\
    "regrows":{"type":"string","enum":["yes","no","unsure"]}},"required":["path","what","kind","regrows"],\
    "additionalProperties":false}}},"required":["overview","suggestions"],"additionalProperties":false}
    """

    /// The map as indented lines. Personal folders show only their size
    /// unless `includePersonal`.
    static func outline(_ map: DiskMap, home: String, includePersonal: Bool, apps: [String],
                        minBytes: Int64 = 100_000_000) -> String {
        var lines: [String] = []
        if let used = map.usedBytes, let total = map.totalBytes, let free = map.freeBytes {
            lines.append("Disk: \(formatBytes(used)) used of \(formatBytes(total)), \(formatBytes(free)) free.")
        }
        if let sys = map.systemBytes, sys > 0 {
            lines.append("About \(formatBytes(sys)) is macOS itself and system data the map doesn't reach.")
        }
        if !apps.isEmpty {
            lines.append("Installed apps: " + apps.sorted().joined(separator: ", "))
        }
        lines.append("")
        func walk(_ n: MapNode, _ depth: Int) {
            let pad = String(repeating: "  ", count: depth)
            let path = tildePath(n.path, home: home)
            let size = formatBytes(n.bytes)
            let frees = n.cleanable > 0 ? " [Roomy frees \(formatBytes(n.cleanable))]" : ""
            let known = n.known.flatMap { $0.isGeneral ? nil : " — \($0.name)" } ?? ""
            switch n.kind {
            case .other, .unreadable:
                return
            case .files:
                lines.append("\(pad)\(path)/ (loose files) \(size)")
            case .bundle:
                lines.append("\(pad)\(path) \(size) (app)\(frees)\(known)")
            case .personal where !includePersonal:
                lines.append("\(pad)\(path) \(size) (your files; contents not shared)")
            default:
                lines.append("\(pad)\(path) \(size)\(frees)\(known)")
                // Inside one tool's cache, model or build folder that Roomy knows,
                // there's nothing more to tell; a folder of many tools' caches goes on.
                if let k = n.known, !k.isGeneral, reviewKinds.contains(k.kind),
                   n.children.allSatisfy({ ($0.known?.owner ?? k.owner) == k.owner }) { return }
                for c in n.children where c.bytes >= minBytes { walk(c, depth + 1) }
            }
        }
        for r in map.roots { walk(r, 0) }
        return lines.joined(separator: "\n")
    }

    /// Your Mac's main folders. The engine never removes one of these whole
    /// (its `PROTECTED` list), so they're never suggested; what's inside may be.
    static let mainFolders = [
        "Applications", "Desktop", "Documents", "Downloads", "Library", "Library/Application Support", "Library/Caches",
        "Library/Containers", "Library/Group Containers", "Library/Logs", "Library/Mobile Documents", "Movies", "Music",
        "Pictures", "Public", ".Trash", ".cache", ".config", ".gnupg", ".local", ".local/bin", ".local/share", ".ssh",
    ]

    /// Keep only real folders from the map, once each, not nested in another
    /// suggestion, never your home or a top folder. Biggest first.
    static func validate(_ reply: AIScanReply, map: DiskMap, home: String,
                         limit: Int = 30) -> [(node: MapNode, item: AIScanReply.Item)] {
        var nodes: [String: MapNode] = [:]
        func index(_ n: MapNode) {
            if n.kind == .folder || n.kind == .bundle { nodes[n.path] = n }
            n.children.forEach(index)
        }
        map.roots.forEach(index)
        let tooBroad: Set<String> = Set(["/", home, "/Users", "/Applications", "/Library", "/System", "/private", "/opt", "/usr"])
            .union(mainFolders.map { home + "/" + $0 })
        var picked: [(node: MapNode, item: AIScanReply.Item)] = []
        for item in reply.suggestions {
            let path = item.path.hasPrefix("~/") ? home + item.path.dropFirst(1) : item.path
            guard let node = nodes[path], !tooBroad.contains(path), !picked.contains(where: { $0.node.path == path }) else { continue }
            picked.append((node, item))
        }
        let paths = picked.map(\.node.path)
        picked.removeAll { p in paths.contains { $0 != p.node.path && p.node.path.hasPrefix($0 + "/") } }
        return Array(picked.sorted { $0.node.bytes > $1.node.bytes }.prefix(limit))
    }

    /// Kinds Roomy reviews when they come back by itself (or always, for logs and installers).
    static let reviewKinds: Set<FolderKind> = [.cache, .aiModels, .buildOutput, .logs, .installers]

    /// Folders Roomy's own list says are worth reviewing, no AI needed: the
    /// most specific known ones, outside your own folders and macOS, that
    /// Roomy's rules don't already clean. Biggest first.
    static func knownCandidates(_ map: DiskMap, home: String, min: Int64 = 50_000_000, limit: Int = 30) -> [MapNode] {
        func worth(_ n: MapNode) -> Bool {
            guard let k = n.known, n.kind == .folder || n.kind == .bundle, reviewKinds.contains(k.kind) else { return false }
            return AdvisorPrompt.decide(kind: k.kind, regrows: k.regrows).verdict == .review
        }
        func yours(_ path: String) -> Bool {
            AdvisorPrompt.yourFolders.contains { path == home + "/" + $0 || path.hasPrefix(home + "/" + $0 + "/") }
        }
        let main = Set(mainFolders.map { home + "/" + $0 })
        func collect(_ n: MapNode) -> [MapNode] {
            guard n.kind != .personal, n.bytes >= min, !yours(n.path) else { return [] }
            let deeper = n.children.flatMap(collect)
            // A folder that holds several tools' caches (~/.cache) gives way to
            // what's inside it; one tool's own folder (uv's cache) stays whole.
            if worth(n), !main.contains(n.path), let owner = n.known?.owner {
                return deeper.allSatisfy { $0.known?.owner == owner } ? [n] : deeper
            }
            return deeper
        }
        let picked = map.roots.flatMap(collect).filter { $0.cleanable * 2 < $0.bytes }
        return Array(picked.sorted { $0.bytes > $1.bytes }.prefix(limit))
    }

    /// Does Clean already list this folder, or most of what's in it?
    static func isListed(_ path: String, bytes: Int64, in findings: [Finding]) -> Bool {
        let real = { (p: String) in p.hasPrefix("/var/") ? "/private" + p : p }
        let path = real(path)
        var inside: Int64 = 0
        for f in findings {
            let p = real(f.path)
            if p == path || path.hasPrefix(p + "/") { return true }
            if p.hasPrefix(path + "/") { inside += f.bytesFreed }
        }
        return inside * 2 >= bytes && inside > 0
    }

    /// Names of the apps in /Applications and ~/Applications.
    static func installedApps(home: String = NSHomeDirectory()) -> [String] {
        let fm = FileManager.default
        return ["/Applications", "/Applications/Utilities", home + "/Applications"].flatMap { dir in
            ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".app") }.map { String($0.dropLast(4)) }
        }
    }
}
