import SwiftUI
import GateFSContracts

/// Pending changes: one row per unit with counts and countdown; Keep / Restore act on the selected row.
struct ChangesListView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.isSnapshotRendering) private var isSnapshot
    @State private var selection: UUID?

    private var changes: [ChangeSummary] { model.snapshot?.pending ?? [] }
    private var selectedChange: ChangeSummary? { changes.first { $0.id == selection } }

    var body: some View {
        Group {
            if isSnapshot {
                snapshotBody
            } else {
                listBody
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button("Keep") {
                    guard let selection else { return }
                    Task { await model.accept(selection) }
                }
                .disabled(selectedChange?.state != .pending)
                Button("Restore") {
                    guard let selection else { return }
                    Task { await model.revert(selection) }
                }
                .disabled(selection == nil)
            }
        }
    }

    private var listBody: some View {
        VStack(spacing: 0) {
            if changes.isEmpty {
                ContentUnavailableView {
                    Label("No pending changes", systemImage: "checkmark.shield")
                } description: {
                    Text("Changes show up here when a protected path is modified.")
                }
            } else {
                List(selection: $selection) {
                    ForEach(changes, id: \.id) { change in
                        NavigationLink(value: change.id) {
                            ChangeRow(
                                change: change,
                                title: title(for: change),
                                now: model.now
                            )
                        }
                    }
                }
            }
        }
    }

    /// `ImageRenderer` draws `List` and toolbar items as placeholders, so snapshots use flat rows and buttons.
    private var snapshotBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            if changes.isEmpty {
                Text("No pending changes")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(16)
                Spacer()
            } else {
                ForEach(Array(changes.enumerated()), id: \.element.id) { index, change in
                    ChangeRow(change: change, title: title(for: change), now: model.now)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                    if index < changes.count - 1 {
                        Divider()
                    }
                }
                Spacer()
                Divider()
                HStack {
                    Button("Keep") {}
                        .disabled(true)
                    Button("Restore") {}
                        .disabled(true)
                    Spacer()
                }
                .padding(10)
            }
        }
    }

    private func title(for change: ChangeSummary) -> String {
        if !change.unit.isEmpty {
            return change.unit
        }
        if let path = model.rule(for: change.id)?.path {
            return (path as NSString).lastPathComponent
        }
        return "configuration"
    }
}

/// Summary line of a pending change.
private struct ChangeRow: View {
    let change: ChangeSummary
    let title: String
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title)
                    .lineLimit(1)
                Spacer()
                Text(countdown)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Text(change.mode)
                Text("+\(change.added) ~\(change.modified) -\(change.removed)")
                if change.state == .conflict {
                    Text("conflict").foregroundStyle(.red)
                }
                if let reason = change.reason {
                    Text(reason)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    private var countdown: String {
        guard let deadline = change.deadline else {
            return change.mode == "manual" ? "waiting" : "—"
        }
        let remaining = Int(deadline.timeIntervalSince(now))
        return remaining <= 0 ? "due" : "\(remaining) s"
    }
}
