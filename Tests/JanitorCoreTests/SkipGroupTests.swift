import XCTest
@testable import JanitorCore

final class SkipGroupTests: XCTestCase {
    func skip(_ c: JanitorCore.Category, _ target: String, _ reason: String, kept: Bool = false, bytes: Int64 = 0) -> Skip {
        Skip(category: c, target: target, reason: reason, kept: kept, bytes: bytes)
    }

    func testEachVetoMapsToItsCause() {
        let cases: [(Skip, SkipCause)] = [
            (skip(.build, "/a", "kept", kept: true), .pinned),
            (skip(.nodeModules, "/b", "worktree untouched for 2.1 days, but in use (open: /b/x.node)"), .inUse),
            (skip(.worktree, "/c", "abandoned: untouched for 9.3 days, but in use (working directory: /c)"), .inUse),
            (skip(.avd, "Pixel", "unused for 9 days, but its emulator is running"), .inUse),
            (skip(.scratchpad, "/d", "untouched for 1 days, but in use (T3 thread: Argent review)"), .liveThread),
            (skip(.scratchpad, "/e", "untouched for 3 days, but T3 threads cannot be read"), .liveThread),
            (skip(.build, "/f", "witryna untouched for 38 days, but referenced by LaunchAgent io.witryna.web.plist"), .launchAgent),
            (skip(.worktree, "/g", "abandoned: untouched for 13.1 days; held only by watchman, but /h links into it"), .linked),
            (skip(.worktree, "/i", "merged, untouched for 4 days, but a volume is mounted at /i/mnt"), .needsLook),
            (skip(.worktree, "/j", "untouched for 20 days, but no repo found holds this worktree"), .needsLook),
        ]
        for (s, cause) in cases {
            XCTAssertEqual(SkipCause(s), cause, s.reason)
        }
    }

    func testGroupsAddUpWithoutCountingNestedItemsTwice() {
        let skips = [
            skip(.worktree, "/w/one", "abandoned, but in use (open: /w/one/a)", bytes: 3_000),
            skip(.nodeModules, "/w/one/node_modules", "idle, but in use (open: /w/one/a)", bytes: 2_000),
            skip(.build, "/p/dist", "idle, but referenced by LaunchAgent x.plist", bytes: 500),
            skip(.cache, "/c/pinned", "kept", kept: true, bytes: 700),
        ]
        let groups = SkipGroup.of(skips)
        XCTAssertEqual(groups.map(\.cause), [.inUse, .pinned, .launchAgent])
        XCTAssertEqual(groups[0].count, 2)
        XCTAssertEqual(groups[0].bytes, 3_000)
        XCTAssertEqual(SkipGroup.keptBytes(skips), 4_200)
        XCTAssertEqual(groups.reduce(0) { $0 + $1.bytes }, SkipGroup.keptBytes(skips))
    }

    func testLowDiskNotifiesOnceEveryFewHoursBelowItsThreshold() {
        let cfg = Config()
        let now = Date()
        let low: Int64 = 8_000_000_000
        XCTAssertTrue(LowDisk.shouldNotify(freeBytes: low, cfg: cfg, lastNotified: nil, now: now))
        XCTAssertFalse(LowDisk.shouldNotify(freeBytes: low, cfg: cfg, lastNotified: now.addingTimeInterval(-3600), now: now))
        XCTAssertTrue(LowDisk.shouldNotify(freeBytes: low, cfg: cfg, lastNotified: now.addingTimeInterval(-7 * 3600), now: now))
        XCTAssertFalse(LowDisk.shouldNotify(freeBytes: 12_000_000_000, cfg: cfg, lastNotified: nil, now: now))
        var off = cfg
        off.notifyBelowGB = 0
        XCTAssertFalse(LowDisk.shouldNotify(freeBytes: low, cfg: off, lastNotified: nil, now: now))
    }

    func testLowDiskCleansOnlyWhenTurnedOnUnpausedAndNotJustRun() {
        var cfg = Config()
        let now = Date()
        let low: Int64 = 15_000_000_000
        XCTAssertFalse(LowDisk.shouldClean(freeBytes: low, cfg: cfg, lastRunStart: nil, now: now))
        cfg.cleanWhenLowDisk = true
        XCTAssertTrue(LowDisk.shouldClean(freeBytes: low, cfg: cfg, lastRunStart: now.addingTimeInterval(-3600), now: now))
        XCTAssertFalse(LowDisk.shouldClean(freeBytes: low, cfg: cfg, lastRunStart: now.addingTimeInterval(-600), now: now))
        XCTAssertFalse(LowDisk.shouldClean(freeBytes: 25_000_000_000, cfg: cfg, lastRunStart: nil, now: now))
        cfg.paused = true
        XCTAssertFalse(LowDisk.shouldClean(freeBytes: low, cfg: cfg, lastRunStart: nil, now: now))
    }

    func testLowDiskMessageSaysWhatACleanCanFree() {
        XCTAssertEqual(LowDisk.message(freeBytes: 8_000_000_000, canFree: 12_000_000_000, keptBytes: 0).body,
                       "Mac Janitor can free 12 GB. Open it to clean.")
        XCTAssertEqual(LowDisk.message(freeBytes: 8_000_000_000, canFree: 0, keptBytes: 15_000_000_000).body,
                       "Nothing is ready to remove. 15 GB is kept; open Mac Janitor to see what holds it.")
        XCTAssertEqual(LowDisk.message(freeBytes: 8_000_000_000, canFree: nil, keptBytes: 0).title, "Only 8 GB free")
    }
}
