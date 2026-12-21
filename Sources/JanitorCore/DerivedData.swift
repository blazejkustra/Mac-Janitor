import Foundation

/// Xcode DerivedData wherever a build put it, found by the `info.plist` Xcode writes at its root.
enum DerivedData {
    /// What Xcode makes again. Logs, test results and anything else in the folder stay.
    static let regenerable = ["Build", "Index.noindex", "ModuleCache.noindex", "CompilationCache.noindex",
                              "SDKExplicitPrecompiledModules", "SDKStatCaches.noindex", "SourcePackages"]
    static let markers = ["Build", "ModuleCache.noindex", "Index.noindex"]
    /// How long a folder whose project was deleted must sit unused before it goes.
    static let deletedProjectIdleHours = 24.0

    static var processes: () -> [(pid: Int, command: String)]? = {
        let r = Shell.run(["ps", "-axww", "-o", "pid=,command="], timeout: 30)
        guard r.ok else { return nil }
        return lines(r.stdout).compactMap { line in
            let f = line.split(separator: " ", maxSplits: 1)
            guard f.count == 2, let pid = Int(f[0]) else { return nil }
            return (pid, String(f[1]))
        }
    }

    struct Info {
        var workspace: String
        var lastAccessed: Date?
    }

    static func info(_ root: String) -> Info? {
        guard let data = FileManager.default.contents(atPath: root + "/info.plist"),
              let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let workspace = plist["WorkspacePath"] as? String else { return nil }
        return Info(workspace: workspace, lastAccessed: plist["LastAccessedDate"] as? Date)
    }

    /// The project a DerivedData folder was built from, if it was deleted.
    static func deletedProject(of root: String) -> String? {
        info(root).map(\.workspace).flatMap { FS.isDeleted($0) ? $0 : nil }
    }

    static func isRoot(_ path: String) -> Bool {
        FS.exists(path + "/info.plist") && markers.contains { FS.isDirectory(path + "/" + $0) } && info(path) != nil
    }

    /// The `-derivedDataPath` of each running xcodebuild, made absolute with its working directory.
    static func buildPaths(guards: Guards) -> [(pid: Int, path: String)]? {
        processes().map { list in
            list.compactMap { p -> (Int, String)? in
                let args = p.command.split(separator: " ").map(String.init)
                guard let tool = args.first, (tool as NSString).lastPathComponent == "xcodebuild",
                      let i = args.firstIndex(of: "-derivedDataPath"), i + 1 < args.count else { return nil }
                let path = args[i + 1]
                if path.hasPrefix("/") { return (p.pid, FS.normalize(path)) }
                guard let cwd = guards.workingDirectory(ofProcess: p.pid) else { return (p.pid, path) }
                return (p.pid, FS.normalize(cwd + "/" + path))
            }
        }
    }

    /// The regenerable parts of each folder neither Xcode nor a build used for `buildIdleDays`.
    static func plan(_ roots: [String], cfg: Config, guards: Guards, now: Date, owner: (String) -> String?,
                     skips: inout [Skip], issues: inout [Issue]) -> [Action] {
        guard !roots.isEmpty else { return [] }
        guard let builds = buildPaths(guards: guards) else {
            issues.append(Issue(.build, "ps failed, so DerivedData folders a running xcodebuild uses cannot be told apart"))
            return []
        }
        let cutoff = now.addingTimeInterval(-cfg.buildIdleDays * 86400)
        var actions: [Action] = []
        for root in roots.sorted() where owner(root) == nil {
            guard let info = info(root), let newest = FS.newestMTime(root, newerThan: cutoff) else { continue }
            let used = max(newest, info.lastAccessed ?? .distantPast)
            guard used <= cutoff else { continue }
            let project = ((info.workspace as NSString).lastPathComponent as NSString).deletingPathExtension
            let reason = "Xcode DerivedData of \(project), unused for \(days(used, now)) days"
            let building = builds.first { root == $0.path || root.hasPrefix($0.path + "/") || $0.path.hasPrefix(root + "/") }
            for part in regenerable.map({ root + "/" + $0 }) where FS.exists(part) {
                if let b = building {
                    skips.append(Skip(category: .build, target: part, reason: "\(reason), but xcodebuild (pid \(b.pid)) builds into it"))
                } else if let a = planPath(.build, part, reason: reason, cfg: cfg, guards: guards, container: root, skips: &skips) {
                    actions.append(a)
                }
            }
        }
        return actions
    }
}
