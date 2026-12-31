import Foundation
import AppCore

/// How the app treats one agent where agents genuinely differ. The composition root (`AgentIntegrationFactory`)
/// declares them per agent; orchestration and UI test traits and descriptor capabilities, never concrete connection IDs.
struct AgentAppTraits: OptionSet, Sendable {
    let rawValue: Int
    /// Connects when the app launches. Other agents connect on first use: as the default agent of new chats, or when
    /// they own a chat or an enabled scheduled job.
    static let connectsAtLaunch = Self(rawValue: 1 << 0)
    /// One engine process serves every chat of the connection. Reconnecting stops it first and waits until the whole app
    /// is idle; losing it is reported and ends the connection's running scheduled runs, and an account change also cancels
    /// its chat-title generations. Without it each chat has its own engine process and a connection only checks the
    /// engine and the account, so losing it signs the connection out and stops its summaries instead.
    static let sharedEngine = Self(rawValue: 1 << 1)
    /// Models come from the app's catalog (`AgentProfile.modelCatalog`) with fixed effort levels and the advisor setting,
    /// instead of the engine's model discovery and the free-form efforts of the selected model.
    static let catalogModels = Self(rawValue: 1 << 3)
    /// Chats can get the app's chat-directory and chat-search tools.
    static let chatDirectory = Self(rawValue: 1 << 4)
    /// The phone may change a chat's model and role.
    static let remoteChatSettings = Self(rawValue: 1 << 5)
    /// The adapter keeps the session history files itself, so the tool bodies of archived chats can be reduced through it.
    static let adapterHistory = Self(rawValue: 1 << 6)
    /// Models come from the agent's sessions (ACP config options), reported again whenever a session changes them, and
    /// new chats keep a default model of their own (`SavedState.agentModels`) instead of sharing `SavedState.model`.
    /// Efforts are sent only when the selected model lists them.
    static let sessionModels = Self(rawValue: 1 << 7)
    /// "Find with agent" chat search runs on the first agent with this trait (its recipe and model are Claude's).
    /// Separate from `chatDirectory`: other agents may get the chat tools without hosting the search.
    static let chatSearchHost = Self(rawValue: 1 << 8)
    /// The adapter can move a session's files away and back (`sessionOffloadPlan`), so old chats may go to Google Drive.
    static let sessionOffload = Self(rawValue: 1 << 9)
}

/// Whether an agent's CLI is present, for agents the app does not ship or install itself. A missing CLI keeps the agent
/// out of the agent pickers and starts no process; Settings → Accounts lists it with this copy.
struct AgentInstallation: Sendable {
    /// Looks for the executable (file checks only, never runs it).
    let isInstalled: @Sendable () -> Bool
    /// Status line while the CLI is missing ("Gemini CLI not installed").
    let missing: @Sendable () -> String
    /// How to install it.
    let hint: @Sendable () -> String
    /// The agent's entry in the ACP agent catalog; set when Settings may install, update and remove it there.
    var catalog: AgentCatalogLink? = nil
}

/// How an agent installs its pinned verified binary archive (`BinaryArchiveInstaller`), filled by the composition root.
struct AgentCatalogLink: Sendable {
    /// Local install folder id (`antigravity-cli`).
    let id: String
    let name: String
    /// Pinned verified version installed from `binary`.
    let version: String
    let binary: AgentCatalogBinary
    /// Extra variables for the installer's `--version` check (`$CHECK_HOME` is the throwaway home).
    let checkEnvironment: [String: String]
}

/// Provider logos the app draws itself (`AgentMark`): Anthropic's Claude mark and OpenAI's.
enum AgentBrandMark: Sendable {
    case anthropic, openAI
}

/// Copy and identifiers of one agent: the presentation table. Only the composition root fills it.
struct AgentProfile: Sendable {
    let connection: AgentConnectionID
    /// Value scheduled jobs and run records store for this agent.
    let engine: JobEngine
    /// Short name in chats, labels and the transcript ("Codex", "Claude").
    let name: String
    /// Product name of the engine in settings and version notices ("Codex", "Claude Code").
    let productName: String
    var traits: AgentAppTraits
    /// Account line in the sidebar for the connection's state.
    let accountLine: @MainActor @Sendable (AgentConnectionState) -> String
    /// Account label after a successful account read.
    let accountLabel: @Sendable (AgentAccountInfo) -> String
    /// Banner over the composer while the current agent is signed out.
    let signInPrompt: @Sendable () -> String
    /// Shown instead of the generic limits error when the account reports no limits; nil keeps the generic error.
    let noLimitsNotice: (@Sendable () -> String)?
    /// Name of the browser session-import tool as the agent sees it in a scheduled run.
    let browserImportTool: String
    /// Tag of the agent's new-chat models in the phone protocol (`RemoteModelOption.agent`); nil keeps the agent off the
    /// phone's new-chat list (the phone app knows only the tags it shipped with).
    let remoteAgent: String?
    /// Key and environment variable through which the agent's CLI names its session in a restart request; nil when the
    /// CLI exports no session ID.
    let restartRequester: (key: String, environment: String)?
    /// Capabilities a routine is checked against for this agent's jobs; nil uses the connected descriptor's.
    let routineCapabilities: Set<AgentCapability>?
    /// Copy of the agent's section in Settings → Accounts.
    let accountCopy: AgentAccountCopy
    /// The app's model catalog for an agent with `catalogModels`, built on each call so its copy follows the language.
    let modelCatalog: (@Sendable () -> AgentModelCatalog)?
    /// Set for an agent whose CLI the user installs; nil when the app always has the agent.
    var installation: AgentInstallation? = nil
    /// SF Symbol beside the agent's name in pickers and its Settings section; nil shows the name alone.
    var systemImage: String? = nil
    /// Provider logo drawn by `AgentMark` instead of `systemImage`; nil uses the SF Symbol.
    var brandMark: AgentBrandMark? = nil
    /// The agent runs scheduled jobs (as chats of its connection). Off keeps it out of the job editor and the scheduler.
    var scheduledJobs = true
    /// A superseded agent: Settings lists it only while its CLI is installed or a chat of it exists.
    var legacy = false
    /// For a `sessionModels` agent: the model and level of a new chat while the user saved no default of their own.
    /// The model applies only once a session listed it; without this the agent's own defaults are used.
    var sessionDefault: (model: String, effort: String)? = nil
    /// Discovered models to show first in the composer, with remaining models in a submenu.
    var featuredComposerModels: [String] = []
    /// Discovered model IDs omitted from model pickers while kept in `models` for internal features and existing chats.
    var hiddenModels: Set<String> = []
    /// Composer labels keyed by the provider's model ID.
    var composerModelTitles: [String: String] = [:]
    /// Reasoning levels omitted from the composer's discovered-model menu.
    var hiddenComposerEfforts: Set<String> = []
    /// Default delegation for a selected model. Nil means the adapter does not offer a per-chat choice.
    var subagentsByDefault: (@Sendable (String) -> Bool)? = nil
}

/// Selectable models, effort levels and advisors of an agent whose engine lists no models. The adapter owns the
/// catalog; the composition root hands it to the app in this neutral form.
struct AgentModelCatalog: Sendable {
    struct Entry: Identifiable, Sendable {
        let id: String
        let name: String
        /// Name and reasoning mode, as the menus show it.
        let menuTitle: String
        /// False for superseded generations the provider still serves.
        let isCurrent: Bool
        /// Why the verified engine cannot run the model; nil when it can.
        let requirementNote: String?
    }
    struct Level: Sendable {
        let id: String
        let title: String
    }
    let entries: [Entry]
    /// The model of a message when none is chosen.
    let defaultModel: String
    let efforts: [Level]
    let defaultEffort: Level
    /// Advisor choices; an empty ID means none.
    let advisors: [Level]
    /// An unset or blank model means the default; any other identifier is kept verbatim.
    let resolveModel: @Sendable (String?) -> String
    /// An unset, blank or unknown effort means the default level.
    let resolveEffort: @Sendable (String?) -> String
    /// True for an effort the adapter may forward: empty (engine default) or a known level.
    let isDispatchableEffort: @Sendable (String?) -> Bool
    /// Label of a configured model; an unknown identifier is shown verbatim.
    let title: @Sendable (String) -> String
    let reasoningTitle: @Sendable (String) -> String?
    let requirementNote: @Sendable (String) -> String?
    /// The advisor attached to a message on `mainModel` for the advisor setting, or nil.
    let advisor: @Sendable (_ setting: String?, _ mainModel: String) -> String?
    var current: [Entry] { entries.filter(\.isCurrent) }
    var previous: [Entry] { entries.filter { !$0.isCurrent } }
    /// Catalog models the verified engine can run.
    var runnable: [Entry] { entries.filter { $0.requirementNote == nil } }
    func effortTitle(_ id: String) -> String? { efforts.first { $0.id == id }?.title }
}

/// Settings → Accounts copy of one agent; the layout follows `AgentAppTraits.sharedEngine`.
struct AgentAccountCopy: Sendable {
    let section: @Sendable () -> String
    let signIn: @Sendable () -> String
    let signOut: @Sendable () -> String
    /// Explanation under the sign-in state, if any.
    let note: (@Sendable () -> String)?
    /// The usage-limits popover: whose limits these are, and where to sign in to see them.
    let limitsScope: @Sendable () -> String
    let limitsSignIn: @Sendable () -> String
    /// Hint in the handoff editor while the agent is signed out; nil shows none.
    let handoffSignIn: (@Sendable () -> String)?
}

/// One registered connection as the app builds it: its profile, integration and homes.
struct AgentRegistration {
    let profile: AgentProfile
    let integration: any AgentIntegration
    /// The app-owned home the connection starts in.
    let home: URL
    /// Home and executable for isolated generation (titles, summaries, handoffs) on this connection.
    let generationHome: URL
    let generationExecutable: URL?
    var connection: AgentConnectionID { profile.connection }
}

extension AgentConnectionID {
    /// No registered connection: nothing routes to it and every lookup fails closed.
    static let unregistered = Self(agent: AgentID(rawValue: ""), id: UUID(uuidString: "00000000-0000-0000-0000-000000000000")!)
}

/// Published state of one registered connection.
struct AgentConnectionState {
    var connected = false
    var authenticated = false
    var connecting = false
    var descriptor: AgentDescriptor?
    /// Models the engine listed (`models()`); empty for catalog agents and until signed in.
    var models: [AgentModelInfo] = []
    var accountLabel = L10n.text("Вход не выполнен", "Not signed in")
    var limits: AccountLimits?
    var limitsError: String?
    var refreshingLimits = false
    /// The agent offers sign-out (`AgentAccountInfo.canSignOut`).
    var canSignOut = true
    /// A sign-in the agent runs itself is in progress (for example Gemini CLI waiting for the browser).
    var signingIn = false
    var versionIssue: String?
    /// The agent's CLI is present; false keeps it out of pickers and starts no process.
    var installed = true
}

/// The parts of a connection that are not published: its client, generation runner and tasks.
@MainActor final class AgentConnectionSlot {
    let registration: AgentRegistration
    let client: AgentClient
    let generationRunner: AgentGenerationRunner
    var eventTask: Task<Void, Never>?
    var historyBackfillTask: Task<Void, Never>?
    var limitsRequestID: UUID?
    var profile: AgentProfile { registration.profile }
    init(_ registration: AgentRegistration) {
        self.registration = registration
        client = AgentClient(integration: registration.integration)
        generationRunner = AgentGenerationRunner(integration: registration.integration)
    }
}
