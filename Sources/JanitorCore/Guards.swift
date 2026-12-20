import Foundation

/// Facts gathered once per run that veto removing a path: something has it
/// open or as its cwd, or a LaunchAgent refers to it.
public struct Guards {
    /// Sorted, so `veto` finds a path and what lies under it by binary search.
    var openPaths: [String]
    /// Working directories of processes, sorted like `openPaths`.
    var cwdPaths: [String]
    /// What the watchman daemon holds open for roots someone subscribes to, sorted like `openPaths`.
    var watchmanPaths: [String]
    /// Roots watchman watches with no subscriber. It keeps every root it ever watched, long after
    /// the Metro or Jest that asked for it quit, so these keep nothing in use.
    var idleWatchmanRoots: [String]
    var launchAgentStrings: [(plist: String, value: String)]
    /// Who holds each path, sorted by path like `openPaths`.
    var holderRecords: [Holder]
    /// Whether a held path is still on disk. Asked only for holds under a path being judged, since a
    /// stat can hang on a stalled network mount; lsof also names files deleted while open.
    var exists: (String) -> Bool

    init(openPaths: [String], cwdPaths: [String] = [], watchmanPaths: [String] = [],
         watchmanRoots: [String] = [], idleWatchmanRoots: [String] = [],
         launchAgentStrings: [(plist: String, value: String)], holders: [Holder] = [],
         exists: @escaping (String) -> Bool = { _ in true }) {
        self.openPaths = Set(openPaths).sorted()
        self.cwdPaths = Set(cwdPaths).sorted()
        self.watchmanPaths = Self.subscribedHolds(watchmanPaths, roots: watchmanRoots, idleRoots: idleWatchmanRoots)
        self.idleWatchmanRoots = idleWatchmanRoots.sorted()
        self.launchAgentStrings = launchAgentStrings
        self.holderRecords = holders.sorted { $0.path < $1.path }
        self.exists = exists
    }

    /// Without -b, lsof stats every mount point and file, waiting up to 15 s on each, so
    /// a stalled mount can run it past the timeout. Its paths come from the kernel either way.
    static let lsofArgs = ["lsof", "-n", "-b", "-w", "-Fpcfn"]

    /// Holders that are orphaned and idle for `staleAfterHours` are marked stale; they still veto.
    public static func gather(staleAfterHours: Double = 12) throws -> Guards {
        // Every process of this user: cwd, executables, mapped and open files.
        let r = Shell.run(lsofArgs, timeout: 60)
        // lsof exits 1 over a single unreadable process; no output means no guard at all.
        guard r.status == 0 || (r.status == 1 && !r.stdout.isEmpty) else {
            throw JanitorError("lsof failed, so nothing in use can be told apart: \(r.stderr)")
        }
        let paths = parseLsof(r.stdout)
        let holders = classify(paths.holders, processes: processes() ?? [:], launchdJobs: launchdJobs(),
                               staleAfter: staleAfterHours * 3600)
        let counted = holders.filter { $0.standing != .daemon }
        var agentStrings: [(String, String)] = []
        let dir = Paths.home.appendingPathComponent("Library/LaunchAgents").path
        for name in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] where name.hasSuffix(".plist") {
            let path = dir + "/" + name
            guard let data = FileManager.default.contents(atPath: path),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil)
            else { continue }
            for s in strings(in: plist) { agentStrings.append((name, s)) }
        }
        let watchman = counted.filter { $0.kind != .cwd && $0.process == "watchman" }.map(\.path)
        let roots = watchman.isEmpty ? [] : Watchman.roots()
        return Guards(openPaths: counted.filter { $0.kind != .cwd && $0.process != "watchman" }.map(\.path),
                      cwdPaths: counted.filter { $0.kind == .cwd }.map(\.path),
                      watchmanPaths: watchman,
                      watchmanRoots: roots, idleWatchmanRoots: Watchman.idleRoots(of: roots),
                      launchAgentStrings: agentStrings, holders: holders, exists: { FS.lstatInfo($0) != nil })
    }

    /// What `ps` says about a process.
    struct ProcessFacts: Equatable {
        var ppid: Int
        var running: TimeInterval
        var cpu: TimeInterval
        var hasTerminal: Bool
        var command: String
    }

    static var processes: () -> [Int: ProcessFacts]? = {
        let r = Shell.run(["ps", "-axww", "-o", "pid=,ppid=,etime=,time=,tty=,command="], timeout: 30)
        return r.ok ? parsePs(r.stdout) : nil
    }

    static func parsePs(_ output: String) -> [Int: ProcessFacts] {
        var table: [Int: ProcessFacts] = [:]
        for line in output.split(separator: "\n") {
            let f = line.split(separator: " ", maxSplits: 5, omittingEmptySubsequences: true).map(String.init)
            guard f.count == 6, let pid = Int(f[0]), let ppid = Int(f[1]),
                  let running = duration(f[2]), let cpu = duration(f[3]) else { continue }
            table[pid] = ProcessFacts(ppid: ppid, running: running, cpu: cpu, hasTerminal: f[4] != "??",
                                       command: f[5].trimmingCharacters(in: .whitespaces))
        }
        return table
    }

    /// `ps` times: `[[dd-]hh:]mm:ss` with optional hundredths.
    static func duration(_ text: String) -> TimeInterval? {
        let dayParts = text.split(separator: "-")
        let days = dayParts.count == 2 ? Double(dayParts[0]) : 0
        let clock = dayParts.last!.split(separator: ":").map { Double($0) }
        guard let days, !clock.isEmpty, clock.count <= 3, !clock.contains(nil) else { return nil }
        return days * 86400 + clock.reduce(0.0) { $0 * 60 + $1! }
    }

    /// Pids of the user's launchd jobs: a job parented by launchd is supervised, not orphaned.
    static var launchdJobs: () -> Set<Int> = {
        Set(Shell.run(["launchctl", "list"], timeout: 30).stdout.split(separator: "\n")
            .compactMap { $0.split(separator: "\t").first.flatMap { Int($0) } })
    }

    static func span(_ seconds: TimeInterval) -> String {
        if seconds >= 86400 { return String(format: "%.1f days", seconds / 86400) }
        if seconds >= 3600 { return String(format: "%.1f hours", seconds / 3600) }
        let minutes = Int(seconds / 60)
        return minutes == 1 ? "1 minute" : "\(minutes) minutes"
    }

    /// Daemons that never read their working directory, so a cwd hold by one guards nothing.
    static func isDaemon(_ name: String, command: String) -> Bool {
        ["adb", "watchman"].contains(name) || command.contains("GradleDaemon") || command.contains("KotlinCompileDaemon")
    }

    static func classify(_ holders: [Holder], processes: [Int: ProcessFacts], launchdJobs: Set<Int>,
                         staleAfter: TimeInterval) -> [Holder] {
        holders.map { h in
            var h = h
            guard let pid = h.pid else { return h }
            let facts = processes[pid]
            h.command = facts?.command
            if h.kind == .cwd && isDaemon(h.process, command: facts?.command ?? "") {
                h.standing = .daemon
            } else if let f = facts, f.ppid == 1, !launchdJobs.contains(pid), !f.hasTerminal,
                      f.running >= staleAfter, f.cpu < max(1, f.running / 3600) {
                h.standing = .stale
                h.note = String(format: "orphaned, running %@, %.0f s of CPU", span(f.running), f.cpu)
            }
            return h
        }
    }

    /// Watchman holds each root and every folder above it. A hold whose nearest root is idle keeps
    /// nothing, and neither does a folder above idle roots only.
    static func subscribedHolds(_ holds: [String], roots: [String], idleRoots: [String]) -> [String] {
        func under(_ path: String, _ dir: String) -> Bool { path.hasPrefix(dir + "/") }
        func nearestRoot(_ hold: String) -> String? {
            (roots + idleRoots).filter { hold == $0 || under(hold, $0) }.max { $0.count < $1.count }
        }
        let idle = Set(idleRoots)
        let live = Set(holds).filter { hold in
            if let root = nearestRoot(hold) { return !idle.contains(root) }
            return !idleRoots.contains { under($0, hold) }
        }
        return Set(holds).filter { hold in live.contains(hold) || live.contains { under($0, hold) } }.sorted()
    }

    /// Splits `lsof -Fpcfn` output by descriptor and process: each `n` line names the file of the
    /// `f` line before it, held by the process of the `c` line before that.
    static func parseLsof(_ output: String) -> (open: [String], cwd: [String], watchman: [String], holders: [Holder]) {
        var open: [String] = [], cwd: [String] = [], watchman: [String] = []
        var holders: [Holder] = []
        var command = "", fd = "", pid = 0
        for line in output.split(separator: "\n") {
            if line.hasPrefix("p") {
                command = ""
                pid = Int(line.dropFirst()) ?? 0
            } else if line.hasPrefix("c") {
                command = String(line.dropFirst())
            } else if line.hasPrefix("f") {
                fd = String(line.dropFirst())
            } else if line.hasPrefix("n/") {
                let path = String(line.dropFirst())
                holders.append(Holder(path: path, process: command, pid: pid, kind: Holder.Kind(fd: fd)))
                if fd == "cwd" {
                    cwd.append(path)
                } else if command == "watchman" {
                    watchman.append(path)
                } else {
                    open.append(path)
                }
            }
        }
        return (open, cwd, watchman, holders)
    }

    static func strings(in value: Any) -> [String] {
        switch value {
        case let s as String: return [s]
        case let a as [Any]: return a.flatMap(strings)
        case let d as [String: Any]: return d.values.flatMap(strings)
        default: return []
        }
    }

    /// Why `path` must not be removed, or nil. With `allowingWorkingDirectories`, a process
    /// whose cwd is in it does not count: it is left in a deleted folder. With `allowingWatchman`,
    /// neither does the watchman daemon, which is told to drop its watch before removal.
    public func veto(_ path: String, allowingWorkingDirectories: Bool = false, allowingWatchman: Bool = false) -> String? {
        if let hit = Self.first(at: path, in: openPaths, where: exists) { return "in use (open: \(hit))" + staleNote(hit, path) }
        if !allowingWatchman, let hit = watchmanHold(in: path) { return "in use (open: \(hit))" }
        if !allowingWorkingDirectories, let hit = workingDirectory(in: path) {
            return "in use (working directory: \(hit))" + staleNote(hit, path)
        }
        let prefix = path + "/"
        if let hit = launchAgentStrings.first(where: { $0.value == path || $0.value.contains(prefix) }) {
            return "referenced by LaunchAgent \(hit.plist)"
        }
        return nil
    }

    /// Names the holders of `hit` when every one of them is stale, and how to stop them.
    func staleNote(_ hit: String, _ target: String) -> String {
        let start = Self.lowerBound(hit, in: holderRecords.lazy.map(\.path))
        let holding = holderRecords[start...].prefix { $0.path == hit }.filter { $0.standing != .daemon }
        guard !holding.isEmpty, holding.allSatisfy({ $0.standing == .stale }) else { return "" }
        let names = Set(holding.map { "\($0.process) (pid \($0.pid ?? 0))" }).sorted().joined(separator: ", ")
        return " by a stale process, \(names): \(holding[holding.startIndex].note ?? "orphaned and idle"); "
            + "`janitor stop-holders \(target)` can stop it"
    }

    /// A process working directory at or under `path`.
    public func workingDirectory(in path: String) -> String? { Self.first(at: path, in: cwdPaths, where: exists) }

    /// The working directory of process `pid`, if lsof saw it.
    public func workingDirectory(ofProcess pid: Int) -> String? {
        holderRecords.first { $0.pid == pid && $0.kind == .cwd }?.path
    }

    /// A path at or under `path` that the watchman daemon holds open for a subscribed root.
    public func watchmanHold(in path: String) -> String? { Self.first(at: path, in: watchmanPaths, where: exists) }

    /// Idle watchman roots at or under `path`, which go with it.
    public func idleWatches(in path: String) -> [String] {
        idleWatchmanRoots.filter { $0 == path || $0.hasPrefix(path + "/") }
    }

    static let idleWatchNote = "watchman watches it with no subscriber, so that watch is dropped first"

    /// Has watchman drop its idle watches on `path` before it is removed.
    func dropIdleWatches(in path: String) {
        for root in idleWatches(in: path) { Watchman.run(["watch-del", root]) }
    }

    /// What `veto` let through for a merged, idle worktree, or nil when nothing holds it.
    public func idleHolders(in path: String) -> String? {
        switch (workingDirectory(in: path) != nil, watchmanHold(in: path) != nil) {
        case (true, true): return "in use only as a shell's working directory and by watchman"
        case (true, false): return "in use only as a shell's working directory"
        case (false, true): return "held only by watchman"
        case (false, false): return nil
        }
    }

    /// Every process holding `path` or something under it, and every LaunchAgent naming it.
    public func holders(in path: String) -> [Holder] {
        let prefix = path + "/"
        let start = Self.lowerBound(path, in: holderRecords.lazy.map(\.path))
        let held = holderRecords[start...].prefix { $0.path == path || $0.path.hasPrefix(prefix) }.map { h in
            var h = h
            if h.pid != nil, !exists(h.path) {
                h.standing = .deletedFile
                h.note = nil
            }
            return h
        }
        let agents = launchAgentStrings.filter { $0.value == path || $0.value.contains(prefix) }
            .map { Holder(path: $0.value, process: $0.plist, pid: nil, kind: .launchAgent) }
        return Array(held) + agents
    }

    static func lowerBound<C: RandomAccessCollection>(_ key: String, in sorted: C) -> C.Index where C.Element == String {
        var lo = sorted.startIndex, hi = sorted.endIndex
        while lo < hi {
            let mid = sorted.index(lo, offsetBy: sorted.distance(from: lo, to: hi) / 2)
            if sorted[mid] < key { lo = sorted.index(after: mid) } else { hi = mid }
        }
        return lo
    }

    /// `path` itself or the first entry under it that `keep` accepts, in a sorted list.
    static func first(at path: String, in sorted: [String], where keep: (String) -> Bool = { _ in true }) -> String? {
        let exact = lowerBound(path, in: sorted)
        if exact < sorted.count, sorted[exact] == path, keep(path) { return path }
        // Everything under a folder sorts together, starting at the first string not below `path/`.
        let prefix = path + "/"
        return sorted[lowerBound(prefix, in: sorted)...].prefix { $0.hasPrefix(prefix) }.first(where: keep)
    }
}

/// A process, or a LaunchAgent, holding a path.
public struct Holder: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case cwd
        case openFile = "open-file"
        case executable
        case launchAgent = "launch-agent"

        init(fd: String) {
            switch fd {
            case "cwd": self = .cwd
            case "txt": self = .executable
            default: self = .openFile
            }
        }
    }

    /// How much a hold counts. Holds of a deleted file and a daemon's working directory never veto.
    public enum Standing: String, Codable, Sendable {
        /// The file was deleted while open; `lsof` still names it.
        case deletedFile = "deleted-file"
        /// A daemon that never uses its working directory.
        case daemon
        /// Its parent is gone, it has no terminal and no launchd job, and it has been idle for hours.
        case stale
    }

    public var path: String
    /// The command name, or the plist file name for a LaunchAgent.
    public var process: String
    public var pid: Int?
    public var kind: Kind
    public var standing: Standing? = nil
    /// The full command line.
    public var command: String? = nil
    public var note: String? = nil
}

/// The watchman daemon, asked to drop its watches on a folder about to go.
enum Watchman {
    static var run: ([String]) -> ShellResult = { Shell.run(["watchman", "--no-spawn"] + $0, timeout: 30) }

    struct WatchList: Codable { var roots: [String] }

    /// Empty when watchman is missing, not running or fails.
    static func roots() -> [String] {
        let r = run(["watch-list"])
        guard r.ok, let list = try? JSONDecoder().decode(WatchList.self, from: Data(r.stdout.utf8)) else { return [] }
        return list.roots
    }

    /// Those of `roots` with no subscription; a root whose subscriptions cannot be read is not idle.
    static func idleRoots(of roots: [String]) -> [String] {
        roots.filter { root in
            let r = run(["debug-get-subscriptions", root])
            let reply = r.ok ? try? JSONSerialization.jsonObject(with: Data(r.stdout.utf8)) as? [String: Any] : nil
            return (reply?["subscriptions"] as? [Any])?.isEmpty == true
        }
    }

    static func unwatch(_ path: String) {
        for root in roots() where root == path || root.hasPrefix(path + "/") {
            run(["watch-del", root])
        }
    }
}

/// Home folders no walk enters. macOS asks the user before a process reads Desktop,
/// Documents or Downloads, unless it has Full Disk Access; a background job must not
/// ask, so without it they are skipped. Music and Pictures hold media libraries,
/// never checkouts, and reading them asks for media access.
public enum Privacy {
    /// Each opens only with Full Disk Access, and checking asks nothing. Some are missing on
    /// some Macs (the per-user TCC.db is absent on recent macOS), so any one opening is enough.
    static let probes = [
        "/Library/Application Support/com.apple.TCC/TCC.db",
        Paths.home.path + "/Library/Application Support/com.apple.TCC/TCC.db",
        Paths.home.path + "/Library/Safari",
        Paths.home.path + "/Library/Containers/com.apple.stocks",
    ]

    public static var hasFullDiskAccess: Bool { canOpenAny(probes) }

    static func canOpenAny(_ paths: [String]) -> Bool {
        paths.contains { path in
            let fd = open(path, O_RDONLY)
            if fd >= 0 { close(fd) }
            return fd >= 0
        }
    }

    public static let askingFolders = ["Desktop", "Documents", "Downloads"].map { Paths.home.path + "/" + $0 }

    public static func unwalked(fullDiskAccess: Bool = hasFullDiskAccess) -> [String] {
        ["Music", "Pictures"].map { Paths.home.path + "/" + $0 } + (fullDiskAccess ? [] : askingFolders)
    }
}
