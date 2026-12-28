import Foundation
import AppCore

/// Tracks lightweight in-memory session state on the main actor for inter-action timing and friction detection.
struct UIActionTrackerState {
    let sessionID = UUID().uuidString.lowercased()
    var lastActionAt: Date?
    var lastScreenID: String?
    var lastScreenChangedAt: Date?
    var lastClickedElementID: String?
    var lastClickedAt: Date?

    /// Window within which going Back counts as quick-back navigation friction.
    static let quickBackWindow: TimeInterval = 5.0
    /// Window within which clicking the exact same element twice counts as repeated-click friction.
    static let repeatedClickWindow: TimeInterval = 2.5
    /// Cap elapsed duration between consecutive actions so idle gaps do not skew flow timings.
    static let maxFlowGap: TimeInterval = 1800
}

@MainActor extension WorkspaceModel {
    /// Canonical screen ID for the window's current location.
    func currentUIActionScreen(for location: WorkspaceLocation? = nil) -> String {
        switch location ?? currentLocation {
        case .overview(.category(let category)) where category.needsUser:
            return UIElementID.screenOverviewNeedsYou
        case .overview, nil:
            return UIElementID.screenOverviewProjects
        case .overviewProject:
            return UIElementID.screenOverviewProject
        case .overviewPlanArchive:
            return UIElementID.screenOverviewPlanArchive
        case .schedule:
            return UIElementID.screenJobs
        case .archive:
            return UIElementID.screenArchive
        case .chat:
            return UIElementID.screenChat
        case .newChat:
            return UIElementID.screenNewChat
        }
    }

    /// Records a single privacy-safe Mac UI interaction asynchronously off the main actor.
    func recordUIAction(elementID: String,
                        action: UIActionKind,
                        category: UIActionCategory,
                        frictionSignal: UIFrictionSignal? = nil,
                        screen: String? = nil,
                        projectID: UUID? = nil,
                        chatID: String? = nil,
                        targetID: String? = nil,
                        outcome: String? = nil,
                        now: Date = Date()) {
        let resolvedScreen = screen ?? currentUIActionScreen()
        let durationMs: Int?
        if let last = uiActionState.lastActionAt {
            let delta = now.timeIntervalSince(last)
            durationMs = (delta >= 0 && delta <= UIActionTrackerState.maxFlowGap) ? Int((delta * 1000).rounded()) : nil
        } else {
            durationMs = nil
        }

        var resolvedFriction = frictionSignal
        if resolvedFriction == nil, action != .screenView,
           uiActionState.lastClickedElementID == elementID,
           let lastClick = uiActionState.lastClickedAt,
           now.timeIntervalSince(lastClick) <= UIActionTrackerState.repeatedClickWindow {
            resolvedFriction = .repeatedClick
        }

        uiActionState.lastActionAt = now
        if action != .screenView {
            uiActionState.lastClickedElementID = elementID
            uiActionState.lastClickedAt = now
        }

        let event = UIActionEvent(
            date: now,
            surface: .mac,
            sessionID: uiActionState.sessionID,
            screen: resolvedScreen,
            elementID: elementID,
            action: action,
            category: category,
            frictionSignal: resolvedFriction,
            projectID: projectID ?? self.projectID ?? attentionState.overviewProjectID,
            chatID: chatID ?? self.chatID,
            targetID: targetID,
            outcome: outcome,
            durationMs: durationMs
        )
        Task { [uiActionLedger] in await uiActionLedger.record(event) }
    }

    func recordLocationChangeUIAction(previous: WorkspaceLocation?, next: WorkspaceLocation, now: Date = Date()) {
        let nextScreen = currentUIActionScreen(for: next)
        let prevScreen = previous.map { currentUIActionScreen(for: $0) }
        uiActionState.lastScreenID = nextScreen
        uiActionState.lastScreenChangedAt = now

        let project: UUID?
        let chat: String?
        switch next {
        case .overviewProject(let id, _), .overviewPlanArchive(let id), .newChat(let id, _):
            project = id; chat = nil
        case .chat(let id, _):
            project = self.chat(id)?.projectID ?? self.projectID; chat = id
        default:
            project = nil; chat = nil
        }
        let outcome = prevScreen.map { "from:\($0)" }
        recordUIAction(
            elementID: UIElementID.navScreenView,
            action: .screenView,
            category: .navigation,
            screen: nextScreen,
            projectID: project,
            chatID: chat,
            outcome: outcome,
            now: now
        )
    }

    func recordHistoryNavigationUIAction(step: Int, now: Date = Date()) {
        let isBack = step < 0
        let friction: UIFrictionSignal?
        if isBack, let changedAt = uiActionState.lastScreenChangedAt,
           now.timeIntervalSince(changedAt) <= UIActionTrackerState.quickBackWindow {
            friction = .quickBackNavigation
        } else {
            friction = nil
        }
        recordUIAction(
            elementID: isBack ? UIElementID.navBack : UIElementID.navForward,
            action: .click,
            category: .navigation,
            frictionSignal: friction,
            now: now
        )
    }
}
