import AppKit
import JanitorCore
import SwiftUI

/// Everything runs keep, grouped by what keeps it, replacing the overview until Back (or Escape).
struct KeptView: View {
    @EnvironmentObject private var store: Store

    var body: some View {
        let groups = store.skipGroups
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Button { store.showingKept = false } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left").font(.system(size: TextSize.label, weight: .semibold))
                        Text("All categories")
                    }
                }
                .buttonStyle(SoftButtonStyle())
                .keyboardShortcut(.cancelAction)
                .help("Back (Esc)")
                .pointingCursor()
                HStack(alignment: .center, spacing: 12) {
                    IconTile(symbol: "lock", size: 40)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Kept").font(.system(size: TextSize.heading, weight: .semibold))
                        Text("\(Format.bytes(store.keptBytes)) in \(store.keptCount) \(store.keptCount == 1 ? "item" : "items")")
                            .font(.system(size: TextSize.body))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                Text("Cleans leave these alone. Each group says what would let the next clean remove them.")
                    .font(.system(size: TextSize.label))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(groups) { KeptGroup(group: $0) }
                }
            }
            .frame(height: min(Metrics.listHeight, groups.reduce(0) { $0 + CGFloat($1.skips.count) * 70 + 72 }))
        }
        .padding(Metrics.inset)
    }
}

private struct KeptGroup: View {
    @EnvironmentObject private var store: Store
    let group: SkipGroup

    var body: some View {
        SectionHeader(title: "\(group.title) (\(group.count)), \(Format.bytes(group.bytes))", action: action)
        Card(rowInset: 12) {
            ForEach(group.skips.map(store.item)) { ItemRow(item: $0) }
        }
        Footnote(text: advice)
    }

    private var advice: String {
        switch group.cause {
        case .pinned: return "You pinned these. They stay until you unpin them."
        case .inUse: return "An app or terminal has these open. Quit it, and the next clean removes them."
        case .liveThread: return "A live T3 thread works here. Archive the thread once it is done."
        case .launchAgent: return "A LaunchAgent points here. Remove the LaunchAgent if you no longer use it."
        case .linked: return "Another checkout links into these. Remove or reinstall that checkout first."
        case .needsLook: return "Unsaved git work or a mounted volume keeps these. Check them in Finder."
        }
    }

    private var action: (title: String, run: () -> Void)? {
        switch group.cause {
        case .inUse:
            return ("Open Activity Monitor", {
                NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
            })
        case .launchAgent:
            return ("Show LaunchAgents", { store.reveal(Paths.home.appendingPathComponent("Library/LaunchAgents").path) })
        default:
            return nil
        }
    }
}
