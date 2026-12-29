import AppKit
import SwiftUI
import GateFSContracts
import GateFSCore
import GateFSEngine
import GateFSLocal

enum SnapshotError: Error, CustomStringConvertible {
    case renderFailed(String)
    case encodeFailed(String)

    var description: String {
        switch self {
        case .renderFailed(let name):
            return "render failed for \(name)"
        case .encodeFailed(let name):
            return "PNG encoding failed for \(name)"
        }
    }
}

/// Static engine data for `--snapshot` renders; no engine, no state directory.
enum SampleData {
    private static let autoRuleID = UUID()
    private static let manualRuleID = UUID()
    private static let blockRuleID = UUID()
    private static let autoChangeID = UUID()
    private static let conflictChangeID = UUID()
    private static let revertedChangeID = UUID()

    static let snapshot: EngineSnapshot = {
        let now = Date()
        let autoRule = RuleStatus(
            ruleID: autoRuleID,
            path: "/Users/example/.agents/skills",
            kind: .skillsRoot,
            mode: "auto-revert",
            health: .running,
            unitCount: 4,
            pendingCount: 1,
            lastReconcileAt: now.addingTimeInterval(-5),
            reasons: []
        )
        let manualRule = RuleStatus(
            ruleID: manualRuleID,
            path: "/Users/example/.claude/settings.json",
            kind: .file,
            mode: "manual",
            health: .running,
            unitCount: 1,
            pendingCount: 1,
            lastReconcileAt: now.addingTimeInterval(-45),
            reasons: []
        )
        let blockRule = RuleStatus(
            ruleID: blockRuleID,
            path: "/Users/example/.codex/hooks.json",
            kind: .file,
            mode: "block",
            health: .degraded,
            unitCount: 1,
            pendingCount: 0,
            lastReconcileAt: now.addingTimeInterval(-600),
            reasons: Array(LockManager.knownLimitations.prefix(3))
        )
        let autoChange = ChangeSummary(
            id: autoChangeID,
            ruleID: autoRuleID,
            unit: "frontend-design",
            mode: "auto-revert",
            state: .pending,
            generation: 3,
            added: 1,
            modified: 2,
            removed: 0,
            deadline: now.addingTimeInterval(26),
            firstSeen: now.addingTimeInterval(-4),
            candidateDigest: String(repeating: "a", count: 64)
        )
        let conflictChange = ChangeSummary(
            id: conflictChangeID,
            ruleID: manualRuleID,
            unit: "",
            mode: "manual",
            state: .conflict,
            generation: 5,
            added: 1,
            modified: 1,
            removed: 0,
            deadline: nil,
            firstSeen: now.addingTimeInterval(-300),
            reason: "candidate changed at the deadline; re-check to decide",
            candidateDigest: String(repeating: "b", count: 64)
        )
        let revertedChange = ChangeSummary(
            id: revertedChangeID,
            ruleID: autoRuleID,
            unit: "old-skill",
            mode: "auto-revert",
            state: .reverted,
            generation: 1,
            added: 0,
            modified: 1,
            removed: 0,
            deadline: nil,
            firstSeen: now.addingTimeInterval(-3600),
            reason: "deadline",
            candidateDigest: String(repeating: "c", count: 64)
        )
        let status = ServiceStatus(
            state: "running",
            rules: [autoRule, manualRule, blockRule],
            pendingCount: 2
        )
        return EngineSnapshot(
            status: status,
            pending: [autoChange, conflictChange],
            recent: [revertedChange],
            generatedAt: now
        )
    }()

    static let textDiff: ChangeTextDiff = {
        let summary = snapshot.pending[0]
        let modifiedLines = [
            TextDiffLine(kind: .context, text: "# Frontend Design", oldLineNumber: 1, newLineNumber: 1),
            TextDiffLine(kind: .context, text: "", oldLineNumber: 2, newLineNumber: 2),
            TextDiffLine(
                kind: .context,
                text: "Use this skill for UI work.",
                oldLineNumber: 3,
                newLineNumber: 3
            ),
            TextDiffLine(
                kind: .removed,
                text: "Run `npm install` before editing.",
                oldLineNumber: 4,
                newLineNumber: nil
            ),
            TextDiffLine(
                kind: .added,
                text: "\"api_key\": \"••••••••\"",
                oldLineNumber: nil,
                newLineNumber: 4
            ),
        ]
        let addedLines = [
            TextDiffLine(kind: .added, text: "#!/bin/sh", oldLineNumber: nil, newLineNumber: 1),
            TextDiffLine(kind: .added, text: "set -e", oldLineNumber: nil, newLineNumber: 2),
            TextDiffLine(kind: .added, text: "echo build", oldLineNumber: nil, newLineNumber: 3),
        ]
        let files = [
            FileTextDiff(
                relativePath: "SKILL.md",
                kind: .modified,
                isDirectory: false,
                isBinary: false,
                oldSize: 96,
                newSize: 118,
                oldExecutable: false,
                newExecutable: false,
                diff: TextDiff(lines: modifiedLines),
                busy: false
            ),
            FileTextDiff(
                relativePath: "scripts/build.sh",
                kind: .added,
                isDirectory: false,
                isBinary: false,
                oldSize: nil,
                newSize: 32,
                oldExecutable: nil,
                newExecutable: true,
                diff: TextDiff(lines: addedLines),
                busy: false
            ),
            FileTextDiff(
                relativePath: "assets/logo.png",
                kind: .modified,
                isDirectory: false,
                isBinary: true,
                oldSize: 2048,
                newSize: 2356,
                oldExecutable: false,
                newExecutable: false,
                diff: nil,
                busy: false
            ),
        ]
        let detail = ChangeDetail(
            summary: summary,
            changes: [
                FileChange(relativePath: "SKILL.md", kind: .modified),
                FileChange(relativePath: "scripts/build.sh", kind: .added),
                FileChange(relativePath: "assets/logo.png", kind: .modified),
            ],
            unitPath: "/Users/example/.agents/skills/frontend-design"
        )
        return ChangeTextDiff(detail: detail, files: files)
    }()
}

/// Renders the app's screens to fixed-size PNGs without showing any window.
@MainActor
enum SnapshotRenderer {
    private static let width: CGFloat = 520
    private static let height: CGFloat = 640

    static func renderAll(to directory: String) throws -> [String] {
        let directoryURL = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        let model = AppModel.shared
        let sample = SampleData.snapshot
        model.loadSample(sample, detail: SampleData.textDiff)
        let detailID = SampleData.textDiff.detail.summary.id

        let wizardSamplePath = "/Users/example/.agents/skills"

        var paths: [String] = []
        paths.append(
            try render(
                RootView(snapshotTab: 0).environment(model),
                name: "01-protection.png",
                directory: directoryURL
            )
        )
        paths.append(
            try render(
                NavigationStack {
                    ChangesListView()
                        .navigationDestination(for: UUID.self) { changeID in
                            ChangeDetailView(changeID: changeID)
                        }
                }
                .environment(model),
                name: "02-changes.png",
                directory: directoryURL
            )
        )
        paths.append(
            try render(
                ChangeDetailView(changeID: detailID).environment(model),
                name: "03-change-detail.png",
                directory: directoryURL
            )
        )
        paths.append(
            try render(
                AddRuleWizard(
                    initialStep: 1,
                    initialPath: wizardSamplePath,
                    initialKind: .skillsRoot,
                    initialPolicy: "auto-revert",
                    initialDelay: 30,
                    initialCheckSummary: "Skills root: \(wizardSamplePath) · 4 units (top-level children)"
                )
                .environment(model),
                name: "04-wizard-check.png",
                directory: directoryURL
            )
        )
        paths.append(
            try render(
                AddRuleWizard(
                    initialStep: 3,
                    initialPath: wizardSamplePath,
                    initialKind: .skillsRoot,
                    initialPolicy: "auto-revert",
                    initialDelay: 30
                )
                .environment(model),
                name: "05-wizard-confirm.png",
                directory: directoryURL
            )
        )
        paths.append(
            try render(
                SettingsView().environment(model),
                name: "06-settings.png",
                directory: directoryURL
            )
        )
        paths.append(
            try render(
                AddRuleWizard(
                    initialStep: 5,
                    initialPath: wizardSamplePath,
                    initialKind: .skillsRoot,
                    initialPolicy: "auto-revert",
                    initialDelay: 30
                )
                .environment(model),
                name: "07-wizard-verified.png",
                directory: directoryURL
            )
        )
        return paths
    }

    private static func render<V: View>(_ view: V, name: String, directory: URL) throws -> String {
        let content = view
            .environment(\.isSnapshotRendering, true)
            .frame(width: width, height: height)
            .background(Color(nsColor: .windowBackgroundColor))
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        renderer.proposedSize = ProposedViewSize(width: width, height: height)
        guard let cgImage = renderer.cgImage else {
            throw SnapshotError.renderFailed(name)
        }
        let bitmap = NSBitmapImageRep(cgImage: cgImage)
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            throw SnapshotError.encodeFailed(name)
        }
        let url = directory.appending(path: name)
        try data.write(to: url)
        return url.path
    }
}
