import Foundation

public enum FS {
    static func lstatInfo(_ path: String) -> stat? {
        var st = stat()
        return lstat(path, &st) == 0 ? st : nil
    }

    static func mtime(_ st: stat) -> Date {
        Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
    }

    /// When the inode last changed, renames included.
    static func ctime(_ st: stat) -> Date {
        Date(timeIntervalSince1970: TimeInterval(st.st_ctimespec.tv_sec))
    }

    public static func exists(_ path: String) -> Bool { lstatInfo(path) != nil }

    /// Symlink-free absolute spelling, so paths from git and from directory
    /// listings compare equal (`/var` vs `/private/var`). Unchanged if missing.
    public static func canonical(_ path: String) -> String {
        guard let p = realpath(path, nil) else { return path }
        defer { free(p) }
        return String(cString: p)
    }

    public static func isSymlink(_ path: String) -> Bool {
        guard let st = lstatInfo(path) else { return false }
        return st.st_mode & S_IFMT == S_IFLNK
    }

    public static func isDirectory(_ path: String) -> Bool {
        guard let st = lstatInfo(path) else { return false }
        return st.st_mode & S_IFMT == S_IFDIR
    }

    /// Whether `path` was certainly deleted. False when it or a folder above it cannot be read,
    /// or when it may sit on a volume that is not mounted now, directly or through a symlink.
    static func isDeleted(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.hasPrefix("/Volumes/") else { return false }
        var nearest = path
        var st = stat()
        while lstat(nearest, &st) != 0 {
            guard errno == ENOENT || errno == ENOTDIR else { return false }
            nearest = (nearest as NSString).deletingLastPathComponent
        }
        guard nearest != path, stat(nearest, &st) == 0 else { return false }
        let real = canonical(nearest)
        return real != "/" && !(real + "/").hasPrefix("/Volumes/")
    }

    /// Depth-first walk that never follows symlinks. `visit` returns false to
    /// skip a directory's contents; `stop` set to true ends the walk. Paths in
    /// `skipping` are not even stat'ed.
    static func walk(_ root: String, skipping: Set<String> = [],
                     _ visit: (_ path: String, _ name: String, _ st: stat, _ stop: inout Bool) -> Bool) {
        let reader = DirectoryReader(skipping: skipping)
        var stack = [root]
        var stop = false
        while let dir = stack.popLast(), !stop {
            for entry in reader.entries(dir) ?? [] {
                let path = dir + "/" + entry.name
                let descend = visit(path, entry.name, entry.st, &stop)
                if stop { return }
                if descend && entry.st.st_mode & S_IFMT == S_IFDIR { stack.append(path) }
            }
        }
    }

    /// Where every volume is mounted, read from the kernel's cached list (no mount is asked).
    static func mountPoints() -> Set<String> {
        var list: UnsafeMutablePointer<statfs>?
        let n = Int(getmntinfo(&list, MNT_NOWAIT))
        guard n > 0, let list else { return [] }
        return Set((0..<n).map { i in
            withUnsafeBytes(of: list[i].f_mntonname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        })
    }

    /// Newest modification time of `root` and everything under it. With
    /// `newerThan`, returns as soon as one entry beats it, which is all a threshold check needs.
    public static func newestMTime(_ root: String, newerThan cutoff: Date? = nil) -> Date? {
        guard let rootSt = lstatInfo(root) else { return nil }
        var newest = mtime(rootSt)
        if let cutoff, newest > cutoff { return newest }
        walk(root) { _, _, st, stop in
            let m = mtime(st)
            if m > newest { newest = m }
            if let cutoff, m > cutoff { stop = true }
            return true
        }
        return newest
    }

    /// Like `newestMTime`, but a file read also counts. Directory access times are
    /// ignored: listing one, as this walk does, sets them. So are reads of the file `unread`.
    public static func lastUsed(_ root: String, newerThan cutoff: Date? = nil, ignoringReadsOf unread: String? = nil) -> Date? {
        func used(_ path: String, _ st: stat) -> Date {
            guard st.st_mode & S_IFMT != S_IFDIR, path != unread else { return mtime(st) }
            return max(mtime(st), Date(timeIntervalSince1970: TimeInterval(st.st_atimespec.tv_sec)))
        }
        guard let rootSt = lstatInfo(root) else { return nil }
        var newest = used(root, rootSt)
        if let cutoff, newest > cutoff { return newest }
        walk(root) { path, _, st, stop in
            newest = max(newest, used(path, st))
            if let cutoff, newest > cutoff { stop = true }
            return true
        }
        return newest
    }

    /// Allocated bytes under `root`, counting each hard-linked inode once.
    /// Stops at mount points: another volume's bytes are not freed with `root`.
    public static func allocatedSize(_ root: String) -> Int64 {
        guard let rootSt = lstatInfo(root) else { return 0 }
        var total = Int64(rootSt.st_blocks) * 512
        if rootSt.st_mode & S_IFMT != S_IFDIR { return total }
        var seen = Set<UInt64>()
        walk(root, skipping: mountPoints()) { _, _, st, _ in
            if st.st_nlink > 1 && st.st_mode & S_IFMT != S_IFDIR {
                if !seen.insert(st.st_ino).inserted { return true }
            }
            total += Int64(st.st_blocks) * 512
            return true
        }
        return total
    }

    /// Whether macOS's privacy protection keeps this process out of `path`, which it answers with
    /// EPERM where file permissions give EACCES. It refuses removal too, unless the process has
    /// Full Disk Access. Listing attributes stays allowed, so nothing else tells such a path apart.
    static var isProtectedByMacOS: (String) -> Bool = { path in
        let fd = open(path, O_RDONLY | O_NONBLOCK)
        guard fd < 0 else {
            close(fd)
            return false
        }
        return errno == EPERM
    }

    /// What removing `root`, and nothing else, frees. Like `allocatedSize` it stops at mount points.
    public static func reclaimableSize(_ root: String) -> Int64 {
        guard let rootSt = lstatInfo(root) else { return 0 }
        var size = ReclaimableSize()
        size.add(rootSt, FileSpace(root, rootSt))
        let reader = DirectoryReader(skipping: mountPoints(), measuringSpace: true)
        var stack = rootSt.st_mode & S_IFMT == S_IFDIR ? [root] : []
        while let dir = stack.popLast() {
            for entry in reader.entries(dir) ?? [] {
                if let space = entry.space { size.add(entry.st, space) }
                if entry.st.st_mode & S_IFMT == S_IFDIR { stack.append(dir + "/" + entry.name) }
            }
        }
        return size.bytes
    }

    /// A per-user folder under /var/folders, such as `_CS_DARWIN_USER_TEMP_DIR`.
    static func darwinDir(_ name: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard confstr(name, &buf, buf.count) > 0 else { return nil }
        return normalize(String(cString: buf))
    }

    /// Resolves `.` and `..` without touching the disk. Unlike
    /// `NSString.standardizingPath` it keeps `/private`, which that strips from `/private/tmp`.
    public static func normalize(_ path: String) -> String {
        var parts: [Substring] = []
        for c in path.split(separator: "/") {
            if c == "." { continue }
            if c == ".." { _ = parts.popLast(); continue }
            parts.append(c)
        }
        return "/" + parts.joined(separator: "/")
    }

    /// Absolute target of a symlink, one hop: a relative target is resolved against
    /// the link's canonical directory, but a link to a link is not followed.
    public static func linkTarget(_ path: String) -> String? {
        guard let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else { return nil }
        let abs = dest.hasPrefix("/") ? dest : canonical((path as NSString).deletingLastPathComponent) + "/" + dest
        let target = normalize(abs)
        return canonical((target as NSString).deletingLastPathComponent) + "/" + (target as NSString).lastPathComponent
    }

    /// Removed paths wait here for `purge`. Unlinking a tree costs a metadata update per
    /// file, minutes for a big one; renaming it here, on the same volume, is one.
    static var purgeDir = Paths.support.appendingPathComponent("purge").path

    /// While set, `remove` renames into `purgeDir` and leaves the unlinking to `purge`.
    public static var deferRemoval = false

    /// Removes a file, symlink (not its target) or directory tree.
    public static func remove(_ path: String) throws {
        try Safety.check(path)
        if deferRemoval {
            try? FileManager.default.createDirectory(atPath: purgeDir, withIntermediateDirectories: true)
            // Fails across volumes, among others; then it is removed in place.
            if rename(path, purgeDir + "/" + UUID().uuidString) == 0 { return }
        }
        try removeTree(path)
    }

    /// Removes a tree even where read-only folders or locked files (some package caches)
    /// stop both removeItem and `rm -rf`. Symlinks are never followed.
    static func removeTree(_ path: String) throws {
        if (try? FileManager.default.removeItem(atPath: path)) != nil { return }
        Shell.run(["/usr/bin/chflags", "-R", "nouchg", path], timeout: 1800)
        Shell.run(["/bin/chmod", "-R", "u+w", path], timeout: 1800)
        let r = Shell.run(["/bin/rm", "-rf", "--", path], timeout: 3600)
        if !r.ok || exists(path) { throw JanitorError("could not remove \(path): \(r.stderr)") }
    }
}

extension FS {
    public struct PurgeResult {
        public var removed = 0
        public var bytes: Int64 = 0
        public var failures: [String] = []
    }

    static var purgeEntries: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: purgeDir)) ?? []).map { purgeDir + "/" + $0 }
    }

    /// What `remove` deferred and is not unlinked yet.
    public static var purgeBacklogBytes: Int64 { purgeEntries.reduce(0) { $0 + reclaimableSize($1) } }

    /// Unlinks everything in `purgeDir`. Purges take turns, so one started while another
    /// runs picks up what arrived meanwhile.
    static func purgeNow() -> PurgeResult {
        let lockFD = open(purgeDir + ".lock", O_CREAT | O_RDWR, 0o644)
        if lockFD >= 0 { flock(lockFD, LOCK_EX) }
        defer { if lockFD >= 0 { close(lockFD) } }
        var result = PurgeResult()
        for entry in purgeEntries {
            let bytes = reclaimableSize(entry)
            do {
                try removeTree(entry)
                result.removed += 1
                result.bytes += bytes
            } catch {
                result.failures.append("\(error)")
            }
        }
        return result
    }
}

public struct JanitorError: Error, CustomStringConvertible {
    public var description: String
    public init(_ description: String) { self.description = description }
}

/// Last line of defence: refuses paths whose removal could be catastrophic,
/// whatever rule produced them.
public enum Safety {
    public static var protectedPaths: [String] = []

    public static func check(_ raw: String) throws {
        let path = FS.normalize(raw)
        let home = Paths.home.path
        guard path.hasPrefix("/"), path.split(separator: "/").count >= 3 else {
            throw JanitorError("refusing to remove shallow path \(path)")
        }
        for p in [home, home + "/dev", home + "/dev/engineering", "/private/tmp", "/tmp"] + protectedPaths {
            if path == p || p.hasPrefix(path + "/") {
                throw JanitorError("refusing to remove \(path): it is or contains \(p)")
            }
        }
    }
}
