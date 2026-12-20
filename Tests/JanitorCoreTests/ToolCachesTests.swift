import XCTest
@testable import JanitorCore

final class ToolCachesTests: XCTestCase {
    var root = ""
    let none = Guards(openPaths: [], launchAgentStrings: [])
    let saved = (ToolCaches.userCacheDir, ToolCaches.stampDir, ToolCaches.processes, ToolCaches.locate, ToolCaches.runTool)

    override func setUpWithError() throws {
        root = FS.canonical(FileManager.default.temporaryDirectory.path) + "/janitor-tools-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        ToolCaches.userCacheDir = root + "/C"
        ToolCaches.stampDir = root + "/stamps"
        ToolCaches.processes = { [] }
        ToolCaches.locate = { _ in nil }
    }

    override func tearDownWithError() throws {
        (ToolCaches.userCacheDir, ToolCaches.stampDir, ToolCaches.processes, ToolCaches.locate, ToolCaches.runTool) = saved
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

    func backdate(_ path: String, days: Double) {
        let t = time_t(Date().addingTimeInterval(-days * 86400).timeIntervalSince1970)
        var times = [timeval(tv_sec: t, tv_usec: 0), timeval(tv_sec: t, tv_usec: 0)]
        FS.walk(path) { p, _, _, _ in lutimes(p, &times); return true }
        lutimes(path, &times)
    }

    /// The default cache roots, under the scratch tree.
    var config: Config {
        var cfg = Config()
        cfg.cacheRoots = ["home/Library/Caches", "home/Library/Developer/Xcode/DerivedData", "C", "home/.cache",
                          "home/Library/pnpm/store", "home/.npm/_npx"].map { root + "/" + $0 }
        return cfg
    }

    func plan(_ cfg: Config? = nil, planned: [String] = []) -> (actions: [Action], skips: [Skip], issues: [Issue]) {
        let cfg = cfg ?? config
        var skips: [Skip] = [], issues: [Issue] = []
        let actions = ToolCaches.plan(cfg, guards: none, now: Date(), planned: planned, skips: &skips, issues: &issues)
        return (actions, skips, issues)
    }

    func relative(_ paths: [String]) -> [String] { paths.map { String($0.dropFirst(root.count + 1)) } }

    func testASharedCacheInUseLosesOnlyTheEntriesNothingUsed() throws {
        try make("C/clang/ModuleCache/OLDHASH/Foundation.pcm")
        try make("C/clang/ModuleCache/NEWHASH/Foundation.pcm")
        try make("C/clang/ModuleCache/modules.timestamp")
        try make("home/Library/Caches/CocoaPods/Pods/Release/Alamofire/5.8.0-abc/Source/a.swift")
        try make("home/Library/Caches/CocoaPods/Pods/Release/Alamofire/5.9.1-def/Source/a.swift")
        try make("home/Library/Caches/org.swift.swiftpm/repositories/swift-nio-1a2b/HEAD")
        backdate(root + "/C/clang/ModuleCache/OLDHASH", days: 45)
        backdate(root + "/home/Library/Caches/CocoaPods/Pods/Release/Alamofire/5.8.0-abc", days: 45)
        backdate(root + "/home/Library/Caches/org.swift.swiftpm/repositories/swift-nio-1a2b", days: 10)

        let result = plan()

        XCTAssertEqual(relative(result.actions.map(\.target)),
                       ["home/Library/Caches/CocoaPods/Pods/Release/Alamofire/5.8.0-abc", "C/clang/ModuleCache/OLDHASH"])
        XCTAssertEqual(result.actions.first?.reason, "unused for 45 days")
    }

    func testSwiftPMArtifactZipsAreEntriesButOtherCachesKeepTheirFiles() throws {
        let artifacts = "home/Library/Caches/org.swift.swiftpm/artifacts/"
        try make(artifacts + "https___dl_google_com_old_FirebaseAnalytics_zip")
        try make(artifacts + "https___dl_google_com_new_FirebaseAnalytics_zip")
        try make("home/Library/Developer/Xcode/DerivedData/ModuleCache.noindex/modules.timestamp")
        try make("C/clang/ModuleCache/modules.timestamp")
        try make("home/Library/Caches/org.swift.swiftpm/repositories/.lock")
        for path in [artifacts + "https___dl_google_com_old_FirebaseAnalytics_zip",
                     "home/Library/Developer/Xcode/DerivedData/ModuleCache.noindex/modules.timestamp",
                     "C/clang/ModuleCache/modules.timestamp", "home/Library/Caches/org.swift.swiftpm/repositories/.lock"] {
            backdate(root + "/" + path, days: 40)
        }

        XCTAssertEqual(relative(plan().actions.map(\.target)), [artifacts + "https___dl_google_com_old_FirebaseAnalytics_zip"])
    }

    func testEntriesOfACacheAlreadyPlannedWholeAreNotPlannedTwice() throws {
        try make("C/clang/ModuleCache/OLDHASH/Foundation.pcm")
        backdate(root + "/C/clang", days: 45)
        XCTAssertEqual(plan(planned: [root + "/C/clang"]).actions.map(\.target), [])
    }

    func testPlaywrightBrowsersNoLivePlaywrightNamesGo() throws {
        let cache = "home/Library/Caches/ms-playwright"
        try make("pkg/browsers.json", """
            {"browsers": [{"name": "chromium", "revision": "1200"},
                          {"name": "chromium-headless-shell", "revision": "1200"},
                          {"name": "webkit", "revision": "2405", "revisionOverrides": {"mac14": "2104"}}]}
            """)
        try make(cache + "/.links/live", root + "/pkg\n")
        try make(cache + "/.links/gone", root + "/removed-scratch/node_modules/playwright-core")
        for browser in ["chromium-1148", "chromium-1200", "chromium_headless_shell-1148", "chromium_headless_shell-1200",
                        "webkit-2104", "webkit-2405", "ffmpeg-1010"] {
            try make(cache + "/" + browser + "/INSTALLATION_COMPLETE")
            backdate(root + "/" + cache + "/" + browser, days: 3)
        }

        let result = plan()

        XCTAssertEqual(relative(result.actions.map(\.target)),
                       [cache + "/chromium-1148", cache + "/chromium_headless_shell-1148", cache + "/ffmpeg-1010"])
        XCTAssertEqual(result.actions.first?.reason, "a Playwright browser no installed Playwright uses, unused for 3 days")
    }

    func testPlaywrightIsLeftAloneWhenALinkCannotBeRead() throws {
        let cache = "home/Library/Caches/ms-playwright"
        try make("pkg/browsers.json", "not json")
        try make(cache + "/.links/live", root + "/pkg")
        try make(cache + "/chromium-1148/INSTALLATION_COMPLETE")
        backdate(root + "/" + cache + "/chromium-1148", days: 3)
        XCTAssertEqual(plan().actions.map(\.target), [])
    }

    func testToolCleanupsRunOnlyWhileTheToolIsNotRunning() throws {
        try make("home/.npm/_cacache/index-v5/aa/bb")
        try make("home/Library/pnpm/store/v3/files/00/old")
        try make("home/Library/pnpm/store/v10/files/00/new")
        try make("home/.cache/uv/wheels-v5/x")
        ToolCaches.locate = { ["npm", "pnpm", "uv"].contains($0) ? "/opt/tools/" + $0 : nil }
        ToolCaches.processes = { [(7, "node /Users/me/.nvm/versions/node/v24/bin/pnpm install"), (8, "/bin/zsh")] }
        try make("stamps/uv")

        let result = plan()

        XCTAssertEqual(result.actions.map(\.command), [["npm", "cache", "verify", "--cache", root + "/home/.npm"]])
        XCTAssertEqual(result.actions.first?.reason, "unreferenced downloads, removed with npm cache verify")
        XCTAssertEqual(result.actions.first?.bytes, 0)
        XCTAssertEqual(relative(result.skips.map(\.target)), ["home/Library/pnpm/store/v10"])
        XCTAssertEqual(result.skips.first?.reason, "packages no project uses, removed with pnpm store prune, but pnpm is running (pid 7)")
    }

    func testAnIdleToolCacheGoesWhole() throws {
        try make("home/.npm/_cacache/index-v5/aa/bb")
        backdate(root + "/home/.npm/_cacache", days: 20)
        ToolCaches.locate = { "/opt/tools/" + $0 }

        let result = plan()

        XCTAssertEqual(relative(result.actions.map(\.target)), ["home/.npm/_cacache"])
        XCTAssertNil(result.actions.first?.command)
        XCTAssertEqual(result.actions.first?.reason, "unused for 20 days")
    }

    func testNothingOutsideTheConfiguredCacheRootsIsJudged() throws {
        try make("home/Library/Caches/CocoaPods/Pods/Release/Alamofire/5.8.0-abc/Source/a.swift")
        backdate(root + "/home/Library/Caches/CocoaPods", days: 45)
        try make("home/.cache/uv/wheels-v5/x")
        ToolCaches.locate = { "/opt/tools/" + $0 }
        var cfg = config
        cfg.cacheRoots = [root + "/elsewhere"]

        let result = plan(cfg)

        XCTAssertEqual(result.actions.map(\.target), [])
        XCTAssertEqual(result.skips.map(\.target), [])
    }

    func testHomebrewIsCleanedOnlyForTheCacheBrewUses() throws {
        try make("home/Library/Caches/Homebrew/downloads/x")
        ToolCaches.locate = { "/opt/tools/" + $0 }
        XCTAssertEqual(plan().actions.map(\.target), [])
        let saved = ToolCaches.brewCache
        defer { ToolCaches.brewCache = saved }
        ToolCaches.brewCache = root + "/home/Library/Caches/Homebrew"
        XCTAssertEqual(plan().actions.map(\.command), [["brew", "cleanup", "--prune=30"]])
    }

    func testRunningACleanupRecordsWhatTheCacheLost() throws {
        let junk = try make("home/.npm/_cacache/content-v2/sha512/aa/junk", String(repeating: "x", count: 100_000))
        ToolCaches.locate = { "/opt/tools/" + $0 }
        var ran: [String] = []
        ToolCaches.runTool = { argv in
            ran = argv
            try? FileManager.default.removeItem(atPath: junk)
            return ShellResult(status: 0, stdout: "", stderr: "")
        }
        let action = try XCTUnwrap(plan().actions.first)

        let done = ToolCaches.execute(action)

        XCTAssertEqual(done.status, .removed)
        XCTAssertGreaterThanOrEqual(done.bytes, 100_000)
        XCTAssertEqual(Array(ran.dropFirst()), ["HOMEBREW_NO_AUTO_UPDATE=1", "/opt/tools/npm", "cache", "verify", "--cache", root + "/home/.npm"])
        XCTAssertTrue(ran[0].hasPrefix("PATH=/opt/tools:"))
        XCTAssertNotNil(ToolCaches.lastRun("npm"))
        XCTAssertEqual(plan().actions.map(\.target), [])
    }
}
