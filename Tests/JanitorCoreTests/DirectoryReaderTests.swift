import XCTest
@testable import JanitorCore

final class DirectoryReaderTests: XCTestCase {
    var root = ""

    override func setUpWithError() throws {
        root = FS.canonical(FileManager.default.temporaryDirectory.path) + "/janitor-reader-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        Shell.run(["chmod", "-R", "u+rwx", root])
        try FileManager.default.removeItem(atPath: root)
    }

    /// The walk as it was before folders were read in bulk: a listing, then an `lstat` per entry.
    func lstatWalk(_ root: String, skipping: Set<String> = []) -> [String: String] {
        var found: [String: String] = [:]
        var stack = [root]
        while let dir = stack.popLast() {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] {
                let path = dir + "/" + name
                guard !skipping.contains(path), let st = FS.lstatInfo(path) else { continue }
                found[path] = describe(st)
                if st.st_mode & S_IFMT == S_IFDIR { stack.append(path) }
            }
        }
        return found
    }

    func walk(_ root: String, skipping: Set<String> = []) -> [String: String] {
        var found: [String: String] = [:]
        FS.walk(root, skipping: skipping) { path, _, st, _ in
            found[path] = self.describe(st)
            return true
        }
        return found
    }

    func describe(_ st: stat) -> String {
        func time(_ t: timespec) -> String { "\(t.tv_sec).\(t.tv_nsec)" }
        let isFolder = st.st_mode & S_IFMT == S_IFDIR
        // Another walk's listing sets a folder's access time, and only files are matched by link count.
        return "mode \(st.st_mode) inode \(st.st_ino) links \(isFolder ? 0 : st.st_nlink) blocks \(st.st_blocks) "
            + "size \(isFolder ? 0 : st.st_size) modified \(time(st.st_mtimespec)) changed \(time(st.st_ctimespec)) "
            + "read \(isFolder ? "" : time(st.st_atimespec))"
    }

    func makeRandomTree(entries: Int) throws {
        var folders = [root], files: [String] = []
        for i in 0..<entries {
            let path = folders.randomElement()! + "/" + ["f", "żółć ", "日本", ".hidden", "e\u{301}"].randomElement()! + "\(i)"
            switch Int.random(in: 0..<10) {
            case 0, 1:
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
                folders.append(path)
            case 2: symlink(["/", "missing", root].randomElement()!, path)
            case 3: if let file = files.randomElement() { link(file, path) }
            case 4: if let file = files.randomElement() { clonefile(file, path, UInt32(CLONE_NOFOLLOW)) }
            case 5: mkfifo(path, 0o600)
            default:
                try Data(count: Int.random(in: 0...50_000)).write(to: URL(fileURLWithPath: path))
                var times = [Int.random(in: 1...1_700_000_000), Int.random(in: 1...1_700_000_000)].map { timeval(tv_sec: $0, tv_usec: 5) }
                utimes(path, &times)
                chmod(path, [0o600, 0o755, 0o444].randomElement()!)
                files.append(path)
            }
        }
        chmod(folders.last!, 0)
    }

    func testAWalkFindsWhatListingAndLstatFind() throws {
        try makeRandomTree(entries: 3000)
        // More than one buffer's worth in a single folder.
        try FileManager.default.createDirectory(atPath: root + "/wide", withIntermediateDirectories: true)
        for i in 0..<1500 { FileManager.default.createFile(atPath: root + "/wide/a-rather-long-file-name-\(i)", contents: nil) }
        try Data(repeating: 65, count: 2_000_000).write(to: URL(fileURLWithPath: root + "/plain"))
        XCTAssertTrue(Shell.run(["ditto", "--noclone", "--hfsCompression", root + "/plain", root + "/compressed"]).ok)

        let expected = lstatWalk(root)
        XCTAssertGreaterThan(expected.count, 4000)
        XCTAssertEqual(walk(root), expected)

        let skipping = Set(expected.keys.shuffled().prefix(20))
        XCTAssertEqual(walk(root, skipping: skipping), lstatWalk(root, skipping: skipping))
    }

    func testABulkReadSeesTheSameSpaceAsASingleOne() throws {
        try makeRandomTree(entries: 2000)
        let reader = DirectoryReader(measuringSpace: true)
        for folder in [root] + lstatWalk(root).keys.filter(FS.isDirectory) where access(folder, R_OK) == 0 {
            let bulk = try XCTUnwrap(reader.bulkEntries(folder)), single = try XCTUnwrap(reader.singleEntries(folder))
            XCTAssertEqual(bulk.map { "\($0.name) \($0.space!)" }.sorted(), single.map { "\($0.name) \($0.space!)" }.sorted())
        }
    }

    func testAWalkCrossesIntoAMountOnlyWhenItIsNotSkipped() throws {
        let volume = root + "/volume", image = root + "/v.dmg"
        XCTAssertTrue(Shell.run(["hdiutil", "create", "-quiet", "-size", "4m", "-fs", "APFS", "-volname", "v", image]).ok)
        try FileManager.default.createDirectory(atPath: volume, withIntermediateDirectories: true)
        XCTAssertTrue(Shell.run(["hdiutil", "attach", "-quiet", "-nobrowse", "-mountpoint", volume, image]).ok)
        defer { Shell.run(["hdiutil", "detach", "-quiet", "-force", volume]) }
        FileManager.default.createFile(atPath: volume + "/inside", contents: Data(count: 10))

        XCTAssertNotNil(walk(root)[volume + "/inside"])
        XCTAssertEqual(walk(root)[volume], lstatWalk(root)[volume])
        XCTAssertEqual(Set(walk(root, skipping: FS.mountPoints()).keys), [image])
    }

    func testAWalkStopsAndDescendsAsTheVisitSays() throws {
        for path in ["a/inner", "b/inner"] {
            try FileManager.default.createDirectory(atPath: root + "/" + path, withIntermediateDirectories: true)
        }
        var visited: [String] = []
        FS.walk(root) { _, name, _, _ in visited.append(name); return name != "a" }
        XCTAssertEqual(visited.sorted(), ["a", "b", "inner"])
        visited = []
        FS.walk(root) { _, name, _, stop in visited.append(name); stop = true; return true }
        XCTAssertEqual(visited.count, 1)
    }
}
