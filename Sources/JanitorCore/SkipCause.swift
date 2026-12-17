import Foundation

/// Why a run kept something it would otherwise remove, and what the user can do about it.
public enum SkipCause: String, Codable, CaseIterable, Sendable {
    case pinned, inUse, liveThread, launchAgent, linked, needsLook

    public init(_ skip: Skip) {
        let why = skip.reason.range(of: ", but ").map { String(skip.reason[$0.upperBound...]) } ?? skip.reason
        if skip.kept {
            self = .pinned
        } else if why.contains("T3 thread") {
            self = .liveThread
        } else if why.hasPrefix("in use") || why.hasSuffix(" is running") {
            self = .inUse
        } else if why.hasPrefix("referenced by LaunchAgent") {
            self = .launchAgent
        } else if why.hasSuffix(" links into it") {
            self = .linked
        } else {
            self = .needsLook
        }
    }

    public var title: String {
        switch self {
        case .pinned: return "Kept by you"
        case .inUse: return "Open in an app or terminal"
        case .liveThread: return "Used by a live T3 thread"
        case .launchAgent: return "Named by a LaunchAgent"
        case .linked: return "Another checkout links into it"
        case .needsLook: return "Needs a look"
        }
    }

    public var action: String {
        switch self {
        case .pinned: return "Unpin it to let cleans remove it."
        case .inUse: return "Quit the app or close the terminal that holds it; the next clean removes it."
        case .liveThread: return "Archive the thread in T3 once it is done."
        case .launchAgent: return "Remove the LaunchAgent if you no longer use it."
        case .linked: return "Remove or reinstall the checkout that links into it."
        case .needsLook: return "Check it with `janitor inspect <path>`; git work or a mounted volume keeps it."
        }
    }
}

public struct SkipGroup: Codable, Sendable, Identifiable {
    public var id: SkipCause { cause }
    public var cause: SkipCause
    public var title: String
    public var action: String
    public var count: Int
    public var bytes: Int64
    public var skips: [Skip]

    /// Groups by cause, largest first. An item inside another kept item adds no bytes,
    /// so the totals add up to what the disk would gain.
    public static func of(_ skips: [Skip]) -> [SkipGroup] {
        let outer = outermost(skips)
        return Dictionary(grouping: skips.indices, by: { SkipCause(skips[$0]) })
            .map { cause, indices in
                SkipGroup(cause: cause, title: cause.title, action: cause.action, count: indices.count,
                          bytes: indices.filter(outer.contains).reduce(0) { $0 + skips[$1].bytes },
                          skips: indices.map { skips[$0] })
            }
            .sorted { ($0.bytes, $1.cause.rawValue) > ($1.bytes, $0.cause.rawValue) }
    }

    /// The total of `of(skips)`.
    public static func keptBytes(_ skips: [Skip]) -> Int64 {
        outermost(skips).reduce(0) { $0 + skips[$1].bytes }
    }

    private static func outermost(_ skips: [Skip]) -> Set<Int> {
        let paths = Set(skips.map(\.target).filter { $0.hasPrefix("/") })
        func nested(_ target: String) -> Bool {
            var parent = (target as NSString).deletingLastPathComponent
            while parent.count > 1 {
                if paths.contains(parent) { return true }
                parent = (parent as NSString).deletingLastPathComponent
            }
            return false
        }
        var seen = Set<String>()
        return Set(skips.indices.filter { !nested(skips[$0].target) && seen.insert(skips[$0].id).inserted })
    }
}
