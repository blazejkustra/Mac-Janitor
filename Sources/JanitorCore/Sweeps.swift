import Foundation

/// Plans removing `target`, or records why not: it is kept, or it or `container` is in use.
func planPath(_ category: Category, _ target: String, reason: String, cfg: Config, guards: Guards,
              container: String? = nil, bytes: Int64? = nil, skips: inout [Skip]) -> Action? {
    if cfg.isKept(target) {
        skips.append(Skip(category: category, target: target, reason: "kept", kept: true, bytes: measure(target)))
        return nil
    }
    if let veto = guards.veto(target) ?? container.flatMap({ guards.veto($0) }) {
        skips.append(Skip(category: category, target: target, reason: "\(reason), but \(veto)"))
        return nil
    }
    let note = guards.idleWatches(in: target).isEmpty ? "" : "; " + Guards.idleWatchNote
    return Action(category: category, target: target, reason: reason + note, bytes: bytes ?? measure(target), status: .planned)
}

/// A clean acts on what a preview measured; measuring again walks every file it is about to skip.
func measure(_ path: String) -> Int64 { FS.deferRemoval ? 0 : FS.reclaimableSize(path) }

func removePath(_ a: Action) -> Action {
    var a = a
    do {
        try FS.remove(a.target)
        a.status = .removed
    } catch {
        a.status = .failed
        a.error = "\(error)"
    }
    return a
}

func days(_ from: Date, _ to: Date) -> Int { Int(to.timeIntervalSince(from) / 86400) }

enum TrashJanitor {
    /// Moving an item into the Trash renames it, which sets its ctime, so that is when it
    /// was trashed. A later chmod or xattr change sets it too, which only delays removal.
    static func plan(_ cfg: Config, guards: Guards, now: Date, skips: inout [Skip], issues: inout [Issue]) -> [Action] {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: cfg.trashDir)
        } catch {
            if FS.exists(cfg.trashDir) {
                issues.append(Issue(.trash, "cannot read \(cfg.trashDir); give janitor Full Disk Access in "
                                    + "System Settings > Privacy & Security"))
            }
            return []
        }
        let cutoff = now.addingTimeInterval(-cfg.trashIdleDays * 86400)
        return names.sorted().compactMap { name -> Action? in
            let path = cfg.trashDir + "/" + name
            guard name != ".DS_Store", let st = FS.lstatInfo(path), FS.ctime(st) < cutoff else { return nil }
            return planPath(.trash, path, reason: "in the Trash for \(days(FS.ctime(st), now)) days",
                            cfg: cfg, guards: guards, skips: &skips)
        }
    }
}

enum CacheJanitor {
    static var defaultRoots: [String] {
        let home = Paths.home.path
        var roots = [
            "Library/Caches", "Library/Developer/Xcode/DerivedData",
            "Library/Developer/Xcode/iOS DeviceSupport", "Library/Developer/Xcode/watchOS DeviceSupport",
            "Library/Developer/Xcode/tvOS DeviceSupport", "Library/Developer/CoreSimulator/Caches",
            "Library/pnpm/store", ".gradle/caches", ".gradle/wrapper/dists", ".gradle/daemon",
            ".npm/_npx", ".cache", ".pub-cache/hosted/pub.dev", ".bun/install/cache", ".yarn/berry/cache",
            ".android/cache",
        ].map { home + "/" + $0 }
        // The per-user cache folder under /var/folders.
        if let dir = FS.darwinDir(_CS_DARWIN_USER_CACHE_DIR) { roots.append(dir) }
        return roots
    }

    /// Each entry directly in a root goes once nothing under it was written or read for
    /// `cacheIdleDays`, or for the DerivedData of a deleted project, a day. macOS's own caches
    /// are left to macOS.
    static func plan(_ cfg: Config, guards: Guards, now: Date, skips: inout [Skip]) -> [Action] {
        let idleCutoff = now.addingTimeInterval(-cfg.cacheIdleDays * 86400)
        let deletedProjectCutoff = max(idleCutoff, now.addingTimeInterval(-DerivedData.deletedProjectIdleHours * 3600))
        var actions: [Action] = []
        for root in cfg.cacheRoots.map(FS.canonical) {
            let isDerivedData = (root as NSString).lastPathComponent == "DerivedData"
            for name in ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []).sorted()
            where name != ".DS_Store" && !name.hasPrefix("com.apple.") {
                let path = root + "/" + name
                guard !FS.isProtectedByMacOS(path) else { continue }
                ScanProgress.folder(path)
                guard !FS.isSymlink(path) else { continue }
                let deletedProject = isDerivedData ? DerivedData.deletedProject(of: path) : nil
                let cutoff = deletedProject == nil ? idleCutoff : deletedProjectCutoff
                // Looking up the project reads its info.plist, which would count as use.
                guard let used = FS.lastUsed(path, newerThan: cutoff, ignoringReadsOf: isDerivedData ? path + "/info.plist" : nil),
                      used <= cutoff else { continue }
                let gone = deletedProject.map { "its project \($0) no longer exists, " } ?? ""
                if let a = planPath(.cache, path, reason: "\(gone)unused for \(days(used, now)) days",
                                    cfg: cfg, guards: guards, skips: &skips) { actions.append(a) }
            }
        }
        return actions
    }
}

/// One walk of the search root, finding build output in git checkouts and large files.
struct HomeScan {
    /// Build or install output, and the project it belongs to.
    var artifacts: [(path: String, project: String)] = []
    var largeFiles: [String] = []
    /// Xcode DerivedData folders, wherever a build put them (`-derivedDataPath`).
    var derivedData: [String] = []

    /// Adds what a walk of another root found; roots may overlap.
    mutating func add(_ other: HomeScan) {
        let seen = Set(artifacts.map(\.path) + largeFiles + derivedData)
        artifacts += other.artifacts.filter { !seen.contains($0.path) }
        largeFiles += other.largeFiles.filter { !seen.contains($0) }
        derivedData += other.derivedData.filter { !seen.contains($0) }
    }

    /// Regenerated by a build or install, by name ("prefix*" matches names that start with
    /// it), and an entry beside one that shows it is that ("*.ext" matches any name with
    /// that extension).
    static let artifactMarkers: [String: [String]] = [
        "node_modules": js, ".next": js, ".nuxt": js, ".svelte-kit": js, ".turbo": js, ".parcel-cache": js, ".angular": js,
        "Pods": ["Podfile"],
        "build": gradle + xcode + cmake + meson + ["pubspec.yaml"],
        ".gradle": gradle + ["settings.gradle", "settings.gradle.kts"],
        ".cxx": gradle,
        "out": cmake,
        "cmake-build-*": cmake,
        "builddir": meson,
        "target": ["Cargo.toml", "pom.xml", "build.sbt"],
        ".bloop": scala,
        ".metals": scala,
        ".build": ["Package.swift"],
        ".venv": python, "venv": python, ".mypy_cache": python,
        ".tox": ["tox.ini", "pyproject.toml", "setup.cfg"],
        ".nox": ["noxfile.py"],
        "bin": dotnet, "obj": dotnet,
        "_build": ["mix.exs", "rebar.config"],
        "deps": ["mix.exs"],
        ".stack-work": ["stack.yaml", "package.yaml", "*.cabal"],
        "dist-newstyle": ["cabal.project", "*.cabal"],
        ".zig-cache": zig, "zig-cache": zig, "zig-out": zig,
        ".dart_tool": ["pubspec.yaml"],
        "elm-stuff": ["elm.json"],
    ]
    private static let js = ["package.json"]
    private static let gradle = ["build.gradle", "build.gradle.kts"]
    private static let xcode = ["*.xcodeproj", "*.xcworkspace"]
    private static let cmake = ["CMakeLists.txt"]
    private static let meson = ["meson.build"]
    private static let scala = ["build.sbt", "build.sc", "build.mill"]
    private static let python = ["pyproject.toml", "requirements.txt", "setup.py", "setup.cfg", "Pipfile"]
    private static let dotnet = ["*.csproj", "*.fsproj", "*.vbproj"]
    private static let zig = ["build.zig"]

    static func markers(for name: String) -> [String]? {
        artifactMarkers[name] ?? artifactMarkers.first { $0.key.hasSuffix("*") && name.hasPrefix($0.key.dropLast()) }?.value
    }

    /// Disk images belong to an emulator or VM and packs to a git repo, which an idle
    /// stretch does not retire.
    static let partExtensions: Set<String> = ["img", "qcow2", "raw", "ext4", "vmdk", "vdi", "vhdx", "iso", "pack", "idx"]

    static func isArtifact(_ name: String, in dir: String) -> Bool {
        guard let markers = markers(for: name) else { return false }
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        return markers.contains { m in
            m.hasPrefix("*.") ? entries.contains { $0.hasSuffix(m.dropFirst()) } : entries.contains(m)
        }
    }

    /// Whether `path` holds anything git does not ignore (tracked or untracked), or git cannot
    /// tell. Output some projects commit (`bin`, `deps`, `Pods`) is part of their source there,
    /// and a folder git would show as untracked may hold the user's own files.
    static func hasUnignoredFiles(_ path: String, project: String) -> Bool {
        let relative = String(path.dropFirst(project.count + 1))
        let r = Shell.run(["git", "--no-optional-locks", "--literal-pathspecs", "-c", "core.fsmonitor=false",
                           "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--directory",
                           "--", relative], cwd: project)
        return !r.ok || !r.stdout.isEmpty
    }

    /// What a walk finds at one entry: build output of the checkout `project`, Xcode DerivedData,
    /// a large file, or a folder to walk into. Hidden folders and packages hold installed tools,
    /// editor extensions and apps, whose `node_modules` no build regenerates.
    enum Found { case artifact, derivedData, largeFile, folder, nothing }

    static func classify(_ path: String, _ st: stat, project: String?, largeFileBytes: Int64?) -> Found {
        let name = (path as NSString).lastPathComponent
        let ext = (name as NSString).pathExtension
        switch st.st_mode & S_IFMT {
        case S_IFDIR:
            if DerivedData.isRoot(path) { return .derivedData }
            if project != nil && isArtifact(name, in: (path as NSString).deletingLastPathComponent) { return .artifact }
            if name.hasPrefix(".") || name == "node_modules" { return .nothing }
            let package = !ext.isEmpty && ((try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isPackageKey]))?.isPackage ?? false)
            return package ? .nothing : .folder
        case S_IFREG:
            guard let min = largeFileBytes, Int64(st.st_size) >= min, !partExtensions.contains(ext.lowercased()) else { return .nothing }
            return .largeFile
        default:
            return .nothing
        }
    }

    /// Walks visible folders, never into an artifact, a mount or anything in `skipping`.
    static func scan(_ root: String, skipping: Set<String>, largeFileBytes: Int64?) -> HomeScan {
        var result = HomeScan()
        var stack: [(path: String, project: String?)] = [(root, nil)]
        let skip = skipping.union(FS.mountPoints())
        while let (dir, outer) = stack.popLast() {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            ScanProgress.folder(dir)
            let project = names.contains(".git") ? dir : outer
            for name in names {
                let path = dir + "/" + name
                guard !skip.contains(path), let st = FS.lstatInfo(path) else { continue }
                switch classify(path, st, project: project, largeFileBytes: largeFileBytes) {
                case .artifact: result.artifacts.append((path, project!))
                case .derivedData: result.derivedData.append(path)
                case .largeFile: result.largeFiles.append(path)
                case .folder: stack.append((path, project))
                case .nothing: break
                }
            }
        }
        return result
    }

    /// What `scan` would find among `paths`, without the walk: for a run that acts on
    /// targets already planned by name.
    static func named(_ paths: [String], root: String, skipping: Set<String>, largeFileBytes: Int64?) -> HomeScan {
        var result = HomeScan()
        let skip = skipping.union(FS.mountPoints())
        func walked(_ dir: String) -> Found? {
            skip.contains(dir) ? nil : FS.lstatInfo(dir).map { classify(dir, $0, project: nil, largeFileBytes: nil) }
        }
        for path in Set(paths) where path.hasPrefix(root + "/") {
            // Every folder on the way down must be one `scan` walks into.
            var dirs: [String] = []
            var dir = (path as NSString).deletingLastPathComponent
            while dir.count > root.count { dirs.append(dir); dir = (dir as NSString).deletingLastPathComponent }
            guard dir == root, let st = FS.lstatInfo(path), !skip.contains(path) else { continue }
            // What a DerivedData folder holds is named by the folder.
            if let parent = dirs.first, walked(parent) == .derivedData, dirs.dropFirst().allSatisfy({ walked($0) == .folder }) {
                if !result.derivedData.contains(parent) { result.derivedData.append(parent) }
                continue
            }
            guard dirs.allSatisfy({ walked($0) == .folder }) else { continue }
            let project = dirs.first { FS.exists($0 + "/.git") }
            switch classify(path, st, project: project, largeFileBytes: largeFileBytes) {
            case .artifact: result.artifacts.append((path, project!))
            case .derivedData: result.derivedData.append(path)
            case .largeFile: result.largeFiles.append(path)
            default: break
            }
        }
        return result
    }
}

enum BuildJanitor {
    /// The newest file in `project` outside its build output and `.git`, plus its git HEAD
    /// and index. Directory times are ignored: removing output changes them.
    static func newestSource(_ project: String, newerThan cutoff: Date) -> Date {
        var newest = Date.distantPast
        for f in [".git/HEAD", ".git/index"] {
            if let st = FS.lstatInfo(project + "/" + f) { newest = max(newest, FS.mtime(st)) }
        }
        if let gitdir = WorktreeJanitor.gitdir(of: project) {
            for f in ["HEAD", "index"] {
                if let st = FS.lstatInfo(gitdir + "/" + f) { newest = max(newest, FS.mtime(st)) }
            }
        }
        if newest > cutoff { return newest }
        FS.walk(project) { path, name, st, stop in
            if st.st_mode & S_IFMT == S_IFDIR {
                return name != ".git" && !HomeScan.isArtifact(name, in: (path as NSString).deletingLastPathComponent)
            }
            newest = max(newest, FS.mtime(st))
            if newest > cutoff { stop = true }
            return true
        }
        return newest
    }

    /// Output goes once neither it nor its project changed for `buildIdleDays`.
    /// `owner` names what else decides about a path (another rule), or nil.
    static func plan(_ cfg: Config, guards: Guards, now: Date, scan: HomeScan,
                     owner: (_ path: String) -> String?, skips: inout [Skip]) -> [Action] {
        let cutoff = now.addingTimeInterval(-cfg.buildIdleDays * 86400)
        var projectNewest: [String: Date] = [:]
        var actions: [Action] = []
        for (path, project) in scan.artifacts.sorted(by: { $0.path < $1.path }) {
            guard owner(path) == nil else { continue }
            let source = projectNewest[project] ?? newestSource(project, newerThan: cutoff)
            projectNewest[project] = source
            guard source <= cutoff, let output = FS.newestMTime(path, newerThan: cutoff), output <= cutoff,
                  !HomeScan.hasUnignoredFiles(path, project: project) else { continue }
            let reason = "\((project as NSString).lastPathComponent) untouched for \(days(max(source, output), now)) days"
            if let a = planPath(.build, path, reason: reason, cfg: cfg, guards: guards, container: project, skips: &skips) {
                actions.append(a)
            }
        }
        return actions
    }
}

enum LargeFileJanitor {
    static func plan(_ cfg: Config, guards: Guards, now: Date, scan: HomeScan, skips: inout [Skip]) -> [Action] {
        let cutoff = now.addingTimeInterval(-cfg.largeFileIdleDays * 86400)
        return scan.largeFiles.sorted().compactMap { path -> Action? in
            guard let used = FS.lastUsed(path), used <= cutoff else { return nil }
            return planPath(.largeFile, path, reason: "untouched for \(days(used, now)) days; goes to the Trash",
                            cfg: cfg, guards: guards, skips: &skips)
        }
    }

    /// To the Trash, from where `TrashJanitor` removes it after `trashIdleDays`.
    static func execute(_ a: Action) -> Action {
        var a = a
        do {
            try Safety.check(a.target)
            try FileManager.default.trashItem(at: URL(fileURLWithPath: a.target), resultingItemURL: nil)
            a.status = .removed
        } catch {
            a.status = .failed
            a.error = "\(error)"
        }
        return a
    }
}
