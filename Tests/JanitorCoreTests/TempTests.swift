import XCTest
@testable import JanitorCore

final class TempJanitorTests: XCTestCase {
    var root = ""
    let saved = (TempJanitor.tempDir, TempJanitor.cloneDir, TempJanitor.simulatorTempDir, TempJanitor.deviceSets,
                 TempJanitor.commandLines)

    override func setUpWithError() throws {
        root = FS.canonical(FileManager.default.temporaryDirectory.path) + "/janitor-temp-\(UUID().uuidString)"
        for dir in ["T", "X", "var-tmp", "Devices"] {
            try FileManager.default.createDirectory(atPath: root + "/" + dir, withIntermediateDirectories: true)
        }
        TempJanitor.tempDir = root + "/T"
        TempJanitor.cloneDir = root + "/X"
        TempJanitor.simulatorTempDir = root + "/var-tmp"
        TempJanitor.deviceSets = [root + "/Devices"]
        TempJanitor.commandLines = { [] }
    }

    override func tearDownWithError() throws {
        (TempJanitor.tempDir, TempJanitor.cloneDir, TempJanitor.simulatorTempDir, TempJanitor.deviceSets,
         TempJanitor.commandLines) = saved
        try? FileManager.default.removeItem(atPath: root)
    }

    /// A folder holding `megabytes` of data, last written and read `hours` ago.
    @discardableResult
    func make(_ path: String, megabytes: Int, hours: Double) throws -> String {
        let dir = root + "/" + path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try Data(count: megabytes * 1_000_000).write(to: URL(fileURLWithPath: dir + "/data"))
        let t = time_t(Date().addingTimeInterval(-hours * 3600).timeIntervalSince1970)
        var times = [timeval(tv_sec: t, tv_usec: 0), timeval(tv_sec: t, tv_usec: 0)]
        FS.walk(dir) { p, _, _, _ in lutimes(p, &times); return true }
        lutimes(dir, &times)
        return dir
    }

    func plan(_ guards: Guards = Guards(openPaths: [], launchAgentStrings: [])) -> (actions: [Action], skips: [Skip]) {
        var skips: [Skip] = [], issues: [Issue] = []
        let actions = TempJanitor.plan(Config(), guards: guards, now: Date(), skips: &skips, issues: &issues)
        XCTAssertEqual(issues, [])
        return (actions, skips)
    }

    func names(_ actions: [Action]) -> [String] { actions.map { String($0.target.dropFirst(root.count + 1)) } }

    func testIdleLeftoversAndLargeEntriesGo() throws {
        try make("T/cdpA1b2C3", megabytes: 2, hours: 30)
        try make("T/playwright_chromiumdev_profile-x", megabytes: 2, hours: 30)
        try make("T/upload-body-1", megabytes: 60, hours: 30)
        try make("T/small-unknown", megabytes: 2, hours: 30)
        try make("T/cdpFresh", megabytes: 2, hours: 2)
        try make("T/com.apple.something", megabytes: 60, hours: 30)
        try make("T/cdpTiny", megabytes: 0, hours: 30)

        XCTAssertEqual(names(plan().actions).sorted(), ["T/cdpA1b2C3", "T/playwright_chromiumdev_profile-x", "T/upload-body-1"])
    }

    func testHeldOrNamedEntriesStay() throws {
        let held = try make("T/held", megabytes: 60, hours: 30)
        let named = try make("T/named", megabytes: 60, hours: 30)
        let cwd = try make("T/cwd", megabytes: 60, hours: 30)
        TempJanitor.commandLines = { ["chrome --user-data-dir=\(named)"] }

        let result = plan(Guards(openPaths: [held + "/data"], cwdPaths: [cwd], launchAgentStrings: []))

        XCTAssertEqual(result.actions.count, 0)
        XCTAssertEqual(Set(result.skips.map(\.target)), [held, named, cwd])
        XCTAssertTrue(result.skips.first { $0.target == named }!.reason.hasSuffix("but a running process names it"))
    }

    func testProcessNamingThePathWithoutPrivateKeepsIt() throws {
        let named = try make("T/playwright_chromiumdev_profile-x", megabytes: 2, hours: 30)
        XCTAssertTrue(named.hasPrefix("/private/var/"))
        TempJanitor.commandLines = { ["chrome --user-data-dir=\(named.dropFirst("/private".count))"] }

        let result = plan()

        XCTAssertEqual(result.actions.count, 0)
        XCTAssertEqual(result.skips.map(\.target), [named])
    }

    func testCodeSignClonesGoOnceNoBrowserHoldsThem() throws {
        let old = try make("X/com.google.Chrome.code_sign_clone/code_sign_clone.old", megabytes: 1, hours: 3)
        let open = try make("X/org.chromium.Chromium.code_sign_clone/code_sign_clone.open", megabytes: 1, hours: 3)
        try make("X/com.google.Chrome.code_sign_clone/code_sign_clone.new", megabytes: 1, hours: 0.2)
        try make("X/com.example.other/code_sign_clone.x", megabytes: 1, hours: 3)

        let result = plan(Guards(openPaths: [open + "/data"], launchAgentStrings: []))

        XCTAssertEqual(result.actions.map(\.target), [old])
        XCTAssertTrue(result.actions[0].reason.hasPrefix("copy of com.google.Chrome its browser left"), result.actions[0].reason)
        XCTAssertEqual(result.skips.map(\.target), [open])
        XCTAssertTrue(TempJanitor.roots.contains(root + "/X/com.google.Chrome.code_sign_clone"))
    }

    func testSimulatorTempFoldersGoOnlyWhenTheirDeviceIsGone() throws {
        try FileManager.default.createDirectory(atPath: root + "/Devices/AAAA-LIVE", withIntermediateDirectories: true)
        let gone = try make("var-tmp/com.apple.CoreSimulator.SimDevice.BBBB-GONE", megabytes: 1, hours: 30)
        try make("var-tmp/com.apple.CoreSimulator.SimDevice.AAAA-LIVE", megabytes: 1, hours: 30)
        try make("var-tmp/com.apple.CoreSimulator.SimDevice.CCCC-RUNNING", megabytes: 1, hours: 30)
        try make("var-tmp/com.apple.CoreSimulator.SimDevice.DDDD-RECENT", megabytes: 1, hours: 2)
        try make("var-tmp/something-else", megabytes: 60, hours: 30)
        TempJanitor.commandLines = { ["launchd_sim /x/CCCC-RUNNING/data/var/run/launchd_bootstrap.plist"] }

        XCTAssertEqual(plan().actions.map(\.target), [gone])
    }

    func testThisProcessAndTheShellsThatStartedItNameNothing() {
        let ps = """
          1     0 /sbin/launchd
        200     1 zsh -c janitor remove /T/x --yes
        300   200 janitor remove /T/x --yes
        400     1 chrome --user-data-dir=/T/y
        """
        XCTAssertEqual(TempJanitor.othersCommandLines(ps, me: 300), ["/sbin/launchd", "chrome --user-data-dir=/T/y"])
    }

    func testLabelsSayWhatLeftEachEntry() {
        XCTAssertEqual(ItemLabel.describe("/private/var/tmp/com.apple.CoreSimulator.SimDevice.00ACFF80-60CA-4240", .temp),
                       ItemLabel(title: "Simulator 00ACFF80", context: ["simulator temp folder"]))
        XCTAssertEqual(ItemLabel.describe("/var/folders/x/X/com.google.Chrome.code_sign_clone/code_sign_clone.Ab12", .temp),
                       ItemLabel(title: "com.google.Chrome", context: ["copy left by a closed browser"]))
        XCTAssertEqual(ItemLabel.describe("/var/folders/x/T/cdpFE0aUk", .temp), ItemLabel(title: "cdpFE0aUk", context: ["temp folder"]))
    }

    func testNothingIsPlannedWhenProcessesCannotBeListed() throws {
        try make("T/cdpA1b2C3", megabytes: 2, hours: 30)
        TempJanitor.commandLines = { nil }
        var skips: [Skip] = [], issues: [Issue] = []
        XCTAssertEqual(TempJanitor.plan(Config(), guards: Guards(openPaths: [], launchAgentStrings: []), now: Date(),
                                        skips: &skips, issues: &issues).count, 0)
        XCTAssertEqual(issues.map(\.category), [.temp])
    }
}
