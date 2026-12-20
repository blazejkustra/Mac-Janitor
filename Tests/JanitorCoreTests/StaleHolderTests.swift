import XCTest
@testable import JanitorCore

final class StaleHolderTests: XCTestCase {
    let day: TimeInterval = 86400

    func facts(ppid: Int = 1, days: Double = 9, cpu: TimeInterval = 0.02, terminal: Bool = false, _ command: String) -> Guards.ProcessFacts {
        Guards.ProcessFacts(ppid: ppid, running: days * day, cpu: cpu, hasTerminal: terminal, command: command)
    }

    func testPsTimesParse() {
        XCTAssertEqual(Guards.duration("05:03"), 303)
        XCTAssertEqual(Guards.duration("0:00.02")!, 0.02, accuracy: 0.001)
        XCTAssertEqual(Guards.duration("9-01:02:03"), 9 * 86400 + 3723)
        XCTAssertNil(Guards.duration("abc"))
        let table = Guards.parsePs("  94213     1 5-21:36:10   0:00.02 ??       dns-sd -G v4 softoobox.local\n")
        XCTAssertEqual(table[94213], Guards.ProcessFacts(ppid: 1, running: 5 * day + 77770, cpu: 0.02, hasTerminal: false,
                                                         command: "dns-sd -G v4 softoobox.local"))
    }

    func testHoldersAreClassified() {
        let holders = [
            Holder(path: "/w/b", process: "adb", pid: 21012, kind: .cwd),
            Holder(path: "/w/c", process: "dns-sd", pid: 94213, kind: .cwd),
            Holder(path: "/w/d", process: "node", pid: 500, kind: .cwd),
            Holder(path: "/w/e", process: "next-server", pid: 600, kind: .cwd),
            Holder(path: "/w/f", process: "zsh", pid: 700, kind: .cwd),
            Holder(path: "/w/g", process: "node", pid: 800, kind: .cwd),
        ]
        let table: [Int: Guards.ProcessFacts] = [
            21012: facts(days: 1, "adb -L tcp:5037 fork-server server"),
            94213: facts("dns-sd -G v4 softoobox.local"), 500: facts(ppid: 499, "node server.js"),
            600: facts("next-server"), 700: facts(terminal: true, "-zsh"), 800: facts(days: 3, cpu: 4000, "node build.js"),
        ]

        let classified = Guards.classify(holders, processes: table, launchdJobs: [600], staleAfter: 12 * 3600)

        XCTAssertEqual(classified.map(\.standing), [.daemon, .stale, nil, nil, nil, nil])
        XCTAssertEqual(classified[1].note, "orphaned, running 9.0 days, 0 s of CPU")
        XCTAssertEqual(classified[1].command, "dns-sd -G v4 softoobox.local")
    }

    func testDeletedFilesDoNotVetoAndOnlyHoldsUnderTheJudgedPathAreChecked() {
        let gone = "/w/a/gone.output", other = "/x/b/elsewhere.log"
        var checked: [String] = []
        let guards = Guards(openPaths: [gone, other], cwdPaths: ["/x/c"], launchAgentStrings: [],
                            holders: [Holder(path: gone, process: "dns-sd", pid: 6813, kind: .openFile, standing: .stale,
                                             note: "orphaned, running 9.0 days, 0 s of CPU")],
                            exists: { checked.append($0); return $0 != gone })

        XCTAssertNil(guards.veto("/w/a"))
        XCTAssertEqual(guards.holders(in: "/w/a").map(\.standing), [.deletedFile])
        XCTAssertEqual(guards.holders(in: "/w/a").map(\.note), [nil])
        XCTAssertEqual(Set(checked), [gone])
        XCTAssertEqual(guards.veto("/x/b"), "in use (open: /x/b/elsewhere.log)")
    }

    func testOnlyStaleHoldersAreNamedInTheVeto() {
        let stale = Holder(path: "/w/c", process: "dns-sd", pid: 94213, kind: .cwd, standing: .stale,
                           command: "dns-sd -G v4 x.local", note: "orphaned, running 5.9 days, 0 s of CPU")
        let busy = Holder(path: "/w/d", process: "node", pid: 500, kind: .cwd)
        let guards = Guards(openPaths: [], cwdPaths: ["/w/c", "/w/d"], launchAgentStrings: [], holders: [stale, busy])

        XCTAssertEqual(guards.veto("/w/c"), "in use (working directory: /w/c) by a stale process, dns-sd (pid 94213): "
                       + "orphaned, running 5.9 days, 0 s of CPU; `janitor stop-holders /w/c` can stop it")
        XCTAssertEqual(guards.veto("/w/d"), "in use (working directory: /w/d)")
        XCTAssertEqual(HolderStop.staleHolders(of: "/w", guards: guards).map(\.pid), [94213])
    }

    func testStoppingSendsTermOnlyToTheSameCommand() throws {
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["600"]
        try sleeper.run()
        defer { if sleeper.isRunning { sleeper.terminate() } }
        let pid = Int(sleeper.processIdentifier)
        let holder = Holder(path: "/w", process: "sleep", pid: pid, kind: .cwd, standing: .stale, command: "/bin/sleep 600")

        var renamed = holder
        renamed.command = "/bin/sleep 601"
        XCTAssertEqual(HolderStop.stop([renamed]).map(\.result), ["left alone: it exited or now runs something else"])
        XCTAssertTrue(sleeper.isRunning)

        XCTAssertEqual(HolderStop.stop([holder]).map(\.result), ["stopped"])
        XCTAssertFalse(sleeper.isRunning)
    }
}
