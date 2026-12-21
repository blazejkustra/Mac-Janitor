import Foundation

/// Shared caches that some build reads every day, so they are never idle as a whole: judged
/// by the entries inside them, and cleaned with the tool's own command where it has one.
enum ToolCaches {
    /// A cache folder whose removable entries sit `depth` folders down; with `files`, plain files
    /// there are entries too, where elsewhere they are the tool's own bookkeeping.
    struct Layer {
        var path: String
        var depth: Int
        var files = false
    }

    static var userCacheDir = FS.darwinDir(_CS_DARWIN_USER_CACHE_DIR).map(FS.canonical)

    /// Found inside the configured cache roots, so a run never reaches a cache outside them.
    static func layers(_ cfg: Config) -> [Layer] {
        cfg.cacheRoots.map(FS.canonical).flatMap { root -> [Layer] in
            if root.hasSuffix("/Library/Caches") {
                return [Layer(path: root + "/CocoaPods/Pods/Release", depth: 2),
                        Layer(path: root + "/CocoaPods/Pods/External", depth: 2),
                        Layer(path: root + "/org.swift.swiftpm/repositories", depth: 1),
                        Layer(path: root + "/org.swift.swiftpm/artifacts", depth: 1, files: true)]
            }
            if root.hasSuffix("/Xcode/DerivedData") { return [Layer(path: root + "/ModuleCache.noindex", depth: 1)] }
            if root == userCacheDir { return [Layer(path: root + "/clang/ModuleCache", depth: 1)] }
            return []
        }
    }

    static func playwright(_ cfg: Config) -> [String] {
        cfg.cacheRoots.map(FS.canonical).filter { $0.hasSuffix("/Library/Caches") }.map { $0 + "/ms-playwright" }
    }

    /// A tool's own cleanup of its cache: `tool arguments`, pointed at `cache` by `location`.
    struct Cleanup {
        var tool: String
        var cache: String
        var arguments: [String]
        var location: [String] = []
        var what: String

        var shown: String { ([tool] + arguments).joined(separator: " ") }
        var command: [String] { [tool] + arguments + location }
    }

    /// Program or script names that mean the tool is running, and its cleanup must wait.
    static let processNames = [
        "npm": ["npm", "npx", "npm-cli.js", "npx-cli.js"],
        "uv": ["uv", "uvx"],
        "brew": ["brew", "brew.sh", "brew.rb"],
        "pnpm": ["pnpm", "pnpx", "pnpm.cjs", "pnpm.mjs"],
    ]

    /// `brew cleanup` cleans the Homebrew install too, so it runs only for the cache brew itself uses.
    static var brewCache = ProcessInfo.processInfo.environment["HOMEBREW_CACHE"]
        ?? String(cString: getpwuid(getuid()).pointee.pw_dir) + "/Library/Caches/Homebrew"

    static func cleanups(_ cfg: Config) -> [Cleanup] {
        cfg.cacheRoots.map(FS.canonical).compactMap { root -> Cleanup? in
            let parent = (root as NSString).deletingLastPathComponent
            if root.hasSuffix("/.npm/_npx") {
                return Cleanup(tool: "npm", cache: parent + "/_cacache", arguments: ["cache", "verify"],
                               location: ["--cache", parent], what: "unreferenced downloads")
            }
            if root.hasSuffix("/.cache") {
                return Cleanup(tool: "uv", cache: root + "/uv", arguments: ["cache", "prune"],
                               location: ["--cache-dir", root + "/uv"], what: "unused packages and environments")
            }
            if root.hasSuffix("/pnpm/store"), let version = newestStoreVersion(root) {
                return Cleanup(tool: "pnpm", cache: root + "/" + version, arguments: ["store", "prune"],
                               location: ["--store-dir", root], what: "packages no project uses")
            }
            if root.hasSuffix("/Library/Caches"), root + "/Homebrew" == FS.canonical(brewCache) {
                return Cleanup(tool: "brew", cache: root + "/Homebrew", arguments: ["cleanup", "--prune=\(Int(cfg.sharedCacheIdleDays))"],
                               what: "old versions and downloads")
            }
            return nil
        }
    }

    /// pnpm keeps each store format in its own `vN` folder and reads only the newest.
    static func newestStoreVersion(_ store: String) -> String? {
        ((try? FileManager.default.contentsOfDirectory(atPath: store)) ?? [])
            .filter { $0.hasPrefix("v") && Int($0.dropFirst()) != nil }
            .max { Int($0.dropFirst())! < Int($1.dropFirst())! }
    }

    static var stampDir = Paths.support.appendingPathComponent("tool-cleanup").path

    static var processes: () -> [(pid: Int, command: String)]? = {
        let r = Shell.run(["ps", "-axww", "-o", "pid=,command="], timeout: 30)
        guard r.ok else { return nil }
        return lines(r.stdout).compactMap { line in
            let f = line.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1)
            guard f.count == 2, let pid = Int(f[0]) else { return nil }
            return (pid, String(f[1]))
        }
    }

    /// Where launchd jobs find nothing: node version managers and per-user installs.
    static var searchPath: [String] {
        let home = Paths.home.path
        let nvm = home + "/.nvm/versions/node"
        let nodes = ((try? FileManager.default.contentsOfDirectory(atPath: nvm)) ?? [])
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
            .map { nvm + "/" + $0 + "/bin" }
        let inherited = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        return inherited + Shell.path.split(separator: ":").map(String.init) + nodes
            + [home + "/Library/pnpm", home + "/.local/bin", home + "/.cargo/bin"]
    }

    static var locate: (String) -> String? = { tool in
        searchPath.lazy.map { $0 + "/" + tool }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// A process whose program or script is the tool, such as `node …/bin/pnpm install`.
    static func running(_ names: [String], in list: [(pid: Int, command: String)]) -> Int? {
        let me = Int(getpid())
        return list.first { p in
            p.pid != me && p.command.split(separator: " ").prefix(2).contains { names.contains(($0 as NSString).lastPathComponent) }
        }?.pid
    }

    static func plan(_ cfg: Config, guards: Guards, now: Date, planned: [String],
                     skips: inout [Skip], issues: inout [Issue]) -> [Action] {
        func covered(_ path: String) -> Bool { planned.contains { path == $0 || path.hasPrefix($0 + "/") } }
        let sharedCutoff = now.addingTimeInterval(-cfg.sharedCacheIdleDays * 86400)
        var actions: [Action] = []
        for unit in layers(cfg).flatMap(units) where !covered(unit) {
            ScanProgress.folder(unit)
            guard let used = FS.lastUsed(unit, newerThan: sharedCutoff), used <= sharedCutoff else { continue }
            if let a = planPath(.cache, unit, reason: "unused for \(days(used, now)) days", cfg: cfg, guards: guards, skips: &skips) {
                actions.append(a)
            }
        }
        let dayAgo = now.addingTimeInterval(-86400)
        for browser in playwright(cfg).flatMap({ unreferencedBrowsers(in: $0) ?? [] }) where !covered(browser) {
            guard let used = FS.lastUsed(browser, newerThan: dayAgo), used <= dayAgo else { continue }
            let reason = "a Playwright browser no installed Playwright uses, unused for \(days(used, now)) days"
            if let a = planPath(.cache, browser, reason: reason, cfg: cfg, guards: guards, skips: &skips) { actions.append(a) }
        }
        actions += cleanupActions(cfg, guards: guards, now: now, covered: covered, skips: &skips, issues: &issues)
        return actions
    }

    static func cleanupActions(_ cfg: Config, guards: Guards, now: Date, covered: (String) -> Bool,
                               skips: inout [Skip], issues: inout [Issue]) -> [Action] {
        let cutoff = now.addingTimeInterval(-cfg.cacheIdleDays * 86400)
        let due = cleanups(cfg).filter { FS.isDirectory($0.cache) && !covered($0.cache) && locate($0.tool) != nil }
        guard !due.isEmpty else { return [] }
        guard let list = processes() else {
            issues.append(Issue(.cache, "ps failed, so tool cache cleanups wait for a run that can tell they are not running"))
            return []
        }
        var actions: [Action] = []
        for c in due {
            if let used = FS.lastUsed(c.cache, newerThan: cutoff), used <= cutoff {
                if let a = planPath(.cache, c.cache, reason: "unused for \(days(used, now)) days", cfg: cfg, guards: guards,
                                    skips: &skips) { actions.append(a) }
                continue
            }
            guard (lastRun(c.tool) ?? .distantPast) <= cutoff else { continue }
            let reason = "\(c.what), removed with \(c.shown)"
            if let pid = running(processNames[c.tool] ?? [c.tool], in: list) {
                skips.append(Skip(category: .cache, target: c.cache, reason: "\(reason), but \(c.tool) is running (pid \(pid))"))
            } else if var a = planPath(.cache, c.cache, reason: reason, cfg: cfg, guards: guards, bytes: 0, skips: &skips) {
                a.command = c.command
                actions.append(a)
            }
        }
        return actions
    }

    /// Each folder `layer.depth` levels into the layer, and each file there if the layer counts files.
    static func units(_ layer: Layer) -> [String] {
        var level = [layer.path]
        for step in 1...layer.depth {
            let files = layer.files && step == layer.depth
            level = level.flatMap { dir in
                ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted().map { dir + "/" + $0 }
                    .filter { path in
                        let type = FS.lstatInfo(path).map { $0.st_mode & S_IFMT }
                        return type == S_IFDIR || files && type == S_IFREG
                    }
            }
        }
        return level == [layer.path] ? [] : level
    }

    /// Playwright's own rule: a browser folder no live `.links` entry's `browsers.json` names
    /// goes on its next install. Nil when a link cannot be read, so nothing is judged.
    static func unreferencedBrowsers(in dir: String) -> [String]? {
        guard let links = try? FileManager.default.contentsOfDirectory(atPath: dir + "/.links") else { return nil }
        var used = Set<String>()
        for link in links {
            guard let target = try? String(contentsOfFile: dir + "/.links/" + link, encoding: .utf8) else { return nil }
            let manifest = target.trimmingCharacters(in: .whitespacesAndNewlines) + "/browsers.json"
            guard FS.exists(manifest) else { continue }
            guard let names = browserFolders(manifest) else { return nil }
            used.formUnion(names)
        }
        let browsers = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter(isBrowserFolder)
        return browsers.filter { !used.contains($0) }.sorted().map { dir + "/" + $0 }
    }

    /// `chromium-headless-shell` revision 1148 lives in `chromium_headless_shell-1148`;
    /// a platform override of the revision counts as used too.
    static func browserFolders(_ manifest: String) -> Set<String>? {
        guard let data = FileManager.default.contents(atPath: manifest),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let browsers = json["browsers"] as? [[String: Any]] else { return nil }
        var folders = Set<String>()
        for browser in browsers {
            guard let name = browser["name"] as? String, let revision = browser["revision"] as? String else { return nil }
            let overrides = (browser["revisionOverrides"] as? [String: String]).map { Array($0.values) } ?? []
            for r in [revision] + overrides { folders.insert(name.replacingOccurrences(of: "-", with: "_") + "-" + r) }
        }
        return folders
    }

    static func isBrowserFolder(_ name: String) -> Bool {
        let parts = name.split(separator: "-")
        return parts.count == 2 && parts[1].allSatisfy(\.isNumber) && parts[0].allSatisfy { $0.isLowercase || $0 == "_" }
    }

    static func lastRun(_ tool: String) -> Date? {
        FS.lstatInfo(stampDir + "/" + tool).map(FS.mtime)
    }

    /// Why a planned cleanup must wait now, or nil.
    static func busy(_ a: Action) -> String? {
        guard let tool = a.command?.first else { return nil }
        guard let list = processes() else { return "ps failed" }
        return running(processNames[tool] ?? [tool], in: list).map { "\(tool) is running (pid \($0))" }
    }

    static var runTool: ([String]) -> ShellResult = { Shell.run($0, timeout: 1800) }

    /// Runs the tool's cleanup; what it freed is how much the cache shrank.
    static func execute(_ a: Action) -> Action {
        var a = a
        guard let command = a.command, let tool = locate(command[0]) else {
            a.status = .failed
            a.error = "\(a.command?.first ?? "tool") not found"
            return a
        }
        let before = FS.reclaimableSize(a.target)
        let dir = (tool as NSString).deletingLastPathComponent
        let r = runTool(["PATH=\(dir):\(Shell.path)", "HOMEBREW_NO_AUTO_UPDATE=1", tool] + command.dropFirst())
        a.bytes = max(0, before - FS.reclaimableSize(a.target))
        if r.ok {
            a.status = .removed
            try? FileManager.default.createDirectory(atPath: stampDir, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: stampDir + "/" + command[0], contents: nil)
        } else {
            a.status = .failed
            a.error = String((r.stderr.isEmpty ? r.stdout : r.stderr).suffix(500))
        }
        return a
    }
}
