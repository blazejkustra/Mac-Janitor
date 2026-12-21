import Foundation

/// A large folder that no category covers, for someone to look at by hand.
public struct UnknownFolder: Codable, Equatable, Sendable {
    public var path: String
    /// What removing it frees, not counting the listed folders inside it.
    public var bytes: Int64
    public var lastModified: Date
}

/// Finds large folders in the home folder and `~/Library/Developer` that no rule
/// would ever plan: not a worktree, build output, cache, scratch folder, emulator,
/// simulator, large file or the Trash. Reports the deepest folders that reach
/// `minBytes` once the listed folders below them are taken out.
public enum UnknownFolders {
    public static func find(_ cfg: Config, minBytes: Int64) -> [UnknownFolder] {
        let home = FS.canonical(FS.normalize(cfg.worktreeSearchRoot))
        let developer = home + "/Library/Developer"
        let covered = coveredRoots(cfg, home: home)
        let skipping = Set(Privacy.unwalked() + [home + "/Library"]).union(FS.mountPoints()).union(covered)
        var walk = Walk(reader: DirectoryReader(skipping: skipping, measuringSpace: true),
                        minBytes: minBytes,
                        largeFileBytes: Int64(cfg.largeFileMinGB * 1e9))
        _ = walk.total(home, project: nil, homeScanned: true)
        if FS.isDirectory(developer) { _ = walk.total(developer, project: nil, homeScanned: false) }
        return walk.found.sorted { $0.bytes > $1.bytes }
    }

    /// Folders a category owns as a whole.
    static func coveredRoots(_ cfg: Config, home: String) -> Set<String> {
        let roots = cfg.cacheRoots + cfg.scratchRoots + [
            cfg.scratchpadRoot, cfg.avdHome, cfg.androidSDK + "/system-images", cfg.trashDir, cfg.salvageDir,
            home + "/Library/Developer/CoreSimulator/Devices",
        ]
        return Set(roots.map { FS.canonical(FS.normalize($0)) })
    }

    struct Walk {
        let reader: DirectoryReader
        let minBytes: Int64
        let largeFileBytes: Int64
        var found: [UnknownFolder] = []

        struct Total {
            var size = ReclaimableSize()
            var newest = Date.distantPast
            /// Bytes already shown in `found`, at this folder or below it.
            var listed: Int64 = 0
        }

        /// `homeScanned`: the run's home walk reaches `dir`, so its build output and large files are covered.
        mutating func total(_ dir: String, project outer: String?, homeScanned: Bool) -> Total {
            guard let entries = reader.entries(dir) else { return Total() }
            let isCheckout = entries.contains { $0.name == ".git" }
            if isCheckout && isLinkedWorktree(dir) { return Total() }
            let project = isCheckout ? dir : outer
            var sum = Total()
            for entry in entries {
                let path = dir + "/" + entry.name, st = entry.st
                sum.newest = max(sum.newest, FS.mtime(st))
                let found = homeScanned ? HomeScan.classify(path, st, project: project, largeFileBytes: largeFileBytes) : nil
                if found == .artifact || found == .largeFile || isWorktreeRoot(entry.name, in: dir) { continue }
                if st.st_mode & S_IFMT == S_IFDIR {
                    let child = total(path, project: project, homeScanned: found == .folder)
                    sum.size.add(child.size)
                    sum.listed += child.listed
                    sum.newest = max(sum.newest, child.newest)
                } else if let space = entry.space {
                    sum.size.add(st, space)
                }
            }
            let bytes = sum.size.bytes - sum.listed
            if bytes >= minBytes {
                found.append(UnknownFolder(path: dir, bytes: bytes, lastModified: sum.newest))
                sum.listed = sum.size.bytes
            }
            return sum
        }

        func isLinkedWorktree(_ dir: String) -> Bool {
            WorktreeJanitor.gitdir(of: dir).map(WorktreeJanitor.isWorktreeGitdir) == true
        }

        func isWorktreeRoot(_ name: String, in dir: String) -> Bool {
            name.hasSuffix("-worktrees") && FS.exists(dir + "/" + name.dropLast("-worktrees".count) + "/.git")
        }
    }
}
