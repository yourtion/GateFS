import AppKit
import SwiftUI
import ServiceManagement
import GateFSContracts

/// Settings window: login item, state directory and lock release.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.isSnapshotRendering) private var isSnapshot
    @State private var launchAtLogin: Bool
    @State private var showingReleaseConfirm = false
    private let hasBundle: Bool

    init() {
        let hasBundle = Bundle.main.bundleIdentifier != nil
        self.hasBundle = hasBundle
        _launchAtLogin = State(initialValue: hasBundle && SMAppService.mainApp.status == .enabled)
    }

    var body: some View {
        Group {
            if isSnapshot {
                snapshotBody
            } else {
                formBody
            }
        }
    }

    private var formBody: some View {
        Form {
            Section {
                Toggle("Open at login", isOn: $launchAtLogin)
                    .disabled(!hasBundle)
                    .onChange(of: launchAtLogin) { _, enabled in
                        guard hasBundle else { return }
                        do {
                            if enabled {
                                try SMAppService.mainApp.register()
                            } else {
                                try SMAppService.mainApp.unregister()
                            }
                        } catch {
                            launchAtLogin = SMAppService.mainApp.status == .enabled
                        }
                    }
                if !hasBundle {
                    Text("Available in the packaged app")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                HStack {
                    Text(stateDirectory)
                        .font(.callout)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: stateDirectory)])
                    }
                }
            } header: {
                Text("State directory")
            }

            Section {
                LabeledContent("Version", value: "0.3.0")
            }

            Divider()

            Section {
                releaseButton
                if let error = model.errorMessage {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
                if let notice = model.notice {
                    Text(notice).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .padding(16)
        .frame(minWidth: 420, minHeight: 320, alignment: .topLeading)
    }

    /// `ImageRenderer` cannot draw `Form` or a `Toggle`, so snapshots lay out the same content flat.
    private var snapshotBody: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Open at login")
                Spacer()
                Capsule()
                    .fill(launchAtLogin ? Color.green : Color.gray.opacity(0.35))
                    .frame(width: 34, height: 20)
            }
            if !hasBundle {
                Text("Available in the packaged app")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text("State directory")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Text(stateDirectory)
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: stateDirectory)])
                    }
                }
            }
            Divider()
            HStack {
                Text("Version")
                Spacer()
                Text("0.3.0")
            }
            .font(.callout)
            Divider()
            releaseButton
            if let error = model.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            if let notice = model.notice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(16)
    }

    private var releaseButton: some View {
        Button("Release all locks set by GateFS") {
            showingReleaseConfirm = true
        }
        .alert("Release all locks set by GateFS?", isPresented: $showingReleaseConfirm) {
            Button("Release", role: .destructive) {
                Task { await model.releaseAllLocks() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes only the file flags GateFS added. Flags set by you or other tools stay in place.")
        }
    }

    private var stateDirectory: String {
        model.service?.stateDirectory ?? AppService.defaultStateDirectory()
    }
}
