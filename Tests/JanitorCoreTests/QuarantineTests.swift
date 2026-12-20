import XCTest
@testable import JanitorCore

final class QuarantineTests: XCTestCase {
    var root = ""
    let none = Guards(openPaths: [], launchAgentStrings: [])
    let saved = (Quarantine.dir, Janitor.historyURL)

    override func setUpWithError() throws {
        // Removal by hand is limited to the home folder and /private/tmp.
        root = "/private/tmp/janitor-quarantine-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        Quarantine.dir = root + "/support/quarantine"
        Janitor.historyURL = URL(fileURLWithPath: root + "/history.jsonl")
    }

    override func tearDownWithError() throws {
        (Quarantine.dir, Janitor.historyURL) = saved
        try? FileManager.default.removeItem(atPath: root)
    }

    @discardableResult
    func make(_ path: String, _ text: String = "x") throws -> String {
        let full = root + "/" + path
        try FileManager.default.createDirectory(atPath: (full as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try text.write(toFile: full, atomically: false, encoding: .utf8)
        return full
    }

    func testAnUncoveredFolderIsMovedAsideAndDeletedADayLater() throws {
        try make("research/notes/big.bin", String(repeating: "x", count: 50_000))
        let path = root + "/research"
        XCTAssertNil(Quarantine.refusal(path, cfg: Config(), guards: none))
        let moved = Date()

        let entry = try Quarantine.move(path, reason: "old research the user deleted", now: moved)

        XCTAssertFalse(FS.exists(path))
        XCTAssertTrue(FS.exists(entry.quarantined + "/notes/big.bin"))
        XCTAssertEqual(Quarantine.entries().map(\.path), [path])
        let history = try String(contentsOf: Janitor.historyURL, encoding: .utf8)
        XCTAssertTrue(history.contains("\"uncovered\":true"), history)
        var logged: [String] = []
        Quarantine.prune(now: moved.addingTimeInterval(23 * 3600)) { logged.append($0) }
        XCTAssertTrue(FS.exists(entry.quarantined))
        Quarantine.prune(now: moved.addingTimeInterval(25 * 3600)) { logged.append($0) }
        XCTAssertFalse(FS.exists((entry.quarantined as NSString).deletingLastPathComponent))
        XCTAssertEqual(Quarantine.entries().count, 0)
        XCTAssertEqual(logged.count, 1)
    }

    func testTheUsualGuardsStillApply() throws {
        try make("app/src/.git/HEAD", "ref: refs/heads/main")
        try make("held/log.txt")
        try make("pinned/a")
        var cfg = Config()
        cfg.keep = [root + "/pinned"]
        cfg.cacheRoots = [root + "/caches/inner"]
        try make("caches/inner/a")
        let guards = Guards(openPaths: [root + "/held/log.txt"], launchAgentStrings: [])

        XCTAssertEqual(Quarantine.refusal(root + "/app", cfg: cfg, guards: guards),
                       "it holds the git checkout \(root)/app/src; the worktree rules decide on it")
        XCTAssertEqual(Quarantine.refusal(root + "/held", cfg: cfg, guards: guards), "in use (open: \(root)/held/log.txt)")
        XCTAssertEqual(Quarantine.refusal(root + "/pinned", cfg: cfg, guards: guards), "pinned by \(root)/pinned")
        XCTAssertEqual(Quarantine.refusal(root + "/caches", cfg: cfg, guards: guards),
                       "it is or contains \(root)/caches/inner, a folder Mac Janitor's rules work in")
        XCTAssertEqual(Quarantine.refusal(root + "/missing", cfg: cfg, guards: guards), "\(root)/missing does not exist")
        XCTAssertEqual(Quarantine.refusal("/usr/local/share", cfg: cfg, guards: guards),
                       "only paths in the home folder or /private/tmp can be removed by hand")
        let ssh = Paths.home.path + "/.ssh"
        if FS.exists(ssh) {
            XCTAssertEqual(Quarantine.refusal(ssh, cfg: cfg, guards: guards), "\(ssh) is never removed by hand")
        }
    }

    func testOnlyLibraryItselfIsRefusedButKeysAndSyncedFoldersAreRefusedWhole() throws {
        let home = root + "/home"
        try make("home/Library/Developer/Xcode/Archives/old/a")
        try make("home/Library/Keychains/old/a")
        try make("home/.ssh/keys/a")
        let cfg = Config()

        XCTAssertNil(Quarantine.refusal(home + "/Library/Developer/Xcode/Archives", cfg: cfg, guards: none, home: home))
        XCTAssertEqual(Quarantine.refusal(home + "/Library", cfg: cfg, guards: none, home: home),
                       "\(home)/Library is never removed by hand")
        XCTAssertEqual(Quarantine.refusal(home + "/Library/Keychains", cfg: cfg, guards: none, home: home),
                       "\(home)/Library/Keychains is never removed by hand")
        XCTAssertEqual(Quarantine.refusal(home + "/Library/Keychains/old", cfg: cfg, guards: none, home: home),
                       "\(home)/Library/Keychains/old is inside \(home)/Library/Keychains, which is never removed by hand")
        XCTAssertEqual(Quarantine.refusal(home + "/.ssh/keys", cfg: cfg, guards: none, home: home),
                       "\(home)/.ssh/keys is inside \(home)/.ssh, which is never removed by hand")
    }
}
