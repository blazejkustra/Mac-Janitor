import Foundation

/// What the app does as free space runs out: a notification, and optionally a clean right away.
public enum LowDisk {
    public static let notifyGap: TimeInterval = 6 * 3600
    /// A clean the app starts waits this long after the last run, so a disk nothing can
    /// help does not get a full run every minute.
    public static let cleanGap: TimeInterval = 30 * 60

    public static func shouldNotify(freeBytes: Int64, cfg: Config, lastNotified: Date?, now: Date = Date()) -> Bool {
        guard cfg.notifyBelowGB > 0, below(freeBytes, cfg.notifyBelowGB) else { return false }
        return lastNotified.map { now.timeIntervalSince($0) >= notifyGap } ?? true
    }

    public static func shouldClean(freeBytes: Int64, cfg: Config, lastRunStart: Date?, now: Date = Date()) -> Bool {
        guard cfg.cleanWhenLowDisk, !cfg.paused, below(freeBytes, cfg.lowDiskGB) else { return false }
        return lastRunStart.map { now.timeIntervalSince($0) >= cleanGap } ?? true
    }

    /// `canFree` is nil before the first scan.
    public static func message(freeBytes: Int64, canFree: Int64?, keptBytes: Int64) -> (title: String, body: String) {
        let title = "Only \(size(freeBytes)) free"
        switch canFree {
        case let bytes? where bytes > 0:
            return (title, "Mac Janitor can free \(size(bytes)). Open it to clean.")
        case .some where keptBytes > 0:
            return (title, "Nothing is ready to remove. \(size(keptBytes)) is kept; open Mac Janitor to see what holds it.")
        default:
            return (title, "Open Mac Janitor to see what takes up space.")
        }
    }

    private static func below(_ freeBytes: Int64, _ gb: Double) -> Bool {
        freeBytes > 0 && Double(freeBytes) < gb * 1e9
    }

    private static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
