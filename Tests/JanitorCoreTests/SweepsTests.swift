import XCTest
@testable import JanitorCore

/// Trash, caches, build output, large files and system images against a scratch tree.
final class SweepsTests: XCTestCase {
    var root = ""
    let none = Guards(openPaths: [], launchAgentStrings: [])

    override func setUpWithError() throws {
        root = FS.canonical(FileManager.default.temporaryDirectory.path) + "/janitor-sweeps-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: root)
    }

    func make(_ path: String, _ text: String = "x") throws -> String {
        let full = root + "/" + path
        try FileManager.default.createDirectory(atPath: (full as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try text.write(toFile: full, atomically: false, encoding: .utf8)
        return full
    }

    func repo(_ dir: String, committing paths: [String] = []) throws {
        let path = root + "/" + dir
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        XCTAssertTrue(Shell.run(["git", "init", "-q"], cwd: path).ok)
        guard !paths.isEmpty else { return }
        XCTAssertTrue(Shell.run(["git", "add", "--"] + paths, cwd: path).ok)
        XCTAssertTrue(Shell.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "init"], cwd: path).ok)
    }

    /// Sets access and modification times of `path` and everything under it.
    func backdate(_ path: String, days: Double) {
        let t = time_t(Date().addingTimeInterval(-days * 86400).timeIntervalSince1970)
        var times = [timeval(tv_sec: t, tv_usec: 0), timeval(tv_sec: t, tv_usec: 0)]
        FS.walk(path) { p, _, _, _ in lutimes(p, &times); return true }
        lutimes(path, &times)
    }

    func testTrashGoesByWhenItWasTrashedNotByItsAge() throws {
        var cfg = Config()
        cfg.trashDir = root + "/Trash"
        let old = try make("Trash/old.mov")
        backdate(old, days: 400)
        _ = try make("Trash/.DS_Store")
        var skips: [Skip] = [], issues: [Issue] = []
        // Just trashed: an ancient mtime does not count.
        XCTAssertEqual(TrashJanitor.plan(cfg, guards: none, now: Date(), skips: &skips, issues: &issues).map(\.target), [])
        let later = Date().addingTimeInterval(8 * 86400)
        XCTAssertEqual(TrashJanitor.plan(cfg, guards: none, now: later, skips: &skips, issues: &issues).map(\.target), [old])
        XCTAssertEqual(issues, [])
    }

    func testCacheEntryStaysWhileAFileInItIsRead() throws {
        var cfg = Config()
        cfg.cacheRoots = [root + "/Caches"]
        let stale = try make("Caches/stale/blob")
        let read = try make("Caches/read/blob")
        let apple = try make("Caches/com.apple.thing/blob")
        for p in [stale, read, apple] { backdate((p as NSString).deletingLastPathComponent, days: 40) }
        var times = [timeval(tv_sec: time_t(Date().timeIntervalSince1970), tv_usec: 0),
                     timeval(tv_sec: time_t(Date().addingTimeInterval(-40 * 86400).timeIntervalSince1970), tv_usec: 0)]
        lutimes(read, &times)
        var skips: [Skip] = []
        let plan = CacheJanitor.plan(cfg, guards: none, now: Date(), skips: &skips)
        XCTAssertEqual(plan.map(\.target), [root + "/Caches/stale"])
        XCTAssertEqual(plan.first?.reason, "unused for 40 days")
    }

    func testCachesMacOSProtectsAreLeftToMacOS() throws {
        let real = FS.isProtectedByMacOS
        defer { FS.isProtectedByMacOS = real }
        FS.isProtectedByMacOS = { $0.hasSuffix("/familycircled") }
        var cfg = Config()
        cfg.cacheRoots = [root + "/Caches"]
        for name in ["familycircled", "stale"] {
            _ = try make("Caches/\(name)/blob")
            backdate(root + "/Caches/" + name, days: 40)
        }
        var skips: [Skip] = []

        XCTAssertEqual(CacheJanitor.plan(cfg, guards: none, now: Date(), skips: &skips).map(\.target), [root + "/Caches/stale"])
        XCTAssertTrue(skips.isEmpty)
    }

    func testOnlyPrivacyProtectionCountsAsProtected() throws {
        let locked = try make("locked/blob"), immutable = try make("immutable/blob")
        chmod(root + "/locked", 0)
        chflags(root + "/immutable", UInt32(UF_IMMUTABLE))
        defer {
            chmod(root + "/locked", 0o755)
            chflags(root + "/immutable", 0)
        }

        for path in [root + "/locked", locked, root + "/immutable", immutable, root + "/missing"] {
            XCTAssertFalse(FS.isProtectedByMacOS(path), path)
        }
        try XCTSkipIf(Privacy.hasFullDiskAccess, "macOS protects nothing from a process with Full Disk Access")
        XCTAssertTrue(FS.isProtectedByMacOS("/Library/Application Support/com.apple.TCC/TCC.db"))
    }

    func testBuildOutputNeedsItsMarkerAndAnIdleProject() throws {
        try repo("idle")
        _ = try make("idle/.gitignore", "node_modules/\nbuild/\n")
        _ = try make("idle/package.json", "{}")
        _ = try make("idle/node_modules/a/index.js")
        _ = try make("idle/android/build.gradle")
        _ = try make("idle/android/build/out.apk")
        _ = try make("idle/docs/build/index.html")
        try repo("busy")
        _ = try make("busy/package.json", "{}")
        _ = try make("busy/node_modules/a/index.js")
        try repo("fresh-output")
        _ = try make("fresh-output/Cargo.toml")
        _ = try make("fresh-output/target/debug/bin")
        try repo("owned")
        _ = try make("owned/package.json", "{}")
        // Installed tools and editor extensions: no build makes these again.
        _ = try make(".vscode/extensions/ext/.git/HEAD", "ref: refs/heads/main")
        _ = try make(".vscode/extensions/ext/package.json", "{}")
        _ = try make(".vscode/extensions/ext/node_modules/a/index.js")
        _ = try make("loose/package.json", "{}")
        _ = try make("loose/node_modules/a/index.js")
        _ = try make("sdk/runtimes/node/lib/node_modules/npm/package.json", "{}")
        _ = try make("sdk/runtimes/node/lib/node_modules/npm/node_modules/a/index.js")
        _ = try make("owned/node_modules/a/index.js")
        for p in ["idle", "busy", "fresh-output", "owned", ".vscode", "sdk", "loose"] { backdate(root + "/" + p, days: 20) }
        _ = try make("busy/src/edited.js")
        _ = try make("fresh-output/target/debug/rebuilt")

        let scan = HomeScan.scan(root, skipping: [], largeFileBytes: nil)
        // `docs/build` has no Gradle or Xcode project beside it.
        XCTAssertFalse(scan.artifacts.contains { $0.path.hasSuffix("docs/build") })
        XCTAssertEqual(Set(scan.artifacts.filter { $0.path.hasPrefix(root + "/idle/") }.map(\.project)), [root + "/idle"])
        XCTAssertEqual(Set(scan.artifacts.map { String($0.path.dropFirst(root.count + 1)) }),
                       ["idle/node_modules", "idle/android/build", "busy/node_modules", "fresh-output/target", "owned/node_modules"])
        // A clean names its targets; the same rules apply without the walk.
        let named = HomeScan.named(scan.artifacts.map(\.path) + [root + "/.vscode/extensions/ext/node_modules",
                                                                  root + "/sdk/runtimes/node/lib/node_modules/npm/node_modules",
                                                                  root + "/loose/node_modules", root + "/idle/docs/build"],
                                   root: root, skipping: [], largeFileBytes: nil)
        XCTAssertEqual(Set(named.artifacts.map(\.path)), Set(scan.artifacts.map(\.path)))
        XCTAssertEqual(HomeScan.named([root + "/owned/node_modules"], root: root, skipping: [root + "/owned"],
                                      largeFileBytes: nil).artifacts.count, 0)

        var skips: [Skip] = []
        let plan = BuildJanitor.plan(Config(), guards: none, now: Date(), scan: scan,
                                     owner: { $0.hasPrefix(self.root + "/owned/") ? "node_modules" : nil }, skips: &skips)
        XCTAssertEqual(plan.map(\.target), [root + "/idle/android/build", root + "/idle/node_modules"])
        XCTAssertEqual(plan.first?.reason, "idle untouched for 20 days")
    }

    func testOutputOfOtherLanguagesNeedsItsMarkerAndNoTrackedFile() throws {
        _ = try make("engine/CMakeLists.txt")
        _ = try make("engine/src/main.cpp")
        _ = try make("engine/build/CMakeCache.txt")
        _ = try make("engine/cmake-build-debug/engine.o")
        _ = try make("engine/tools/bin/run.sh")
        _ = try make("engine/.gitignore", "build/\ncmake-build-*/\n")
        try repo("engine")
        _ = try make("api/Api.csproj")
        _ = try make("api/Program.cs")
        _ = try make("api/bin/Debug/Api.dll")
        _ = try make("api/obj/project.assets.json")
        _ = try make("api/.gitignore", "bin/\nobj/\n")
        try repo("api")
        _ = try make("ml/pyproject.toml")
        _ = try make("ml/.venv/lib/python3.12/site-packages/numpy/core.so")
        _ = try make("ml/.venv/pyvenv.cfg")
        _ = try make("ml/.gitignore", ".venv/\n")
        try repo("ml")
        _ = try make("legacy/Legacy.csproj")
        _ = try make("legacy/bin/vendor.dll")
        _ = try make("legacy/obj/project.assets.json")
        _ = try make("legacy/.gitignore", "obj/\n")
        try repo("legacy", committing: ["Legacy.csproj", "bin/vendor.dll"])
        for p in ["engine", "api", "ml", "legacy"] { backdate(root + "/" + p, days: 20) }

        let scan = HomeScan.scan(root, skipping: [], largeFileBytes: nil)
        XCTAssertEqual(Set(scan.artifacts.map { String($0.path.dropFirst(root.count + 1)) }),
                       ["engine/build", "engine/cmake-build-debug", "api/bin", "api/obj", "ml/.venv", "legacy/bin", "legacy/obj"])

        var skips: [Skip] = []
        let plan = BuildJanitor.plan(Config(), guards: none, now: Date(), scan: scan, owner: { _ in nil }, skips: &skips)
        XCTAssertEqual(plan.map { String($0.target.dropFirst(root.count + 1)) },
                       ["api/bin", "api/obj", "engine/build", "engine/cmake-build-debug", "legacy/obj", "ml/.venv"])
    }

    func testOutputGitDoesNotIgnoreStays() throws {
        _ = try make("kept/CMakeLists.txt")
        _ = try make("kept/out/results.csv")
        try repo("kept", committing: ["CMakeLists.txt"])
        _ = try make("ignored/CMakeLists.txt")
        _ = try make("ignored/.gitignore", "out/\n")
        _ = try make("ignored/out/results.csv")
        try repo("ignored", committing: ["CMakeLists.txt", ".gitignore"])
        for p in ["kept", "ignored"] { backdate(root + "/" + p, days: 20) }

        let scan = HomeScan.scan(root, skipping: [], largeFileBytes: nil)
        XCTAssertEqual(Set(scan.artifacts.map { String($0.path.dropFirst(root.count + 1)) }), ["kept/out", "ignored/out"])
        var skips: [Skip] = []
        let plan = BuildJanitor.plan(Config(), guards: none, now: Date(), scan: scan, owner: { _ in nil }, skips: &skips)
        XCTAssertEqual(plan.map(\.target), [root + "/ignored/out"])
    }

    func testAFreshFileInAnUnmarkedBuildFolderKeepsTheProjectBusy() throws {
        try repo("app")
        _ = try make("app/.gitignore", "node_modules/\n")
        _ = try make("app/package.json", "{}")
        _ = try make("app/node_modules/a/index.js")
        _ = try make("app/docs/build/index.html")
        backdate(root + "/app", days: 20)
        _ = try make("app/docs/build/edited.html")

        let scan = HomeScan.scan(root, skipping: [], largeFileBytes: nil)
        XCTAssertEqual(scan.artifacts.map(\.path), [root + "/app/node_modules"])
        var skips: [Skip] = []
        XCTAssertEqual(BuildJanitor.plan(Config(), guards: none, now: Date(), scan: scan, owner: { _ in nil }, skips: &skips).count, 0)
    }

    func testLargeFilesSkipHiddenFoldersDiskImagesAndGitPacks() throws {
        func big(_ path: String) throws -> String {
            let p = try make(path, "")
            let h = try FileHandle(forWritingTo: URL(fileURLWithPath: p))
            try h.truncate(atOffset: 600_000_000)
            try h.close()
            return p
        }
        let stale = try big("Movies/take1.mov")
        let fresh = try big("Movies/take2.mov")
        let hidden = try big(".ollama/blob")
        let image = try big("vm/disk.img")
        let pack = try big("cache/repo/objects/pack/pack-1.pack")
        let small = try make("Movies/small.mov")
        for p in [stale, hidden, image, pack, small] { backdate(p, days: 90) }
        _ = fresh

        let scan = HomeScan.scan(root, skipping: [], largeFileBytes: 500_000_000)
        XCTAssertEqual(Set(scan.largeFiles), [stale, fresh])
        var skips: [Skip] = []
        let plan = LargeFileJanitor.plan(Config(), guards: none, now: Date(), scan: scan, skips: &skips)
        XCTAssertEqual(plan.map(\.target), [stale])
    }

    func testOnlyUnusedSystemImagesGo() throws {
        var cfg = Config()
        cfg.androidSDK = root + "/sdk"
        cfg.avdHome = root + "/avd"
        let used = try make("sdk/system-images/android-34/google_apis/arm64-v8a/system.img")
        let unused = try make("sdk/system-images/android-23/google_apis/arm64-v8a/system.img")
        let booted = try make("sdk/system-images/android-35/google_apis/arm64-v8a/system.img")
        _ = try make("avd/Pixel.ini", "path=\(root)/avd/Pixel.avd\n")
        _ = try make("avd/Pixel.avd/config.ini", "image.sysdir.1 = system-images/android-34/google_apis/arm64-v8a/\n")
        for p in [used, unused, booted] { backdate((p as NSString).deletingLastPathComponent, days: 30) }
        var times = [timeval(tv_sec: time_t(Date().timeIntervalSince1970), tv_usec: 0),
                     timeval(tv_sec: time_t(Date().addingTimeInterval(-30 * 86400).timeIntervalSince1970), tv_usec: 0)]
        lutimes(booted, &times)

        var skips: [Skip] = []
        let plan = AVDJanitor.planImages(cfg, guards: none, now: Date(), skips: &skips)
        let dir = (unused as NSString).deletingLastPathComponent
        XCTAssertEqual(plan.map(\.target), [dir])

        Safety.protectedPaths = []
        XCTAssertEqual(AVDJanitor.execute(plan[0], cfg).status, .removed)
        // The emptied <tag> and <api> folders go with it.
        XCTAssertFalse(FS.exists(root + "/sdk/system-images/android-23"))
        XCTAssertTrue(FS.exists(root + "/sdk/system-images/android-34/google_apis/arm64-v8a"))
    }

    func testBuildOutputUnderAWatchNobodySubscribesToGoes() throws {
        _ = try make("app/.gitignore", "Pods/\n")
        _ = try make("app/ios/Podfile")
        _ = try make("app/ios/Pods/Manifest.lock")
        try repo("app", committing: [".gitignore", "ios/Podfile"])
        backdate(root + "/app", days: 20)
        let scan = HomeScan.scan(root, skipping: [], largeFileBytes: nil)
        func plan(_ guards: Guards) -> [Action] {
            var skips: [Skip] = []
            return BuildJanitor.plan(Config(), guards: guards, now: Date(), scan: scan, owner: { _ in nil }, skips: &skips)
        }

        let subscribed = Guards(openPaths: [], watchmanPaths: [root + "/app"], launchAgentStrings: [])
        XCTAssertEqual(plan(subscribed).count, 0)
        let idle = Guards(openPaths: [], watchmanPaths: [root + "/app"], idleWatchmanRoots: [root + "/app"], launchAgentStrings: [])
        XCTAssertEqual(plan(idle).map(\.target), [root + "/app/ios/Pods"])
    }

    func testRemovingATargetDropsTheIdleWatchesInIt() throws {
        defer { Watchman.run = { Shell.run(["watchman", "--no-spawn"] + $0, timeout: 30) } }
        var calls: [[String]] = []
        Watchman.run = { calls.append($0); return ShellResult(status: 0, stdout: "{}", stderr: "") }
        let g = Guards(openPaths: [], idleWatchmanRoots: ["/a/app", "/a/app/sub", "/b"], launchAgentStrings: [])
        g.dropIdleWatches(in: "/a/app")
        XCTAssertEqual(calls, [["watch-del", "/a/app"], ["watch-del", "/a/app/sub"]])
    }

    func testVetoFindsOpenFilesUnderAPathAmongSiblingsThatSortBetween() {
        let g = Guards(openPaths: ["/a/b-c/f", "/a/b.d", "/a/b/deep/f", "/z"], launchAgentStrings: [])
        XCTAssertEqual(g.veto("/a/b"), "in use (open: /a/b/deep/f)")
        XCTAssertEqual(g.veto("/a/b.d"), "in use (open: /a/b.d)")
        XCTAssertNil(g.veto("/a/b-"))
        XCTAssertNil(g.veto("/a/bb"))
        XCTAssertNil(g.veto("/zz"))
    }

    func testDeferredRemovalRenamesNowAndPurgesLater() throws {
        _ = try make("doomed/a/b/file")
        let realPurge = FS.purgeDir
        FS.purgeDir = root + "/purge"
        FS.deferRemoval = true
        defer { FS.deferRemoval = false; FS.purgeDir = realPurge }
        Safety.protectedPaths = []
        try FS.remove(root + "/doomed")
        XCTAssertFalse(FS.exists(root + "/doomed"))
        let parked = try FileManager.default.contentsOfDirectory(atPath: FS.purgeDir)
        XCTAssertFalse(parked.isEmpty)
        XCTAssertEqual(FS.purgeNow().removed, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: FS.purgeDir), [])
    }

    func testDetachedPurgeDoesNotHoldTheRunLock() throws {
        let realPurge = FS.purgeDir
        FS.purgeDir = root + "/purge"
        defer { FS.purgeDir = realPurge }
        // Enough files that rm is still at work once purge returns.
        let tree = FS.purgeDir + "/tree"
        try FileManager.default.createDirectory(atPath: tree, withIntermediateDirectories: true)
        for i in 0..<2_000 { FileManager.default.createFile(atPath: "\(tree)/\(i)", contents: nil) }
        let lockPath = root + "/run.lock"
        let held = open(lockPath, O_CREAT | O_RDWR, 0o644)
        XCTAssertEqual(flock(held, LOCK_EX | LOCK_NB), 0)
        Janitor.spawnDetached(["/bin/rm", "-rf", "--", tree])
        close(held)
        XCTAssertTrue(FS.exists(tree), "rm finished before the lock could be probed")
        let probe = open(lockPath, O_RDWR)
        defer { close(probe) }
        XCTAssertEqual(flock(probe, LOCK_EX | LOCK_NB), 0)
    }

    func testDetachedPurgeRunsInItsOwnProcessGroup() throws {
        let out = root + "/pgid"
        Janitor.spawnDetached(["/bin/sh", "-c", "ps -o pgid= -p $$ > '\(out).tmp' && mv '\(out).tmp' '\(out)'"])
        let deadline = Date().addingTimeInterval(10)
        while !FS.exists(out) && Date() < deadline { usleep(50_000) }
        let pgid = try String(contentsOfFile: out, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertNotEqual(Int32(pgid), getpgrp())
    }

    func testAccessProbeIgnoresMissingPaths() throws {
        let readable = try make("readable")
        XCTAssertTrue(Privacy.canOpenAny([root + "/missing", readable]))
        XCTAssertFalse(Privacy.canOpenAny([root + "/missing"]))
    }

    func testWalksLeaveAskingFoldersAloneWithoutFullDiskAccess() {
        let home = Paths.home.path
        XCTAssertEqual(Set(Privacy.unwalked(fullDiskAccess: false)),
                       Set(["Music", "Pictures", "Desktop", "Documents", "Downloads"].map { home + "/" + $0 }))
        XCTAssertEqual(Set(Privacy.unwalked(fullDiskAccess: true)), Set(["Music", "Pictures"].map { home + "/" + $0 }))
    }

    func testOnlyPlansTheCategoriesItNames() throws {
        var cfg = Config()
        cfg.worktreeSearchRoot = root
        cfg.scratchpadRoot = root + "/scratch"
        cfg.scratchRoots = []
        cfg.trashDir = root + "/Trash"
        cfg.cacheRoots = []
        cfg.androidSDK = root + "/sdk"
        cfg.avdHome = root + "/avd"
        cfg.disabled = [.dockerImage]
        let session = try make("scratch/project/session/notes")
        backdate(root + "/scratch/project/session", days: 30)
        cfg.keep = [(session as NSString).deletingLastPathComponent]
        // A planned scratchpad shows up as a kept skip.
        XCTAssertTrue(try Janitor.run(cfg, dryRun: true).skips.contains { $0.category == .scratchpad })
        XCTAssertFalse(try Janitor.run(cfg, dryRun: true, only: ["trash:\(root)/Trash/x"]).skips.contains { $0.category == .scratchpad })
    }
}
