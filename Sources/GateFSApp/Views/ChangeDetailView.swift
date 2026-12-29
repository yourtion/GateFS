import SwiftUI
import GateFSContracts
import GateFSCore
import GateFSEngine

/// Detail of one change: header, changed file list and the line-level diff of the selected file.
struct ChangeDetailView: View {
    let changeID: UUID
    @Environment(AppModel.self) private var model
    @Environment(\.isSnapshotRendering) private var isSnapshot
    @State private var selectedFile: String?

    private var summary: ChangeSummary? {
        if let detail = model.detail, detail.detail.summary.id == changeID {
            return detail.detail.summary
        }
        return model.pendingSummary(for: changeID)
    }

    private var files: [FileTextDiff] {
        guard let detail = model.detail, detail.detail.summary.id == changeID else { return [] }
        return detail.files
    }

    private var activeFile: FileTextDiff? {
        files.first { $0.relativePath == selectedFile } ?? files.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let summary {
                header(summary)
            }
            Divider()
            if files.isEmpty {
                ContentUnavailableView {
                    Label("No file details", systemImage: "doc.text")
                } description: {
                    Text("Select a change to load its files.")
                }
                Spacer()
            } else {
                if isSnapshot {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(files, id: \.relativePath) { file in
                            fileRow(file)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    file.relativePath == activeFile?.relativePath
                                        ? Color.accentColor.opacity(0.12)
                                        : Color.clear
                                )
                            Divider()
                        }
                    }
                } else {
                    List(selection: $selectedFile) {
                        ForEach(files, id: \.relativePath) { file in
                            fileRow(file)
                                .tag(file.relativePath)
                        }
                    }
                    .frame(height: 150)
                }
                Divider()
                fileDetail
            }
            if let summary {
                Divider()
                HStack {
                    Button("Keep this version") {
                        Task { await model.accept(changeID) }
                    }
                    .disabled(summary.state != .pending)
                    Button("Restore whole group") {
                        Task { await model.revert(changeID) }
                    }
                    if summary.state == .conflict {
                        Button("Re-check") {
                            Task { await model.recheck(changeID) }
                        }
                    }
                    Spacer()
                }
                .padding(.horizontal, 12)
            }
        }
        .padding(12)
        .task(id: changeID) {
            await model.select(changeID)
        }
    }

    private func header(_ summary: ChangeSummary) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(summary.unit.isEmpty ? "(whole target)" : summary.unit)
                .font(.headline)
            HStack(spacing: 10) {
                Text(summary.state.rawValue)
                Text("generation \(summary.generation)")
                Text("first seen \(summary.firstSeen.formatted(.dateTime.hour().minute().second()))")
                if let deadline = summary.deadline {
                    Text("deadline \(deadline.formatted(.dateTime.hour().minute().second()))")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if summary.state == .conflict, let reason = summary.reason {
                Text("Reason: \(reason)")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    private func fileRow(_ file: FileTextDiff) -> some View {
        HStack {
            Text(file.relativePath)
                .font(.caption.monospaced())
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Text(sizeText(for: file))
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
            if let marker = execMarker(for: file) {
                Text(marker).font(.caption2).foregroundStyle(.secondary)
            }
            Text(file.isDirectory ? "dir" : file.kind.rawValue)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    /// `old → new`, collapsed to one value when unchanged; missing sizes render as an en dash.
    private func sizeText(for file: FileTextDiff) -> String {
        let old = file.oldSize.map(String.init)
        let new = file.newSize.map(String.init)
        if let old, let new, old == new { return old }
        if old == nil, new == nil { return "–" }
        return "\(old ?? "–") → \(new ?? "–")"
    }

    /// `exec +` when the executable bit was added, `exec −` when it was removed.
    private func execMarker(for file: FileTextDiff) -> String? {
        let old = file.oldExecutable ?? false
        let new = file.newExecutable ?? false
        guard old != new else { return nil }
        return new ? "exec +" : "exec −"
    }

    @ViewBuilder
    private var fileDetail: some View {
        let file = activeFile
        if let file {
            VStack(alignment: .leading, spacing: 4) {
                Text(file.relativePath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                if file.isDirectory {
                    Text("Directory").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                } else if file.busy {
                    Text("This file is still changing; the diff will refresh.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Spacer()
                } else if file.isBinary {
                    Text("Binary file · \(file.oldSize.map(String.init) ?? "—") → \(file.newSize.map(String.init) ?? "—") bytes")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                } else if let diff = file.diff {
                    if isSnapshot {
                        // ImageRenderer does not lay out ScrollView contents.
                        VStack(alignment: .leading, spacing: 1) {
                            ForEach(Array(diff.lines.enumerated()), id: \.offset) { _, line in
                                diffLine(line)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Spacer(minLength: 0)
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 1) {
                                ForEach(Array(diff.lines.enumerated()), id: \.offset) { _, line in
                                    diffLine(line)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                } else {
                    Text("No text diff available.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
        }
    }

    private func diffLine(_ line: TextDiffLine) -> some View {
        let old = line.oldLineNumber.map(String.init) ?? ""
        let new = line.newLineNumber.map(String.init) ?? ""
        let prefix: String
        let color: Color
        switch line.kind {
        case .removed:
            prefix = "−"
            color = .red
        case .added:
            prefix = "+"
            color = .green
        case .context:
            prefix = ""
            color = .primary
        }
        return Text("\(old) \(new) \(prefix) \(line.text)")
            .font(.caption.monospaced())
            .foregroundStyle(color)
            .textSelection(.enabled)
    }
}
