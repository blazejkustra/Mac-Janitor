import XCTest
@testable import JanitorCore

final class GitFetchTests: XCTestCase {
    var root = ""
    var clone: String { root + "/clone" }
    var gitDir: String { clone + "/.git" }
    let savedStateDir = GitFetch.stateDir
    let savedDelay = GitFetch.retryDelay

    @discardableResult
    func sh(_ args: [String], cwd: String? = nil) -> String {
        let r = Shell.run(args, cwd: cwd ?? root)
        XCTAssertTrue(r.ok, "\(args.joined(separator: " ")): \(r.stderr)")
        return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    override func setUpWithError() throws {
        root = FS.canonical(FileManager.default.temporaryDirectory.appendingPathComponent("janitor-fetch-\(UUID().uuidString)").path)
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        GitFetch.stateDir = root + "/fetch"
        GitFetch.retryDelay = 1
        sh(["git", "init", "-q", "--bare", "-b", "main", root + "/origin.git"])
        sh(["git", "clone", "-q", root + "/origin.git", root + "/pusher"])
        sh(["git", "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", "one"], cwd: root + "/pusher")
        sh(["git", "push", "-q", "origin", "main"], cwd: root + "/pusher")
        sh(["git", "clone", "-q", root + "/origin.git", clone])
    }

    override func tearDownWithError() throws {
        GitFetch.stateDir = savedStateDir
        GitFetch.retryDelay = savedDelay
        try? FileManager.default.removeItem(atPath: root)
    }

    func pushNewCommit() -> String {
        sh(["git", "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", "two"], cwd: root + "/pusher")
        sh(["git", "push", "-q", "origin", "main"], cwd: root + "/pusher")
        return sh(["git", "rev-parse", "HEAD"], cwd: root + "/pusher")
    }

    func backdateFetchHead(days: Double) {
        let t = time_t(Date().addingTimeInterval(-days * 86400).timeIntervalSince1970)
        var times = [timeval(tv_sec: t, tv_usec: 0), timeval(tv_sec: t, tv_usec: 0)]
        XCTAssertEqual(utimes(gitDir + "/FETCH_HEAD", &times), 0)
    }

    func testRetriesOnceWhenAnotherGitHeldARefLock() throws {
        let head = pushNewCommit()
        let refLock = gitDir + "/refs/remotes/origin/main.lock"
        FileManager.default.createFile(atPath: refLock, contents: nil)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { try? FileManager.default.removeItem(atPath: refLock) }

        let fetch = GitFetch.origin(gitDir: gitDir, timeout: 30)

        XCTAssertTrue(fetch.ok, fetch.shell.stderr)
        XCTAssertEqual(sh(["git", "rev-parse", "origin/main"], cwd: clone), head)
    }

    func testAFailedFetchSaysHowOldTheRefsAre() throws {
        sh(["git", "fetch", "-q", "origin"], cwd: clone)
        backdateFetchHead(days: 3)
        sh(["git", "remote", "set-url", "origin", root + "/gone.git"], cwd: clone)

        let fetch = GitFetch.origin(gitDir: gitDir, timeout: 30)

        XCTAssertFalse(fetch.ok)
        XCTAssertEqual(fetch.refsAge, "refs 3.0 days old")
        XCTAssertEqual(GitFetch.origin(gitDir: gitDir, timeout: 30).refsAge, "refs 3.0 days old")
        sh(["git", "remote", "set-url", "origin", root + "/origin.git"], cwd: clone)
        XCTAssertTrue(GitFetch.origin(gitDir: gitDir, timeout: 30).ok)
        sh(["git", "remote", "set-url", "origin", root + "/gone.git"], cwd: clone)
        XCTAssertEqual(GitFetch.origin(gitDir: gitDir, timeout: 30).refsAge, "refs 0.0 days old")
        try FileManager.default.removeItem(atPath: GitFetch.path(gitDir, "fetched"))
        XCTAssertEqual(GitFetch.origin(gitDir: gitDir, timeout: 30).refsAge, "refs of unknown age")
    }

    func testFetchesOfOneRepoTakeTurns() throws {
        let head = pushNewCommit()
        let held = GitFetch.lock(gitDir, timeout: 1)
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            XCTAssertTrue(GitFetch.origin(gitDir: self.gitDir, timeout: 30).ok)
            finished.signal()
        }

        XCTAssertEqual(finished.wait(timeout: .now() + 1.5), .timedOut)
        XCTAssertNotEqual(sh(["git", "rev-parse", "origin/main"], cwd: clone), head)
        close(held)
        XCTAssertEqual(finished.wait(timeout: .now() + 30), .success)
        XCTAssertEqual(sh(["git", "rev-parse", "origin/main"], cwd: clone), head)
    }
}
