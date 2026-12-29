import SwiftUI
import AppKit
import GateFSContracts
import GateFSLocal

/// Five-step add-rule flow: preflight, review, confirm, baseline, verified.
struct AddRuleWizard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.isSnapshotRendering) private var isSnapshot

    @State private var step: Int
    @State private var path: String
    @State private var kind: TargetKind
    @State private var policyChoice: String
    @State private var delaySeconds: Int
    @State private var checkError: String?
    @State private var checkSummary: String?
    @State private var preflight: PreflightResult?
    @State private var resultMessage: String?
    @State private var resultFailed: Bool

    init(
        initialStep: Int = 1,
        initialPath: String = "",
        initialKind: TargetKind = .skillsRoot,
        initialPolicy: String = "auto-revert",
        initialDelay: Int = 30,
        initialCheckError: String? = nil,
        initialCheckSummary: String? = nil
    ) {
        _step = State(initialValue: initialStep)
        _path = State(initialValue: initialPath)
        _kind = State(initialValue: initialKind)
        _policyChoice = State(initialValue: initialPolicy)
        _delaySeconds = State(initialValue: initialDelay)
        _checkError = State(initialValue: initialCheckError)
        _checkSummary = State(initialValue: initialCheckSummary)
        _preflight = State(initialValue: nil)
        _resultMessage = State(initialValue: nil)
        _resultFailed = State(initialValue: false)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 8) {
                Text("Step \(step) of 5 · \(stepName)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if isSnapshot {
                    Text(stepTitle)
                        .font(.headline)
                }
                Group {
                    switch step {
                    case 1:
                        stepPreflight
                    case 2:
                        stepReview
                    case 3:
                        stepConfirm
                    case 4:
                        stepBaseline
                    default:
                        stepVerified
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .navigationTitle(stepTitle)
        }
    }

    // MARK: - Steps

    private var stepPreflight: some View {
        VStack(alignment: .leading, spacing: 12) {
            if isSnapshot {
                // ImageRenderer draws TextField as a placeholder glyph.
                Text(path.isEmpty ? "~/.agents/skills" : path)
                    .foregroundStyle(path.isEmpty ? .secondary : .primary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(Color.gray.opacity(0.4), lineWidth: 1)
                    )
            } else {
                TextField("Path", text: $path, prompt: Text("~/.agents/skills"))
            }
            if !isSnapshot {
                HStack {
                    Button("Browse…") { browse() }
                    Spacer()
                }
            }
            Picker("Kind", selection: $kind) {
                Text("Skills root").tag(TargetKind.skillsRoot)
                Text("Directory").tag(TargetKind.directory)
                Text("File").tag(TargetKind.file)
            }
            Picker("Policy", selection: $policyChoice) {
                Text("Auto-revert").tag("auto-revert")
                Text("Manual").tag("manual")
                Text("Monitor").tag("monitor")
                Text("Block").tag("block")
            }
            if policyChoice == "auto-revert" {
                if isSnapshot {
                    HStack {
                        Text("Restore after \(delaySeconds) s")
                        Spacer()
                        Text("− / +")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Stepper(value: $delaySeconds, in: 5...600) {
                        Text("Restore after \(delaySeconds) s")
                    }
                }
            }
            Button("Check") { check() }
            if let checkError {
                Text(checkError)
                    .font(.callout)
                    .foregroundStyle(.red)
            }
            if let checkSummary {
                Text(checkSummary)
                    .font(.callout)
            }
            if preflight != nil || checkSummary != nil {
                Button("Continue") { step = 2 }
            }
            Spacer()
        }
    }

    private var stepReview: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Path: \(displayPath)")
            Text("Kind: \(kindName)")
            Text("Policy: \(policyDescription)")
            if let checkSummary {
                Text(checkSummary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("Back") { step = 1 }
                Button("Continue") { step = 3 }
            }
            Spacer()
        }
    }

    private var stepConfirm: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Path: \(displayPath)")
            Text("Kind: \(kindName)")
            Text("Policy: \(policyDescription)")
            Text("GateFS keeps a copy of the files it protects. Configuration files may contain credentials; the copy stays in your own user account.")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack {
                Button("Back") { step = 2 }
                Button("Confirm") { confirm() }
            }
            Spacer()
        }
    }

    private var stepBaseline: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Baseline…")
                .font(.headline)
            ProgressView()
            Text("Saving the baseline and verifying the target has not changed.")
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer()
        }
    }

    private var stepVerified: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(resultFailed ? "Not protected" : "Protected")
                .font(.headline)
                .foregroundStyle(resultFailed ? .red : .green)
            if resultFailed, let resultMessage {
                Text(resultMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
            }
            Button("Done") { dismiss() }
            Spacer()
        }
    }

    // MARK: - Actions

    private func browse() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        path = url.path
    }

    private func check() {
        checkError = nil
        checkSummary = nil
        preflight = nil
        let stateDirectory = model.service?.stateDirectory ?? AppService.defaultStateDirectory()
        // Resolve symlinked ancestors (for example /tmp -> /private/tmp) the way Preflight expects, so a
        // path typed with a symlinked component registers under its real path instead of being rejected.
        let expanded = (path as NSString).expandingTildeInPath
        let resolved = PathInspector.realPath(expanded) ?? expanded
        path = resolved
        do {
            let result = try Preflight.inspect(path: resolved, kind: kind, stateDirectory: stateDirectory)
            preflight = result
            checkSummary = summaryText(for: result)
        } catch {
            checkError = AppModel.describe(error)
        }
    }

    private func confirm() {
        let policy = selectedPolicy
        let enteredPath = path
        let enteredKind = kind
        resultFailed = false
        resultMessage = nil
        step = 4
        Task {
            await model.addRule(path: enteredPath, kind: enteredKind, policy: policy)
            if let error = model.errorMessage {
                resultFailed = true
                resultMessage = error.contains("target changed during registration")
                    ? "The target changed while the baseline was taken; nothing was saved. Check it again."
                    : error
            } else {
                resultFailed = false
                resultMessage = "Protected"
            }
            step = 5
        }
    }

    private func summaryText(for result: PreflightResult) -> String {
        let units: String
        if kind == .skillsRoot {
            let count = (try? Scanner().children(of: result.canonicalPath).count) ?? 0
            units = "\(count) unit\(count == 1 ? "" : "s") (top-level children)"
        } else {
            units = "1 unit"
        }
        return "\(kindName): \(result.canonicalPath) · \(units)"
    }

    // MARK: - Derived

    private var displayPath: String {
        preflight?.canonicalPath ?? (path as NSString).expandingTildeInPath
    }

    private var kindName: String {
        switch kind {
        case .skillsRoot:
            return "Skills root"
        case .directory:
            return "Directory"
        case .file:
            return "File"
        }
    }

    private var policyDescription: String {
        switch policyChoice {
        case "auto-revert":
            return "Auto-revert after \(delaySeconds) s"
        case "manual":
            return "Manual"
        case "monitor":
            return "Monitor only"
        case "block":
            return "Block writes"
        default:
            return policyChoice
        }
    }

    private var selectedPolicy: Policy {
        switch policyChoice {
        case "auto-revert":
            return .autoRevert(seconds: delaySeconds)
        case "manual":
            return .manual
        case "monitor":
            return .monitor
        case "block":
            return .block
        default:
            return .manual
        }
    }

    private func stepName(at index: Int) -> String {
        switch index {
        case 1:
            return "Preflight"
        case 2:
            return "Review"
        case 3:
            return "Confirm"
        case 4:
            return "Baseline"
        default:
            return "Verified"
        }
    }

    private var stepName: String {
        stepName(at: step)
    }

    private var stepTitle: String {
        stepName
    }
}
