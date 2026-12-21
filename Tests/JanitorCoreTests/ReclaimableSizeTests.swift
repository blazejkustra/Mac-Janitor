import XCTest
@testable import JanitorCore

final class ReclaimableSizeTests: XCTestCase {
    var root = ""
    let size: Int64 = 4_194_304
    /// Folders and changed blocks cost a few kilobytes of their own.
    let slack: Int64 = 100_000

    override func setUpWithError() throws {
        root = FS.canonical(FileManager.default.temporaryDirectory.path) + "/janitor-reclaim-\(UUID().uuidString)"
        for dir in ["tree/sub", "elsewhere"] {
            try FileManager.default.createDirectory(atPath: root + "/" + dir, withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(atPath: root)
    }

    func write(_ path: String) throws {
        let data = Data((0..<Int(size)).map { _ in UInt8.random(in: 0...255) })
        try data.write(to: URL(fileURLWithPath: root + "/" + path))
    }

    func clone(_ from: String, _ to: String) {
        XCTAssertEqual(clonefile(root + "/" + from, root + "/" + to, 0), 0, String(cString: strerror(errno)))
    }

    func hardLink(_ from: String, _ to: String) {
        XCTAssertEqual(link(root + "/" + from, root + "/" + to), 0, String(cString: strerror(errno)))
    }

    func assertFrees(_ path: String, _ bytes: Int64, line: UInt = #line) {
        XCTAssertEqual(Double(FS.reclaimableSize(root + "/" + path)), Double(bytes), accuracy: Double(slack), line: line)
    }

    func testAFileOfItsOwnCountsInFull() throws {
        try write("tree/a")
        assertFrees("tree", size)
        assertFrees("tree/a", size)
        XCTAssertEqual(FS.reclaimableSize(root + "/missing"), 0)
    }

    func testACloneElsewhereKeepsTheSpace() throws {
        try write("elsewhere/a")
        clone("elsewhere/a", "tree/a")
        assertFrees("tree", 0)
        XCTAssertGreaterThanOrEqual(FS.allocatedSize(root + "/tree"), size)
        try FileManager.default.removeItem(atPath: root + "/elsewhere/a")
        assertFrees("tree", size)
    }

    func testClonesAllInsideCountOnce() throws {
        try write("tree/a")
        clone("tree/a", "tree/b")
        clone("tree/a", "tree/sub/c")
        assertFrees("tree", size)
        assertFrees("tree/sub", 0)
    }

    func testOnlyTheChangedPartOfACloneIsItsOwn() throws {
        try write("elsewhere/a")
        clone("elsewhere/a", "tree/a")
        let file = try FileHandle(forWritingTo: URL(fileURLWithPath: root + "/tree/a"))
        file.write(Data(repeating: 7, count: 1_048_576))
        try file.synchronize()
        try file.close()
        assertFrees("tree", 1_048_576)
    }

    func testHardLinksCountOnceAndOnlyWhenAllAreInside() throws {
        try write("tree/a")
        hardLink("tree/a", "tree/sub/b")
        assertFrees("tree", size)
        assertFrees("tree/sub", 0)
        hardLink("tree/a", "elsewhere/c")
        assertFrees("tree", 0)
    }

    func testALinkedFileWithACloneNeedsBothInside() throws {
        try write("tree/a")
        hardLink("tree/a", "tree/b")
        clone("tree/a", "tree/sub/c")
        assertFrees("tree", size)
        clone("tree/a", "elsewhere/d")
        assertFrees("tree", 0)
    }

    func testCompressedFilesCountWhatTheyOccupy() throws {
        try Data(repeating: 65, count: 20_000_000).write(to: URL(fileURLWithPath: root + "/elsewhere/plain"))
        XCTAssertTrue(Shell.run(["ditto", "--noclone", "--hfsCompression", root + "/elsewhere/plain", root + "/tree/packed"]).ok)
        let allocated = FS.allocatedSize(root + "/tree")
        XCTAssertGreaterThan(allocated, 0)
        XCTAssertLessThan(allocated, 20_000_000)
        XCTAssertEqual(FS.reclaimableSize(root + "/tree"), allocated)
    }

    func testAVolumeWithoutClonesCountsAllocatedBytes() throws {
        let volume = root + "/volume", image = root + "/hfs.dmg"
        XCTAssertTrue(Shell.run(["hdiutil", "create", "-quiet", "-size", "20m", "-fs", "HFS+", "-volname", "h", image]).ok)
        try FileManager.default.createDirectory(atPath: volume, withIntermediateDirectories: true)
        XCTAssertTrue(Shell.run(["hdiutil", "attach", "-quiet", "-nobrowse", "-mountpoint", volume, image]).ok)
        defer { Shell.run(["hdiutil", "detach", "-quiet", "-force", volume]) }
        try FileManager.default.createDirectory(atPath: volume + "/tree", withIntermediateDirectories: true)
        try write("volume/tree/a")
        XCTAssertEqual(FS.reclaimableSize(volume + "/tree"), FS.allocatedSize(volume + "/tree"))
        XCTAssertGreaterThanOrEqual(FS.reclaimableSize(volume + "/tree"), size)
    }

    func testUnknownFoldersListWhatTheyFree() throws {
        try write("elsewhere/a")
        for name in ["one", "two"] {
            try FileManager.default.createDirectory(atPath: root + "/tree/" + name, withIntermediateDirectories: true)
        }
        clone("elsewhere/a", "tree/one/store-clone")
        try write("tree/one/own")
        clone("tree/one/own", "tree/two/own")
        var cfg = Config()
        cfg.worktreeSearchRoot = root + "/tree"

        let found = UnknownFolders.find(cfg, minBytes: 1_000_000)

        XCTAssertEqual(found.map(\.path), [root + "/tree"])
        XCTAssertEqual(Double(found.first?.bytes ?? 0), Double(size), accuracy: Double(slack))
    }

    func testAReportSavedByAnOlderVersionStillDecodes() throws {
        let json = """
        {"actions":[{"bytes":6371000000,"category":"worktree","reason":"merged","status":"removed","target":"/w"}],
         "dryRun":false,"finishedAt":"2026-12-20T03:04:05Z","freeBytesAfter":2,"freeBytesBefore":1,"issues":[],
         "skips":[{"bytes":5,"category":"cache","kept":false,"reason":"in use","target":"/c"}],"startedAt":"2026-12-20T03:00:00Z"}
        """
        let report = try JSONDecoder.janitor.decode(Report.self, from: Data(json.utf8))
        XCTAssertEqual(report.removedBytes, 6_371_000_000)
        XCTAssertEqual(report.skips.first?.bytes, 5)
    }
}
