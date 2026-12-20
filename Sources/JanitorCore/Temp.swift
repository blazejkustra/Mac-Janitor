import Foundation

/// What tests and browsers leave in temp folders that macOS only clears at boot: entries in
/// `$TMPDIR`, Chromium's code-sign clones, and temp folders of simulators that no longer exist.
enum TempJanitor {
    static var tempDir = FS.darwinDir(_CS_DARWIN_USER_TEMP_DIR)
    /// Chromium copies its app here on each launch and deletes the copy when it quits cleanly.
    static var cloneDir = FS.darwinDir(_CS_DARWIN_USER_CACHE_DIR).map { ($0 as NSString).deletingLastPathComponent + "/X" }
    static var simulatorTempDir = "/private/var/tmp"
    static var deviceSets = ["Library/Developer/CoreSimulator/Devices", "Library/Developer/XCTestDevices"]
        .map { Paths.home.path + "/" + $0 }
    static var commandLines: () -> [String]? = {
        let r = Shell.run(["ps", "-axww", "-o", "pid=,ppid=,command="], timeout: 30)
        return r.ok ? othersCommandLines(r.stdout, me: getpid()) : nil
    }

    /// The command lines in `ps -o pid=,ppid=,command=` output, less this process and the ones that
    /// started it: `janitor remove <path>`, and the shell an agent ran it in, name the path.
    static func othersCommandLines(_ output: String, me: Int32) -> [String] {
        let rows = lines(output).compactMap { line -> (pid: Int32, ppid: Int32, command: String)? in
            let f = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard f.count == 3, let pid = Int32(f[0]), let ppid = Int32(f[1]) else { return nil }
            return (pid, ppid, String(f[2]))
        }
        let parents = Dictionary(rows.map { ($0.pid, $0.ppid) }, uniquingKeysWith: { a, _ in a })
        var mine: Set<Int32> = []
        var pid: Int32? = me
        while let p = pid, p > 1, mine.insert(p).inserted { pid = parents[p] }
        return rows.filter { !mine.contains($0.pid) }.map(\.command)
    }

    /// Browser profiles and test runner leftovers, which go at any size from 1 MB.
    /// Other entries go from 50 MB.
    static let leftoverPrefixes = [
        "cdp", "puppeteer_dev_chrome_profile-", "playwright_chromiumdev_profile-", "playwright_firefoxdev_profile-",
        "playwright_webkitdev_profile-", "playwright-artifacts-", "com.google.Chrome.", ".com.google.Chrome.",
        "com.google.chrome.for.testing.", "org.chromium.Chromium.", ".org.chromium.Chromium.", "scoped_dir",
        "jest_", "haste-map-", "metro-", "yarn--",
    ]
    static let leftoverMinBytes: Int64 = 1_000_000
    static let otherMinBytes: Int64 = 50_000_000
    static let simDevicePrefix = "com.apple.CoreSimulator.SimDevice."
    /// A running browser keeps its clone open; one this old with no holder was left by a browser that died.
    static let cloneMinAge: TimeInterval = 3600

    static var roots: [String] { [tempDir, simulatorTempDir].compactMap { $0 }.map(FS.canonical) + clones().parents }

    static func plan(_ cfg: Config, guards: Guards, now: Date, skips: inout [Skip], issues: inout [Issue]) -> [Action] {
        guard let commands = commandLines() else {
            issues.append(Issue(.temp, "ps failed, so temp folders a process names cannot be told apart"))
            return []
        }
        let cutoff = now.addingTimeInterval(-cfg.tempIdleHours * 3600)
        var candidates: [(path: String, reason: String)] = []
        if let dir = tempDir.map(FS.canonical) {
            candidates += entries(dir).compactMap { tempEntry($0, cutoff: cutoff, now: now) }
        }
        candidates += clones().folders.compactMap { clone($0, now: now) }
        candidates += orphanedSimulatorFolders(commands: commands).compactMap { simulatorFolder($0, cutoff: cutoff, now: now) }
        return candidates.compactMap { c -> Action? in
            ScanProgress.folder(c.path)
            let named = c.path.hasPrefix("/private/") ? String(c.path.dropFirst("/private".count)) : c.path
            if commands.contains(where: { $0.contains(named) }) {
                skips.append(Skip(category: .temp, target: c.path, reason: "\(c.reason), but a running process names it"))
                return nil
            }
            return planPath(.temp, c.path, reason: c.reason, cfg: cfg, guards: guards, skips: &skips)
        }
    }

    static func entries(_ dir: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted().map { dir + "/" + $0 }
    }

    static func hours(_ from: Date, _ to: Date) -> Int { Int(to.timeIntervalSince(from) / 3600) }

    /// Folders and plain files only: sockets, pipes and links belong to something running or point elsewhere.
    static func isPlainEntry(_ path: String) -> Bool {
        guard let st = FS.lstatInfo(path) else { return false }
        let type = st.st_mode & S_IFMT
        return type == S_IFDIR || type == S_IFREG
    }

    static func tempEntry(_ path: String, cutoff: Date, now: Date) -> (path: String, reason: String)? {
        let name = (path as NSString).lastPathComponent
        guard !name.hasPrefix("com.apple."), name != ".DS_Store", isPlainEntry(path),
              ![".lock", ".pid", ".sock"].contains(where: name.hasSuffix),
              let used = FS.lastUsed(path, newerThan: cutoff), used <= cutoff else { return nil }
        let leftover = leftoverPrefixes.contains(where: name.hasPrefix)
        guard FS.allocatedSize(path) >= (leftover ? leftoverMinBytes : otherMinBytes) else { return nil }
        return (path, "left in the temp folder, untouched for \(hours(used, now)) hours")
    }

    /// `X/<app id>.code_sign_clone/code_sign_clone.*`, and the folders holding them.
    static func clones() -> (parents: [String], folders: [String]) {
        guard let dir = cloneDir.map(FS.canonical) else { return ([], []) }
        let parents = entries(dir).filter { $0.hasSuffix(".code_sign_clone") && FS.isDirectory($0) }
        let folders = parents.flatMap(entries).filter { ($0 as NSString).lastPathComponent.hasPrefix("code_sign_clone.") }
        return (parents, folders)
    }

    static func clone(_ path: String, now: Date) -> (path: String, reason: String)? {
        guard FS.isDirectory(path), let st = FS.lstatInfo(path), now.timeIntervalSince(FS.mtime(st)) >= cloneMinAge else { return nil }
        let app = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
            .replacingOccurrences(of: ".code_sign_clone", with: "")
        return (path, "copy of \(app) its browser left when it quit, \(hours(FS.mtime(st), now)) hours old; "
                + "it shares space with the app, so it frees at most this much")
    }

    /// Simulator temp folders whose device is in no device set and named by no running process.
    static func orphanedSimulatorFolders(commands: [String]) -> [String] {
        let known = Set(deviceSets.flatMap { (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? [] })
        return entries(FS.canonical(simulatorTempDir)).filter { path in
            let name = (path as NSString).lastPathComponent
            guard name.hasPrefix(simDevicePrefix) else { return false }
            let udid = String(name.dropFirst(simDevicePrefix.count))
            return !known.contains(udid) && !commands.contains { $0.contains(udid) }
        }
    }

    static func simulatorFolder(_ path: String, cutoff: Date, now: Date) -> (path: String, reason: String)? {
        guard FS.isDirectory(path), let used = FS.lastUsed(path, newerThan: cutoff), used <= cutoff else { return nil }
        return (path, "temp folder of a simulator that no longer exists, untouched for \(hours(used, now)) hours")
    }
}
