import Foundation

/// Paths no rule covers, removed by hand: moved aside first and deleted for good a day later.
public enum Quarantine {
    static var dir = Paths.support.appendingPathComponent("quarantine").path
    static let metaName = "origin.json"
    public static let keepFor: TimeInterval = 86400

    public struct Entry: Codable, Sendable {
        public var path: String
        public var quarantined: String
        public var reason: String
        public var bytes: Int64
        public var movedAt: Date
        public var deleteAfter: Date { movedAt.addingTimeInterval(Quarantine.keepFor) }
    }

    /// Folders nothing removes by hand, wherever they sit: they or what is in them hold keys,
    /// synced documents or the app's own state. ~/Library itself is refused too, but not what is in it.
    static func untouchable(home: String) -> [String] {
        [home + "/Library/Keychains", home + "/Library/Mobile Documents", home + "/.ssh", home + "/.gnupg",
         Paths.support.path]
    }

    /// Why `path` cannot be quarantined, or nil.
    public static func refusal(_ path: String, cfg: Config, guards: Guards, home: String = Paths.home.path) -> String? {
        let untouchable = untouchable(home: home)
        guard FS.lstatInfo(path) != nil else { return "\(path) does not exist" }
        guard path.hasPrefix(home + "/") || path.hasPrefix("/private/tmp/") else {
            return "only paths in the home folder or /private/tmp can be removed by hand"
        }
        if path == home + "/Library" { return "\(path) is never removed by hand" }
        if let p = untouchable.first(where: { path == $0 || $0.hasPrefix(path + "/") }) {
            return path == p ? "\(p) is never removed by hand" : "\(path) contains \(p), which is never removed by hand"
        }
        if let p = untouchable.first(where: { path.hasPrefix($0 + "/") }) {
            return "\(path) is inside \(p), which is never removed by hand"
        }
        let roots = [cfg.avdHome, cfg.scratchpadRoot, cfg.trashDir, cfg.salvageDir, cfg.worktreeSearchRoot] + cfg.scratchRoots + cfg.cacheRoots
        if let root = roots.map(FS.canonical).first(where: { path == $0 || $0.hasPrefix(path + "/") }) {
            return "it is or contains \(root), a folder Mac Janitor's rules work in"
        }
        if cfg.isKept(path) { return "pinned by \(cfg.keepEntries(for: path).joined(separator: ", "))" }
        if let checkout = gitCheckout(in: path) { return "it holds the git checkout \(checkout); the worktree rules decide on it" }
        if let veto = guards.veto(path) { return veto }
        guard sameVolume(path, dir) else { return "it is on another volume than \(dir), so it cannot be moved aside" }
        return nil
    }

    static func gitCheckout(in path: String) -> String? {
        if FS.exists(path + "/.git") { return path }
        var found: String?
        FS.walk(path) { p, name, _, stop in
            if name == ".git" {
                found = (p as NSString).deletingLastPathComponent
                stop = true
            }
            return true
        }
        return found
    }

    static func sameVolume(_ path: String, _ other: String) -> Bool {
        var existing = other
        while FS.lstatInfo(existing) == nil && existing != "/" { existing = (existing as NSString).deletingLastPathComponent }
        guard let a = FS.lstatInfo(path), let b = FS.lstatInfo(existing) else { return false }
        return a.st_dev == b.st_dev
    }

    /// Moves `path` into its own folder in the quarantine, beside a note of where it came from.
    public static func move(_ path: String, reason: String, now: Date = Date()) throws -> Entry {
        try Safety.check(path)
        let stamp = ISO8601DateFormatter().string(from: now).replacingOccurrences(of: ":", with: "-")
        let folder = dir + "/" + stamp + "-" + UUID().uuidString.prefix(8)
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let entry = Entry(path: path, quarantined: folder + "/" + (path as NSString).lastPathComponent, reason: reason,
                          bytes: FS.reclaimableSize(path), movedAt: now)
        try JSONEncoder.janitor.encode(entry).write(to: URL(fileURLWithPath: folder + "/" + metaName))
        guard rename(path, entry.quarantined) == 0 else {
            let error = String(cString: strerror(errno))
            try? FileManager.default.removeItem(atPath: folder)
            throw JanitorError("could not move \(path) aside: \(error)")
        }
        try? Janitor.appendHistory(["startedAt": ISO8601DateFormatter().string(from: now), "uncovered": true,
                                    "path": path, "removedBytes": entry.bytes, "reason": reason])
        return entry
    }

    public static func entries() -> [Entry] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted().compactMap { name in
            FileManager.default.contents(atPath: dir + "/" + name + "/" + metaName)
                .flatMap { try? JSONDecoder.janitor.decode(Entry.self, from: $0) }
        }
    }

    /// Deletes what has sat in the quarantine for a day.
    static func prune(now: Date, log: (String) -> Void) {
        for entry in entries() where entry.deleteAfter <= now {
            let folder = (entry.quarantined as NSString).deletingLastPathComponent
            do {
                try FS.removeTree(folder)
                log("deleted quarantined \(entry.path), moved aside \(ISO8601DateFormatter().string(from: entry.movedAt))")
            } catch {
                log("could not delete quarantined \(entry.path): \(error)")
            }
        }
    }
}
