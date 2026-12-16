import Foundation

/// Stops stale processes holding a path, only ever at the user's word.
public enum HolderStop {
    public struct Outcome: Codable, Sendable {
        public var pid: Int
        public var process: String
        public var command: String?
        /// `stopped` (exited on SIGTERM), `killed` (needed SIGKILL), or why it was left alone.
        public var result: String
    }

    /// One entry per stale process holding `path` or something under it.
    public static func staleHolders(of path: String, guards: Guards) -> [Holder] {
        var seen = Set<Int>()
        return guards.holders(in: path).filter { $0.standing == .stale && $0.pid.map { seen.insert($0).inserted } == true }
    }

    static var currentCommand: (Int) -> String? = { pid in
        Guards.processes()?[pid]?.command
    }

    /// Sends SIGTERM to each holder that still runs the same command, then SIGKILL after `grace`.
    public static func stop(_ holders: [Holder], grace: TimeInterval = 10) -> [Outcome] {
        holders.compactMap { h -> Outcome? in
            guard let pid = h.pid else { return nil }
            var outcome = Outcome(pid: pid, process: h.process, command: h.command, result: "")
            guard pid > 1, pid != Int(getpid()), currentCommand(pid) == h.command else {
                outcome.result = "left alone: it exited or now runs something else"
                return outcome
            }
            kill(pid_t(pid), SIGTERM)
            if exited(pid, within: grace) {
                outcome.result = "stopped"
            } else {
                kill(pid_t(pid), SIGKILL)
                outcome.result = exited(pid, within: 5) ? "killed" : "still running after SIGKILL"
            }
            return outcome
        }
    }

    static func exited(_ pid: Int, within seconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            if kill(pid_t(pid), 0) != 0 && errno == ESRCH { return true }
            usleep(100_000)
        } while Date() < deadline
        return false
    }
}
