import CryptoKit
import Foundation

/// `git fetch origin`, one janitor process at a time per repo. Previews, the app and the
/// scheduled run often fetch the same repo at once, and git then fails to lock its refs.
enum GitFetch {
    /// Per repo: a lock file, and a stamp of the last fetch that worked.
    static var stateDir = Paths.support.appendingPathComponent("fetch").path
    static var retryDelay: TimeInterval = 2

    struct Result {
        var shell: ShellResult
        /// Days since the refs were last fetched, read before this fetch; nil when unknown.
        var refsAgeDays: Double?

        var ok: Bool { shell.ok }

        /// How old the refs a failed fetch left in place are, for issues and verdicts.
        var refsAge: String {
            guard let days = refsAgeDays else { return "refs of unknown age" }
            return "refs \(String(format: "%.1f", days)) days old"
        }
    }

    /// Fetches origin into `gitDir`, retrying once when another git process held a ref lock.
    /// `checkout` is the work tree, when there is one, so submodules are fetched as git would.
    static func origin(gitDir: String, checkout: String? = nil, config: [String] = [], timeout: TimeInterval,
                       now: Date = Date()) -> Result {
        let fd = lock(gitDir, timeout: timeout)
        defer { if fd >= 0 { close(fd) } }
        let last = lastFetched(gitDir)
        // A failed fetch empties FETCH_HEAD, so its time is kept in the stamp first.
        if let last { stamp(gitDir, at: last) }
        let age = last.map { now.timeIntervalSince($0) / 86400 }
        let args = ["git", "--git-dir=\(gitDir)"] + config + ["fetch", "origin", "--prune", "--quiet"]
        var result = Shell.run(args, cwd: checkout, timeout: timeout)
        if !result.ok && isLockError(result.stderr) {
            Thread.sleep(forTimeInterval: retryDelay)
            result = Shell.run(args, cwd: checkout, timeout: timeout)
        }
        if result.ok { stamp(gitDir, at: Date()) }
        return Result(shell: result, refsAgeDays: age)
    }

    static func isLockError(_ stderr: String) -> Bool {
        stderr.contains("cannot lock ref") || stderr.contains(".lock': File exists")
    }

    /// The last fetch that worked: this app's, or anyone's that wrote FETCH_HEAD
    /// (a failed fetch leaves it empty).
    static func lastFetched(_ gitDir: String) -> Date? {
        let stamp = FS.lstatInfo(path(gitDir, "fetched")).map(FS.mtime)
        let head = FS.lstatInfo(gitDir + "/FETCH_HEAD").flatMap { $0.st_size > 0 ? FS.mtime($0) : nil }
        return [stamp, head].compactMap { $0 }.max()
    }

    static func stamp(_ gitDir: String, at date: Date) {
        let file = path(gitDir, "fetched")
        if !FS.exists(file) { FileManager.default.createFile(atPath: file, contents: nil) }
        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file)
    }

    /// An exclusive lock shared by every janitor process fetching `gitDir`, released when the
    /// descriptor closes. After `timeout` the fetch goes ahead without it.
    static func lock(_ gitDir: String, timeout: TimeInterval) -> Int32 {
        try? FileManager.default.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
        let fd = open(path(gitDir, "lock"), O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return fd }
        let deadline = Date().addingTimeInterval(timeout)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 && Date() < deadline {
            usleep(100_000)
        }
        return fd
    }

    static func path(_ gitDir: String, _ ext: String) -> String {
        let key = SHA256.hash(data: Data(FS.canonical(gitDir).utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return stateDir + "/" + key + "." + ext
    }
}
