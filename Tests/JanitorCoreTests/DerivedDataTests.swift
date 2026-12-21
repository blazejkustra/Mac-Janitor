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

    // MARK: - Deleted projects

    func planCaches(guards: Guards = Guards(openPaths: [], launchAgentStrings: []), keep: [String] = []) -> (actions: [Action], skips: [Skip]) {
        var cfg = Config()
        cfg.cacheRoots = [root + "/DerivedData", root + "/Caches"]
        cfg.keep = keep
        var skips: [Skip] = []
        return (CacheJanitor.plan(cfg, guards: guards, now: Date(), skips: &skips), skips)
    }

    func testDerivedDataOfADeletedProjectGoesAfterADay() throws {
        try make("src/Live.xcodeproj/project.pbxproj")
        try derivedData("DerivedData/Gone-a", workspace: root + "/src/clone/Gone.xcworkspace", days: 2)
        try derivedData("DerivedData/Fresh-b", workspace: root + "/src/clone/Gone.xcworkspace", days: 0.5)
        try derivedData("DerivedData/Live-c", workspace: root + "/src/Live.xcodeproj", days: 2)
        try derivedData("DerivedData/LiveOld-d", workspace: root + "/src/Live.xcodeproj", days: 20)
        try derivedData("Caches/Gone-e", workspace: root + "/src/clone/Gone.xcworkspace", days: 2)
        try make("DerivedData/ModuleCache.noindex/f")
        backdate(root + "/DerivedData/ModuleCache.noindex", days: 2)

        let first = planCaches().actions
        let again = planCaches().actions

        XCTAssertEqual(relative(first.map(\.target)), ["DerivedData/Gone-a", "DerivedData/LiveOld-d"])
        XCTAssertEqual(first.first?.reason, "its project \(root)/src/clone/Gone.xcworkspace no longer exists, unused for 2 days")
        XCTAssertEqual(again.map(\.target), first.map(\.target))
    }

    func testReadingInfoPlistIsNoUseButReadingAProductIs() throws {
        try derivedData("DerivedData/Listed", workspace: root + "/gone/A.xcodeproj", days: 2)
        try derivedData("DerivedData/Used", workspace: root + "/gone/B.xcodeproj", days: 2)
        setReadNow(root + "/DerivedData/Listed/info.plist")
        setReadNow(root + "/DerivedData/Used/Build/f")

        XCTAssertEqual(relative(planCaches().actions.map(\.target)), ["DerivedData/Listed"])
    }

    func setReadNow(_ path: String) {
        var times = [timeval(tv_sec: time_t(Date().timeIntervalSince1970), tv_usec: 0),
                     timeval(tv_sec: time_t(Date().addingTimeInterval(-2 * 86400).timeIntervalSince1970), tv_usec: 0)]
        lutimes(path, &times)
    }

    func testPinsAndOpenFilesKeepTheDerivedDataOfADeletedProject() throws {
        try derivedData("DerivedData/Pinned", workspace: root + "/gone/A.xcodeproj", days: 2)
        try derivedData("DerivedData/Open", workspace: root + "/gone/B.xcodeproj", days: 2)
        let guards = Guards(openPaths: [root + "/DerivedData/Open/Build/f"], launchAgentStrings: [])

        let result = planCaches(guards: guards, keep: [root + "/DerivedData/Pinned"])

        XCTAssertTrue(result.actions.isEmpty)
        XCTAssertEqual(result.skips.map { SkipCause($0) }, [.inUse, .pinned])
    }

    func testARunByNamePlansTheSameItem() throws {
        try derivedData("DerivedData/Gone-a", workspace: root + "/gone/A.xcodeproj", days: 2)
        try derivedData("DerivedData/Gone-b", workspace: root + "/gone/B.xcodeproj", days: 2)
        var cfg = Config()
        cfg.worktreeSearchRoot = root
        cfg.cacheRoots = [root + "/DerivedData"]
        cfg.disabled = JanitorCore.Category.allCases.filter { $0 != .cache }

        let report = try Janitor.run(cfg, dryRun: true, only: ["cache:\(root)/DerivedData/Gone-b"])

        XCTAssertEqual(relative(report.actions.map(\.target)), ["DerivedData/Gone-b"])
    }

    func testOnlyACertainlyMissingPathIsDeleted() throws {
        try make("src/file")
        try make("locked/inner/f")
        try FileManager.default.createSymbolicLink(atPath: root + "/drive", withDestinationPath: "/Volumes/janitor-unplugged/work")
        chmod(root + "/locked", 0)
        defer { chmod(root + "/locked", 0o755) }

        XCTAssertTrue(FS.isDeleted(root + "/src/clone/App.xcodeproj"))
        XCTAssertTrue(FS.isDeleted(root + "/src/file/App.xcodeproj"))
        XCTAssertTrue(FS.isDeleted("/tmp/janitor-\(UUID().uuidString)/App.xcodeproj"))
        XCTAssertTrue(FS.isDeleted("/private/tmp/janitor-\(UUID().uuidString)/App.xcodeproj"))
        XCTAssertFalse(FS.isDeleted(root + "/src/file"))
        XCTAssertFalse(FS.isDeleted(root + "/locked/inner/App.xcodeproj"))
        XCTAssertFalse(FS.isDeleted(root + "/drive/App.xcodeproj"))
        XCTAssertFalse(FS.isDeleted("/Volumes/janitor-unplugged/App.xcodeproj"))
        XCTAssertFalse(FS.isDeleted("/janitor-missing/App.xcodeproj"))
        XCTAssertFalse(FS.isDeleted("App.xcodeproj"))
    }
}
