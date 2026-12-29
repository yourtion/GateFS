import AppKit
import Foundation
import UserNotifications
import GateFSContracts

private let notificationCategoryIdentifier = "gatefs.change"
private let notificationActionView = "view"
private let notificationActionAccept = "accept"
private let notificationActionRevert = "revert"

/// Local notifications for newly opened changes; action identifiers map back to AppModel decisions.
@MainActor
final class NotificationService: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationService()

    /// A bundle identifier is required; the bare dev binary has none and UNUserNotificationCenter would trap.
    var isAvailable: Bool { Bundle.main.bundleIdentifier != nil }

    private override init() {
        super.init()
    }

    /// Requests alert and sound authorization; silence when unavailable or denied.
    func requestAuthorization() async {
        guard isAvailable else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound])
            if granted {
                registerCategories()
            }
        } catch {
            // Notifications stay off; the rest of the app works without them.
        }
    }

    /// Registers the three actions once: "view" (foreground), "accept", "revert" (background, destructive).
    func registerCategories() {
        guard isAvailable else { return }
        let view = UNNotificationAction(
            identifier: notificationActionView,
            title: "View Diff",
            options: [.foreground]
        )
        let accept = UNNotificationAction(
            identifier: notificationActionAccept,
            title: "Keep This Version",
            options: []
        )
        let revert = UNNotificationAction(
            identifier: notificationActionRevert,
            title: "Restore Original",
            options: [.destructive]
        )
        let category = UNNotificationCategory(
            identifier: notificationCategoryIdentifier,
            actions: [view, accept, revert],
            intentIdentifiers: [],
            options: []
        )
        UNUserNotificationCenter.current().setNotificationCategories([category])
    }

    /// PRD 2.2 wording. userInfo carries changeID and generation so an action can be checked against the current revision.
    func notifyOpened(_ change: ChangeSummary, rule: RuleStatus?) async {
        guard isAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = "\(verb(for: change)) · \(unitName(for: change, rule: rule))"
        content.body = bodyText(for: change)
        content.categoryIdentifier = notificationCategoryIdentifier
        content.userInfo = [
            "changeID": change.id.uuidString,
            "generation": String(change.generation),
        ]
        let request = UNNotificationRequest(
            identifier: "gatefs.change.\(change.id.uuidString).\(change.generation)",
            content: content,
            trigger: nil
        )
        try? await UNUserNotificationCenter.current().add(request)
    }

    /// Handles notification actions. Dismissing or the default action does nothing.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let action = response.actionIdentifier
        completionHandler()
        guard action == notificationActionView || action == notificationActionAccept || action == notificationActionRevert else {
            return
        }
        let userInfo = response.notification.request.content.userInfo
        let changeID = (userInfo["changeID"] as? String).flatMap { UUID(uuidString: $0) }
        let generation = (userInfo["generation"] as? String).flatMap { UInt64($0) }
        Task { @MainActor [weak self] in
            await self?.handleAction(action, changeID: changeID, generation: generation)
        }
    }

    // MARK: - Private

    private func handleAction(_ action: String, changeID: UUID?, generation: UInt64?) async {
        guard let changeID, let generation else { return }
        let model = AppModel.shared
        guard let current = model.pendingSummary(for: changeID), current.generation == generation else {
            await notifyExpired()
            return
        }
        switch action {
        case notificationActionView:
            await model.select(changeID)
            NSApp.activate(ignoringOtherApps: true)
        case notificationActionAccept:
            await model.accept(changeID)
        case notificationActionRevert:
            await model.revert(changeID)
        default:
            break
        }
    }

    private func notifyExpired() async {
        guard isAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = "GateFS"
        content.body = "That change has moved on or was closed. Open GateFS to review the current version."
        let request = UNNotificationRequest(
            identifier: "gatefs.expired.\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        try? await UNUserNotificationCenter.current().add(request)
    }

    private func verb(for change: ChangeSummary) -> String {
        if change.added > 0 && change.modified == 0 && change.removed == 0 {
            return "Added"
        }
        if change.removed > 0 && change.added == 0 && change.modified == 0 {
            return "Removed"
        }
        return "Changed"
    }

    private func unitName(for change: ChangeSummary, rule: RuleStatus?) -> String {
        if !change.unit.isEmpty {
            return change.unit
        }
        if let path = rule?.path {
            return (path as NSString).lastPathComponent
        }
        return "configuration"
    }

    private func bodyText(for change: ChangeSummary) -> String {
        var text = "\(change.added) added, \(change.modified) modified, \(change.removed) removed."
        if let deadline = change.deadline {
            text += " Visible to other tools; GateFS will try to restore in about \(max(0, Int(deadline.timeIntervalSinceNow))) s."
        }
        if change.mode == "manual" {
            text += " Waiting for you to keep or restore it."
        }
        return text
    }
}
