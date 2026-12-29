import AppKit
import SwiftUI
import Darwin
import GateFSContracts

private struct SnapshotRenderingKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// True only inside `SnapshotRenderer`; views swap AppKit-backed controls for flat equivalents that
    /// `ImageRenderer` can draw.
    var isSnapshotRendering: Bool {
        get { self[SnapshotRenderingKey.self] }
        set { self[SnapshotRenderingKey.self] = newValue }
    }
}

/// Menu bar entry point: a `MenuBarExtra` window with the two main tabs plus a Settings scene.
struct GateFSMenuApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra("GateFS", systemImage: "shield.lefthalf.filled") {
            RootView()
                .environment(AppModel.shared)
                .frame(width: 520, height: 640)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
                .environment(AppModel.shared)
        }
    }
}

/// Two tabs ("Protected" and "Changes"); Changes carries its own navigation stack to push a detail view.
struct RootView: View {
    @Environment(AppModel.self) private var model
    @State private var selectedTab = 0
    /// `ImageRenderer` cannot flatten the AppKit-backed TabView, so snapshots pick one tab statically.
    private let snapshotTab: Int?

    init(snapshotTab: Int? = nil) {
        self.snapshotTab = snapshotTab
    }

    var body: some View {
        VStack(spacing: 0) {
            if let error = model.errorMessage {
                banner(error, color: .red)
            } else if let notice = model.notice {
                banner(notice, color: .secondary)
            }
            if let snapshotTab {
                snapshotTabBar(selected: snapshotTab)
                tabContent(selected: snapshotTab)
            } else {
                TabView(selection: $selectedTab) {
                    ProtectionListView()
                        .tabItem { Label("Protected", systemImage: "shield") }
                        .tag(0)
                    NavigationStack {
                        ChangesListView()
                            .navigationDestination(for: UUID.self) { changeID in
                                ChangeDetailView(changeID: changeID)
                            }
                    }
                    .tabItem { Label("Changes", systemImage: "list.bullet") }
                    .tag(1)
                }
            }
        }
    }

    /// A flat stand-in for the AppKit tab bar, used only by `ImageRenderer` snapshots.
    private func snapshotTabBar(selected: Int) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                Label("Protected", systemImage: "shield")
                    .foregroundStyle(selected == 0 ? .primary : .secondary)
                Label("Changes", systemImage: "list.bullet")
                    .foregroundStyle(selected == 1 ? .primary : .secondary)
                Spacer()
            }
            .font(.callout)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.bar)
            Divider()
        }
    }

    @ViewBuilder
    private func tabContent(selected: Int) -> some View {
        if selected == 0 {
            ProtectionListView()
        } else {
            NavigationStack {
                ChangesListView()
                    .navigationDestination(for: UUID.self) { changeID in
                        ChangeDetailView(changeID: changeID)
                    }
            }
        }
    }

    private func banner(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(color)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.bar)
    }
}

/// AppKit lifecycle: starts the shared service on launch, guards quit with a warning when work is pending,
/// and removes the endpoint file on the way out.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Retained for the process lifetime; a deallocated signal source stops firing.
    private var signalSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        installSignalHandlers()
        Task { @MainActor in
            await AppModel.shared.start()
            await NotificationService.shared.requestAuthorization()
        }
    }

    /// SIGTERM/SIGINT (for example `kill`) take the same cleanup path as a normal quit, removing
    /// endpoint.json and stopping the IPC server so a later start does not find a stale endpoint.
    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            Darwin.signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated {
                    AppModel.shared.service?.shutdownForExit()
                }
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// PRD 4.1: warn before quitting while changes are pending or block rules are active.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let model = AppModel.shared
        let hasPending = !(model.snapshot?.pending.isEmpty ?? true)
        guard hasPending || model.hasBlockingRules else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Quit GateFS?"
        alert.informativeText = "Automatic restore and file watching pause while GateFS is not running. File flags set by block rules stay in place; start GateFS again to release them."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppModel.shared.service?.shutdownForExit()
    }
}
