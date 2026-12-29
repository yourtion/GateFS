import SwiftUI
import GateFSContracts

/// Protected paths: status per rule, policy editing and rule actions.
struct ProtectionListView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.isSnapshotRendering) private var isSnapshot
    @State private var selectedRuleID: UUID?
    @State private var showingAdd = false
    @State private var policyChoice = "manual"
    @State private var delaySeconds = 30

    private var rules: [RuleStatus] { model.snapshot?.status.rules ?? [] }
    private var selectedRule: RuleStatus? { rules.first { $0.ruleID == selectedRuleID } }

    var body: some View {
        Group {
            if isSnapshot {
                snapshotBody
            } else {
                listBody
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Add…") { showingAdd = true }
            }
        }
        .sheet(isPresented: $showingAdd) {
            AddRuleWizard()
        }
        .onChange(of: selectedRuleID) { _, id in
            guard let rule = rules.first(where: { $0.ruleID == id }), rule.mode != "block" else { return }
            policyChoice = rule.mode
            delaySeconds = rule.revertDelay ?? 30
        }
    }

    private var listBody: some View {
        VStack(spacing: 0) {
            if rules.isEmpty {
                ContentUnavailableView {
                    Label("No protected paths", systemImage: "shield")
                } description: {
                    Text("Add a path to start protecting it.")
                }
            } else {
                List(selection: $selectedRuleID) {
                    ForEach(rules, id: \.ruleID) { rule in
                        RuleRow(rule: rule)
                            .tag(rule.ruleID)
                            .contextMenu {
                                Button("Remove") {
                                    Task { await model.removeRule(ruleID: rule.ruleID) }
                                }
                                .disabled(rule.pendingCount > 0)
                                .help("Decide its changes first")
                                if rule.health == .degraded {
                                    Button("Repair") {
                                        Task { await model.repair(ruleID: rule.ruleID) }
                                    }
                                }
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    Task { await model.removeRule(ruleID: rule.ruleID) }
                                } label: {
                                    Label("Remove", systemImage: "trash")
                                }
                                .disabled(rule.pendingCount > 0)
                                if rule.health == .degraded {
                                    Button {
                                        Task { await model.repair(ruleID: rule.ruleID) }
                                    } label: {
                                        Label("Repair", systemImage: "wrench")
                                    }
                                }
                            }
                    }
                }
            }
            if let rule = selectedRule {
                policyEditor(for: rule)
            }
        }
    }

    /// `ImageRenderer` draws `List` as a placeholder, so snapshots use a flat stack of the same rows.
    private var snapshotBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Spacer()
                Button("Add…") { showingAdd = true }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            Divider()
            if rules.isEmpty {
                Text("No protected paths")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(16)
                Spacer()
            } else {
                ForEach(Array(rules.enumerated()), id: \.element.ruleID) { index, rule in
                    RuleRow(rule: rule)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                    if index < rules.count - 1 {
                        Divider()
                    }
                }
                Spacer()
                if let rule = selectedRule {
                    policyEditor(for: rule)
                }
            }
        }
    }

    @ViewBuilder
    private func policyEditor(for rule: RuleStatus) -> some View {
        Divider()
        VStack(alignment: .leading, spacing: 6) {
            if rule.mode == "block" {
                Text("Block rules cannot switch policy; remove and re-add the rule.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                HStack {
                    Picker("Policy", selection: $policyChoice) {
                        Text("Auto-revert").tag("auto-revert")
                        Text("Manual").tag("manual")
                        Text("Monitor").tag("monitor")
                    }
                    if policyChoice == "auto-revert" {
                        Stepper(value: $delaySeconds, in: 5...600) {
                            Text("\(delaySeconds) s")
                        }
                    }
                    Spacer()
                    Button("Apply") {
                        let policy: Policy
                        switch policyChoice {
                        case "auto-revert":
                            policy = .autoRevert(seconds: delaySeconds)
                        case "monitor":
                            policy = .monitor
                        default:
                            policy = .manual
                        }
                        Task { await model.setPolicy(ruleID: rule.ruleID, policy: policy) }
                    }
                }
            }
        }
        .padding(10)
    }
}

/// One rule row: path, mode, health, pending count and last check time.
private struct RuleRow: View {
    let rule: RuleStatus
    @Environment(\.isSnapshotRendering) private var isSnapshot
    @State private var expanded: Bool

    init(rule: RuleStatus) {
        self.rule = rule
        _expanded = State(initialValue: rule.mode == "block" || rule.health == .degraded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text((rule.path as NSString).abbreviatingWithTildeInPath)
                .lineLimit(1)
                .truncationMode(.middle)
            HStack(spacing: 8) {
                Text(rule.mode)
                Text(rule.health.rawValue)
                    .foregroundStyle(healthColor)
                Text("pending \(rule.pendingCount)")
                Text("last check \(lastCheck)")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if !rule.reasons.isEmpty {
                if isSnapshot {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(rule.mode == "block" ? "Limitations" : "Reasons").font(.caption).foregroundStyle(.secondary)
                        ForEach(rule.reasons, id: \.self) { reason in
                            Text(reason)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    DisclosureGroup(rule.mode == "block" ? "Limitations" : "Reasons", isExpanded: $expanded) {
                        ForEach(rule.reasons, id: \.self) { reason in
                            Text(reason)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.caption)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var healthColor: Color {
        switch rule.health {
        case .running:
            return .green
        case .degraded:
            return .orange
        case .paused:
            return .yellow
        case .conflict:
            return .red
        case .initializing:
            return .gray
        }
    }

    private var lastCheck: String {
        guard let date = rule.lastReconcileAt else { return "never" }
        return date.formatted(.dateTime.hour().minute().second())
    }
}
