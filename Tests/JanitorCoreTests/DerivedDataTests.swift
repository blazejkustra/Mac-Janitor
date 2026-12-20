import XCTest
@testable import JanitorCore

final class DerivedDataTests: XCTestCase {
    var root = ""
    let savedProcesses = DerivedData.processes

    override func setUpWithError() throws {
        root = FS.canonical(FileManager.default.temporaryDirectory.path) + "/janitor-dd-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        DerivedData.processes = { [] }
    }

    override func tearDownWithError() throws {
        DerivedData.processes = savedProcesses
        Safety.protectedPaths = []
        try? FileManager.default.removeItem(atPath: root)
    }

    func make(_ path: String, _ text: String = "x") throws {
        let full = root + "/" + path
        try FileManager.default.createDirectory(atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: full, atomically: false, encoding: .utf8)
    }

    /// A DerivedData folder as Xcode leaves it, last opened and written `days` ago.
    func derivedData(_ path: String, workspace: String, days: Double, parts: [String] = ["Build", "Index.noindex"]) throws {
        let opened = Date().addingTimeInterval(-days * 86400)
        let plist: [String: Any] = ["WorkspacePath": workspace, "LastAccessedDate": opened]
        try make(path + "/info.plist")
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: root + "/" + path + "/info.plist"))
        for part in parts + ["Logs/Build/x.xcactivitylog", "TestResults/run.xcresult"] { try make(path + "/" + part + "/f") }
        backdate(root + "/" + path, days: days)
    }

    func backdate(_ path: String, days: Double) {
        let t = time_t(Date().addingTimeInterval(-days * 86400).timeIntervalSince1970)
        var times = [timeval(tv_sec: t, tv_usec: 0), timeval(tv_sec: t, tv_usec: 0)]
        FS.walk(path) { p, _, _, _ in lutimes(p, &times); return true }
        lutimes(path, &times)
    }

    func plan(_ scan: HomeScan, guards: Guards = Guards(openPaths: [], launchAgentStrings: [])) -> (actions: [Action], skips: [Skip]) {
        var skips: [Skip] = [], issues: [Issue] = []
        let actions = DerivedData.plan(scan.derivedData, cfg: Config(), guards: guards, now: Date(), owner: { _ in nil },
                                       skips: &skips, issues: &issues)
        XCTAssertEqual(issues, [])
        return (actions, skips)
    }

    func relative(_ paths: [String]) -> [String] { paths.map { String($0.dropFirst(root.count + 1)) }.sorted() }

    func testFoundByXcodesMarkerWhereverABuildPutIt() throws {
        try make("app/.git/HEAD", "ref: refs/heads/main")
        try make("app/App.xcodeproj/project.pbxproj")
        try derivedData("app/build", workspace: "/x/app/App.xcodeproj", days: 20)
        try derivedData("app/goldie/out/DerivedData", workspace: "/x/app/App.xcodeproj", days: 20, parts: ["ModuleCache.noindex"])
        try derivedData("loose/dd", workspace: "/x/other/Other.xcworkspace", days: 20)
        try derivedData("app/fresh", workspace: "/x/app/App.xcodeproj", days: 1)
        try make("app/notdd/info.plist", "<plist><dict/></plist>")
        try make("app/notdd/Build/f")
        backdate(root + "/app/notdd", days: 20)

        let scan = HomeScan.scan(root, skipping: [], largeFileBytes: nil)

        XCTAssertEqual(relative(scan.derivedData), ["app/build", "app/fresh", "app/goldie/out/DerivedData", "loose/dd"])
        XCTAssertFalse(scan.artifacts.contains { $0.path.hasSuffix("/app/build") })
        let result = plan(scan)
        XCTAssertEqual(relative(result.actions.map(\.target)),
                       ["app/build/Build", "app/build/Index.noindex", "app/goldie/out/DerivedData/ModuleCache.noindex",
                        "loose/dd/Build", "loose/dd/Index.noindex"])
        XCTAssertEqual(result.actions.first?.reason, "Xcode DerivedData of App, unused for 20 days")
    }

    func testARunningXcodebuildKeepsTheFolderItBuildsInto() throws {
        try derivedData("app/build/dd", workspace: "/x/app/App.xcodeproj", days: 20)
        try derivedData("app/build/other", workspace: "/x/app/App.xcodeproj", days: 20)
        DerivedData.processes = { [(42, "/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild -scheme App -derivedDataPath build/dd test")] }
        let guards = Guards(openPaths: [], cwdPaths: [root + "/app"], launchAgentStrings: [],
                            holders: [Holder(path: root + "/app", process: "xcodebuild", pid: 42, kind: .cwd)])

        let result = plan(HomeScan.scan(root, skipping: [], largeFileBytes: nil), guards: guards)

        XCTAssertEqual(relative(result.actions.map(\.target)), ["app/build/other/Build", "app/build/other/Index.noindex"])
        XCTAssertEqual(relative(result.skips.map(\.target)), ["app/build/dd/Build", "app/build/dd/Index.noindex"])
        XCTAssertTrue(result.skips[0].reason.hasSuffix("but xcodebuild (pid 42) builds into it"), result.skips[0].reason)
    }

    func testACleanFindsTheFoldersItNamesWithoutAWalk() throws {
        try derivedData("app/out/dd", workspace: "/x/app/App.xcodeproj", days: 20)
        let named = HomeScan.named([root + "/app/out/dd/Build", root + "/app/out/dd/Index.noindex"], root: root,
                                   skipping: [], largeFileBytes: nil)
        XCTAssertEqual(relative(named.derivedData), ["app/out/dd"])
    }

    func testHiddenProjectRootsAreSearched() throws {
        try make("home/.t3/projects/app/.git/HEAD", "ref: refs/heads/main")
        try derivedData("home/.t3/projects/app/build/DerivedDataSim", workspace: "/x/app/App.xcodeproj", days: 20)
        try derivedData("home/.hidden-tool/dd", workspace: "/x/tool/Tool.xcodeproj", days: 20)
        var cfg = Config()
        cfg.worktreeSearchRoot = root + "/home"
        cfg.projectRoots = [root + "/home/.t3/projects"]
        cfg.disabled = JanitorCore.Category.allCases.filter { $0 != .build }

        let report = try Janitor.run(cfg, dryRun: true)

        XCTAssertEqual(relative(report.actions.map(\.target)),
                       ["home/.t3/projects/app/build/DerivedDataSim/Build", "home/.t3/projects/app/build/DerivedDataSim/Index.noindex"])
    }
}
