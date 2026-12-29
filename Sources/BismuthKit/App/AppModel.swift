import BismuthAgents
import BismuthBrowse
import BismuthCore
import Foundation
import Observation

public enum LoadState: Equatable, Sendable {
    case idle
    case loading(String)
    case failed(String)
}

/// What the "Needs higher GPU limit" sheet shows: the model and the limit it needs.
public struct LimitPrompt: Identifiable, Equatable {
    public var model: ModelEntry
    public var requiredMB: Int
    public var id: String { model.id }
    /// The one command the sheet shows and copies; Bismuth never runs it.
    public var command: String { "sudo sysctl iogpu.wired_limit_mb=\(requiredMB)" }
}

/// One model row of the picker: its badge, and why it cannot be chosen (nil when it can).
public struct ModelRow: Equatable {
    public var badge: FitBadgeKind?
    public var disabledReason: String?
    /// Set for "Needs higher GPU limit".
    public var requiredMB: Int?
}

/// Where a projector download stands for one model (absent from `AppModel.projectorStates` when none is running or failed).
public enum ProjectorFetchState: Equatable, Sendable {
    case downloading(Double)
    case failed
}

/// Fetches a model's known projector and returns the file; the app uses `ProjectorDownload`, tests a stub.
public typealias ProjectorFetcher = @Sendable (KnownProjector, ModelEntry, @escaping @Sendable (Double) -> Void) async throws -> URL

/// This Mac's memory limits, read from the system. The GPU working-set figure follows `iogpu.wired_limit_mb`, so asking again after the
/// user raises the limit gives the new one.
public func makeMemoryBudget() -> MemoryBudget { .current() }

/// The window's model: models and the loaded one, the chat list, and the open chat. The sidebar and top bar read this; only the chat
/// column reads the streaming log (through `ChatSession`), so a streaming reply redraws the transcript and nothing else.
@MainActor @Observable
public final class AppModel {
    public static let noMLXEngineReason = "Needs Bismuth's MLX engine, which this build doesn't include."
    public static let offlineReason = "Offline \u{2014} the drive holding this model isn't connected."
    public static let tooBigReason = "Too big for this Mac's memory at this context length."
    static let log = BismuthLog.logger(.ui)
    /// How often the partial text of a streaming reply is saved.
    @ObservationIgnored var autosaveInterval: Duration = .seconds(2)
    /// A test holds or fails a chat's save here.
    @ObservationIgnored var beforeSave: (@Sendable (ChatRecord) async throws -> Void)?
    /// How many saves of each chat have ended, failed or not.
    @ObservationIgnored private var savesEnded: [UUID: Int] = [:]

    /// The window's look. `glass` follows the Glass setting (read from the settings file in `start()`) and is forced off by
    /// `BISMUTH_GLASS=0`; everything else is Alloy's default style.
    var appearance = AppearanceStyle(gutter: AppearanceStyle.defaults.gutter, cornerRadius: AppearanceStyle.defaults.cornerRadius,
                                     islandOpacity: AppearanceStyle.defaults.islandOpacity,
                                     controlOpacity: AppearanceStyle.defaults.controlOpacity,
                                     controlBlur: AppearanceStyle.defaults.controlBlur,
                                     pillButtons: AppearanceStyle.defaults.pillButtons,
                                     glass: false)

    public private(set) var models: [ModelEntry] = [] { didSet { familyCache = [:]; projectorSizes = [:] } }
    public private(set) var loadedModelID: String?
    /// The API client that loaded `loadedModelID` while the window had another model picked; nil after any chat load.
    public internal(set) var loadedForClient: String?
    public internal(set) var loadState: LoadState = .idle
    public internal(set) var chatList: [ChatSummary] = []
    @ObservationIgnored let shownChats = ShownChats()
    /// The search `chatList` was loaded for: headings and grouping follow it, not the text being typed.
    private(set) var listQuery = ""
    /// When each chat's current (or last) reply started: what orders Working and Needs you.
    var replyStartTimes: [UUID: Date] = [:]
    @ObservationIgnored let chatListMemo = ChatListMemo()
    /// Counts changes to the saved chats (a save, a delete, a rename), whatever the sidebar's search shows. The terminal
    /// watches this, not `chatList`, which a search filters.
    public private(set) var chatsRevision = 0
    public internal(set) var current: ChatSession?
    public private(set) var selectedModelID: String? {
        didSet { if selectedModelID != oldValue { clearStatusFigures() } }
    }
    /// Chat files the store skipped at launch because they could not be read (they stay on disk).
    public private(set) var unreadableChatCount = 0
    /// Chats whose last save failed (cleared by the next good save). The sidebar shows a warning for them.
    public private(set) var saveFailedChatIDs: Set<UUID> = []
    /// Set when saving model settings failed; the settings popover shows it.
    public private(set) var settingsSaveError: String?
    public var searchText = "" {
        didSet { if searchText != oldValue { Task { await refreshChatList(chatsChanged: false) } } }
    }
    public var pickerOpen = false {
        // The user may have raised the GPU limit since the last look: read the system's limits when the picker opens.
        didSet {
            guard pickerOpen && !oldValue else { return }
            recheckBudget()
            if agentsOn { Task { await refreshAgents() } }
        }
    }
    /// The picker dismissed by Escape or a press outside it.
    func dismissPicker() {
        pickerOpen = false
    }

    /// The search field at the top of the chat list. Closing it also ends the search.
    private(set) var searchOpen = false
    /// Counts closed searches: the chat list then starts at its top again.
    private(set) var searchesClosed = 0
    /// Counts requests to type in the search field, so ⌘F focuses it again while it is open.
    private(set) var searchFocusRequest = 0

    func openSearch() {
        searchOpen = true
        searchFocusRequest += 1
    }

    /// The keyboard goes back to the message box, unless it is in another field: closed by the mouse from outside the
    /// search field, a task card's line or a message being edited keeps it.
    func closeSearch(fromSearchField: Bool = false) {
        searchOpen = false
        searchesClosed += 1
        searchText = ""
        guard let ui = current?.ui, fromSearchField || (ui.cardTyping == nil && ui.editingID == nil) else { return }
        ui.composer.requestFocus()
    }

    /// The chat list's width on screen: the title bar's buttons end where it does.
    var sidebarWidth: Float = 320
    /// Counts new days and changes of clock, time zone or locale: the list's "10:46" and "Sun" are written again then, with no timer.
    private(set) var listDay = 0
    @ObservationIgnored private let dayObservers = NotificationTokens()

    /// Writes the list's times and limits again.
    func refreshListTimes() { listDay += 1 }

    private func observeDayChanges() {
        for name in [Notification.Name.NSCalendarDayChanged, .NSSystemTimeZoneDidChange, .NSSystemClockDidChange,
                     NSLocale.currentLocaleDidChangeNotification] {
            dayObservers.observe(name) { [weak self] _ in
                MainActor.assumeIsolated { self?.listDay += 1 }
            }
        }
    }

    public var settingsOpen = false
    public var limitPrompt: LimitPrompt?

    @ObservationIgnored let engine: EngineClient
    /// The MLX helper, nil when this build doesn't include it.
    @ObservationIgnored let mlxEngine: URL?
    // MARK: Claude and Codex (see `AppModel+Agents.swift`)

    /// The switch; changed with `setAgentsOn`, read from the settings file in `start()`.
    var agentsOn = false
    var agentWebSearch = true
    var codexModels: [AgentModel] = []
    /// The file of the user's own notes that Codex sends, as of the last status check; nil when there is none.
    var codexNotesFile: String?
    /// Where each offered agent's program stands; empty with the switch off.
    var agentStatus: [AgentKind: AgentStatus] = [:]
    /// The usage limits each agent's program last reported (read with `limits(of:)`), and when it did.
    var agentLimits: [AgentKind: [AgentLimit]] = [:]
    /// When a full report last came; partial ones don't count.
    var agentLimitsChecked: [AgentKind: Date] = [:]
    /// When each limit's figure was last reported, by its name.
    var agentLimitsReported: [AgentKind: [String: Date]] = [:]
    var isCheckingCodexLimits = false
    var isCheckingClaudeLimits = false
    /// The installed Claude Code can be asked for its limits, as far as the last status check saw.
    var claudeReportsUsage = false
    /// The question about its version has had an answer.
    var claudeVersionAnswered = false
    /// A check's message reached a model: none is run again until Bismuth is restarted.
    var claudeUsageBlocked = false
    /// What the chat's ring and reached line read as now (tests move it).
    @ObservationIgnored var limitClock: @Sendable () -> Date = { Date() }
    /// The limit that turned down a chat's last reply (read with `limitReached(of:)`). Kept here, as an idle chat's session
    /// is dropped; not saved.
    var agentLimitsReached: [UUID: ReachedLimit] = [:]
    @ObservationIgnored var codexLimitsCheck: Task<Void, Never>?
    @ObservationIgnored var claudeLimitsCheck: Task<Void, Never>?
    @ObservationIgnored var claudeVersionCheck: Task<Void, Never>?
    /// When Claude was last asked, whatever came of it, and Codex when it last could not tell.
    @ObservationIgnored var limitsAttempted: [AgentKind: Date] = [:]
    /// The agents the picker, Settings and the status check know about.
    @ObservationIgnored var offeredAgents = AgentKind.allCases
    /// Makes the launcher, on first need. Under a test runner there is none unless the test gives one, so no test can find
    /// or start a program installed on this Mac.
    @ObservationIgnored var makeLauncher: @MainActor () -> AgentLauncher? = { nil }
    @ObservationIgnored var launcher: AgentLauncher?
    /// Makes a chat's connection to its agent; tests replace it.
    @ObservationIgnored lazy var makeConversation: MakeConversation = { [weak self] agent, resume in
        self?.programConversation(agent, resume: resume) ?? UnavailableConversation()
    }
    /// The status check running now, which later callers join, and a count that outdates it.
    @ObservationIgnored var agentCheck: Task<Void, Never>?
    @ObservationIgnored var agentCheckGeneration = 0
    /// Conversations being closed, until their programs are gone.
    @ObservationIgnored var closingConversations: [UUID: Task<Void, Never>] = [:]
    /// How many conversations of a chat are still closing.
    @ObservationIgnored var closingAgentChats: [UUID: Int] = [:]
    /// Every chat that is live, for the agents' switch.
    var liveSessions: [ChatSession] { registry.sessions }

    /// The terminal client's socket; nil until `start()` opens it.
    @ObservationIgnored private var controlServer: ControlServer?
    /// Tests turn it off so a started model leaves no socket behind.
    @ObservationIgnored var controlServerEnabled = true
    /// Keeps the Mac awake while a run is going (tests swap in a fake backend).
    @ObservationIgnored var sleepGuard = SleepGuard()
    /// The local model server, once started.
    var serveHost: ServeHost?
    /// The Serve tab's copy of `serve.json`; edits go through `updateServe`.
    public internal(set) var serveSettings = ServeSettings()
    /// Set when writing `serve.json` failed; the Serve tab shows it.
    public internal(set) var serveSaveError: String?
    /// Counts the keys made, so that a copy of an old one no longer shows as copied.
    var serveKeyRevision = 0
    /// Registers the app as a login item for "Open at login". Tests replace it with a fake.
    /// Whether the local server is listening now; closing the window keeps the app while it is.
    public var isServing: Bool {
        if case .serving = serveHost?.status { return true }
        return false
    }
    /// Called when a running server is stopped (switched off), so the window can come back if it was hidden.
    @ObservationIgnored public var onServingStopped: (@MainActor () -> Void)?
    /// True from the first `shutdown()` on; nothing that reacts to the server stopping (reopening the window) may run then.
    public private(set) var isShuttingDown = false
    @ObservationIgnored private var shutdownTask: Task<Void, Never>?
    /// How many times the shutdown work ran (tests: it must be once however many callers).
    @ObservationIgnored var shutdownRuns = 0
    /// What the terminal client's `quit` does once the app has shut down; nil exits the process.
    @ObservationIgnored public var onQuit: (@MainActor () -> Void)?
    @ObservationIgnored var loginItem: any LoginItemControlling = SMAppServiceLoginItem()
    /// Why the last attempt to change the login item failed, shown next to the row; nil when it worked.
    public internal(set) var loginItemError: String?
    @ObservationIgnored let serveStore: ServeStore
    /// Where the API key lives: the Keychain (service `Bismuth Serve`), or a memory store in tests.
    @ObservationIgnored let serveSecrets: any SecretStore
    /// Where paired phones' device keys and the APNs key live: the Keychain (service `Bismuth Phone`), or a memory store in tests.
    @ObservationIgnored let phoneSecrets: any SecretStore
    /// The paired phones (`phones.json`) and the pairing codes; the control server and the phone host share them.
    @ObservationIgnored let pairedPhones: PairedPhones
    @ObservationIgnored let phonePairing = PairingCodes()
    @ObservationIgnored private var phoneHostStorage: PhoneHost?
    /// Phone access: the switch, the listener and the pairing. Built on first use; nothing listens until the switch is on.
    var phoneHost: PhoneHost {
        get {
            if let phoneHostStorage { return phoneHostStorage }
            let host = PhoneHost(app: self, settingsFile: dataDirectory.appendingPathComponent("phone-settings.json"),
                                 phones: pairedPhones, pairing: phonePairing, secrets: phoneSecrets)
            host.onDisabled = { [weak self] in
                guard let self, !isServing else { return }
                onServingStopped?()
            }
            phoneHostStorage = host
            return host
        }
        set { phoneHostStorage = newValue }
    }
    /// Whether phone access is switched on; closing the window keeps the app while it is, as while serving.
    public var isPhoneOn: Bool { phoneHost.isOn }
    /// Tests only: the port the host really binds (0 picks a free one), whatever the setting says.
    @ObservationIgnored var servePortOverride: UInt16?
    /// What the running (or last attempted) host was started with.
    @ObservationIgnored var serveRunning: (port: Int, key: String?)?
    @ObservationIgnored var serveChain: Task<Void, Never>?
    @ObservationIgnored var serveLoad: Task<Void, Never>?
    @ObservationIgnored var serveLoaded = false
    @ObservationIgnored var serveQueuedEdits: [(inout ServeSettings) -> Void] = []
    /// Places the user added by hand, in the order added.
    public internal(set) var addedLocations: [ModelLocation] = []
    /// What the last scan found at each added place, by `ModelLocation.id`; absent until the first scan after adding.
    public internal(set) var locationStatus: [String: ModelLocationStatus] = [:]
    /// Why the last "Add model" left something out, one sentence each; empty when all went in.
    public internal(set) var addModelProblems: [String] = []
    /// Shows the file dialog of "Add model" (attached to the title island, as the picker popover closes).
    public var addingModels = false
    /// The saved list of added places (read on first use, off the main actor).
    @ObservationIgnored let locationStore: ModelLocationStore
    @ObservationIgnored var locationsLoaded = false
    /// How long `start()` waits for the first scan before opening the terminal socket anyway.
    @ObservationIgnored var controlServerDelay: Duration = .seconds(5)
    /// Runs one scan of the built-in places and `added`. Tests replace it to control when a scan ends.
    @ObservationIgnored var scanOverride: (@Sendable (ModelCatalog, [ModelLocation]) -> ModelScan)?
    /// Callers of `refreshModels` waiting for a scan that starts after they asked, and whether the scan loop is running.
    @ObservationIgnored private var scanWaiting: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var scanActive = false
    /// Add and remove run one at a time, so two of them never save over each other.
    @ObservationIgnored var locationEditChain: Task<Void, Never>?
    @ObservationIgnored private let catalog: ModelCatalog
    @ObservationIgnored private var chatStore: ChatStore?
    @ObservationIgnored private let chatsLoader: @Sendable () -> ChatStore
    @ObservationIgnored private let settings: SettingsStore
    private(set) var budget: MemoryBudget
    @ObservationIgnored private let budgetProvider: (@MainActor () -> MemoryBudget)?
    /// What was saved per model; reads go through `modelSettings(for:)`, which resolves it.
    private var settingsCache: [String: ModelSettings] = [:]
    /// Per model id: its family and whether its template can think, both worked out once until the list changes.
    /// Projector file sizes for the fit rule, cleared with the model list.
    @ObservationIgnored private var projectorSizes: [URL: UInt64] = [:]
    @ObservationIgnored private var familyCache: [String: (family: ModelFamily?, canThink: Bool)] = [:]
    /// How many templates were scanned for `canThink` (a test reads it).
    @ObservationIgnored private(set) var templateScans = 0
    @ObservationIgnored var persistChain: Task<Void, Never>?
    @ObservationIgnored private var dirtySettings: [String: ModelSettings] = [:]
    @ObservationIgnored private var settingsDebounce: Task<Void, Never>?
    /// Low Power Mode and the thermal state, read when a read-ahead is considered (tests replace them).
    @ObservationIgnored var isLowPowerMode: () -> Bool = { ProcessInfo.processInfo.isLowPowerModeEnabled }
    @ObservationIgnored var thermalState: () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState }
    /// The read of the next prompt in flight (nil when none), and how many have started. See `ReadAhead.swift`.
    @ObservationIgnored var readAhead: ReadAheadRun?
    @ObservationIgnored var readAheadStarted = 0
    var readAheadRunning: Bool { readAhead != nil }
    @ObservationIgnored var powerObserver: (any NSObjectProtocol)?
    /// How long after the last settings edit the file is written (sliders and fields change many times a second).
    @ObservationIgnored var settingsDebounceDelay: Duration = .milliseconds(500)
    /// What the loaded model was loaded with: the params, the MTP switch they were built with, and whether DFlash 2 was
    /// wanted (both switches on and the file there).
    @ObservationIgnored private var loadedWith: (params: LoadParams, mtpSwitch: Bool, dflashWanted: Bool)? {
        didSet { if loadedWith == nil, loadedDrafting != nil { loadedDrafting = nil } }
    }
    /// What drafting the loaded model got; the settings panel reads it. Set after `loadedWith`, cleared with it.
    private(set) var loadedDrafting: LoadedDrafting?
    /// The load under way was given the drafter's file.
    private(set) var loadingWithDFlash = false
    /// The params the loaded model was loaded with; a settings change that alters them makes choosing the model reload it.
    var loadedParams: LoadParams? { loadedWith?.params }
    @ObservationIgnored var queuedLoad: LoadRequest?
    @ObservationIgnored private var inFlightLoad: LoadRequest?
    @ObservationIgnored var draining = false
    /// The window now uses the model an API client loaded: the badge goes and the model becomes the saved last model
    /// (written only when it differs).
    private func adoptLoadedModel(_ id: String) async {
        loadedForClient = nil
        if await settings.lastModelID != id { try? await settings.setLastModelID(id) }
    }
    /// A load is running or waiting.
    var isLoadingOrQueued: Bool { draining || queuedLoad != nil }
    /// `model` is loaded with the settings it would load with now, and no load is running or waiting.
    func isLoadedWithCurrentSettings(_ model: ModelEntry) async -> Bool {
        guard loadedModelID == model.id, loadState == .idle, !isLoadingOrQueued else { return false }
        return await matchesLoadedParams(model)
    }
    @ObservationIgnored private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    /// The models `performLoad` ran for, in order (tests count loads with it).
    @ObservationIgnored private(set) var loadHistory: [String] = []
    @ObservationIgnored private var listGeneration = 0
    /// Per chat: the newest snapshot waiting to be written, and the one writer task that drains them in order.
    @ObservationIgnored private var queuedRecords: [UUID: ChatRecord] = [:]
    @ObservationIgnored private var writers: [UUID: Task<Void, Never>] = [:]
    /// Chats whose last save failed: what was to be written, and the task that tries again while there is any.
    @ObservationIgnored private var failedRecords: [UUID: ChatRecord] = [:]
    @ObservationIgnored private(set) var saveRetry: Task<Void, Never>?
    @ObservationIgnored var saveRetryInterval: Duration = .seconds(30)
    /// The window's rows for chats with nothing sent but something in them (`AppModel+Drafts.swift`). In memory only.
    var draftRows: [DraftRow] = []
    /// What a quit asks while a chat can't be saved, and who waits for the answer (`AppModel+Quit.swift`).
    var quitQuestion: String?
    @ObservationIgnored public var presentQuitQuestion: (@MainActor (_ closingOthers: Bool) -> Bool)?
    @ObservationIgnored var quitAnswers: [CheckedContinuation<Bool, Never>] = []
    /// Chats deleted this run: nothing may write them again.
    @ObservationIgnored private(set) var discarded: Set<UUID> = []
    /// Every chat that is open anywhere (the window, a phone) or running: one live session each.
    @ObservationIgnored private let registry = SessionRegistry()
    /// Chats with a reply running, and those among them waiting for a tool approval. The lists show these.
    public private(set) var runningChatIDs: Set<UUID> = []
    public private(set) var awaitingApprovalChatIDs: Set<UUID> = []
    @ObservationIgnored private(set) var activeReplies = 0
    /// Who has the engine, and who waits for it, first in, first out.
    let turnLine = EngineTurnLine()
    /// The turn-line id of the window model pick that is waiting for the turn.
    private var pendingPick: UUID?
    /// The turn the last pick got.
    @ObservationIgnored private var pickHolds: UUID?
    /// The user's permission settings (`permissions.json`).
    @ObservationIgnored let permissions: PermissionsStore
    /// The Settings window's copy of the permission settings. Edits change it at once and reach the store behind
    /// (`updatePermissions`); `reloadPermissions` takes the store's copy back.
    public private(set) var permissionSettings: PermissionSettings {
        didSet {
            browseSettings.update(from: permissionSettings)
            if oldValue.scopes != permissionSettings.scopes {
                mcp.apply(mcp.currentSettings, scopes: permissionSettings.scopes)
            }
        }
    }
    /// Set when writing `permissions.json` failed; Settings shows it.
    public private(set) var permissionsSaveError: String?
    /// What the Clear browsing data button runs: the browser is released, then its store cleared. The app sets it once the
    /// browser exists; nil disables the button.
    public var clearBrowserData: (@Sendable () async throws -> Void)?
    /// What the Clear browsing data button last did (a result line for Settings).
    public private(set) var browserDataStatus: String?
    /// A tab the Settings window should show next (set before opening or fronting it; the window switches and clears it).
    public var requestedSettingsTab: SettingsTab?
    /// Opens the Settings window, or fronts it when open; the app sets it (the gear and the menu call it).
    @ObservationIgnored public var openSettingsWindow: (@MainActor () -> Void)?
    /// The updater's state; nil when this build has no updater (`swift run`, tests, a bundle without a key). The app sets it
    /// once, before the window opens. The sidebar banner and the Updates tab exist only when it is set.
    @ObservationIgnored public var updates: UpdateModel?
    /// How long after the last permission edit the file is written (a drag through a list changes many times).
    @ObservationIgnored var permissionsDebounceDelay: Duration = .milliseconds(300)
    @ObservationIgnored private var pendingPermissions: PermissionSettings?
    /// Counts edits to `permissionSettings`, so a reload can tell one arrived while it waited.
    @ObservationIgnored private var permissionEdits = 0
    @ObservationIgnored private var permissionsDebounce: Task<Void, Never>?
    @ObservationIgnored private var permissionsChain: Task<Void, Never>?
    /// The tools the model can be offered.
    @ObservationIgnored private let builtinTools: ToolRegistry
    /// The built-ins plus every switched-on MCP tool. Rebuilt when the manager's revision or the MCP settings change.
    private struct ToolsCache {
        var revision: Int
        var settings: MCPSettings
        var registry: ToolRegistry
        /// The JSON size of each MCP spec in `registry`, by name; measured once, on first use.
        var mcpSpecChars: [String: Int]?
    }
    @ObservationIgnored private var toolsCache: ToolsCache?
    @ObservationIgnored var tools: ToolRegistry {
        let revision = mcp.revision, settings = mcp.currentSettings
        if let cache = toolsCache, cache.revision == revision, cache.settings == settings { return cache.registry }
        let registry = buildTools()
        toolsCache = ToolsCache(revision: revision, settings: settings, registry: registry)
        return registry
    }

    /// What the tool definitions of `specs` (MCP tools of `tools`) cost in tokens, as `PromptEstimate.toolsTokens(specs:)`
    /// counts them. Each spec is encoded once per registry build, not at every reply start.
    func mcpToolsTokens(_ specs: [ToolSpec]) -> Int {
        let registry = tools
        let sizes: [String: Int]
        if let known = toolsCache?.mcpSpecChars {
            sizes = known
        } else {
            sizes = Dictionary(registry.specs.filter { $0.group == .mcp }.map { ($0.name, PromptEstimate.specChars($0)) },
                               uniquingKeysWith: { first, _ in first })
            toolsCache?.mcpSpecChars = sizes
        }
        return PromptEstimate.toolsTokens(specChars: specs.map { sizes[$0.name] ?? PromptEstimate.specChars($0) })
    }
    /// The MCP servers: their settings file and the manager that runs them. Nothing starts at launch.
    @ObservationIgnored let mcpStore: MCPStore
    @ObservationIgnored public let mcp: MCPServerManager
    /// Servers found in other apps, shown in Settings; empty while `findInOtherApps` is off. Connections stay in memory.
    public internal(set) var foundServers: [MCPFoundServer] = []
    /// Source files that exist but could not be read at the last reading.
    public internal(set) var foundUnreadableFiles: Set<String> = []
    /// Called with servers not yet announced after each reading, while MCP and `findInOtherApps` are on; they are then
    /// marked announced. Nothing is marked while this is nil.
    @ObservationIgnored public var announceFound: (([MCPFoundServer]) -> Void)?
    @ObservationIgnored var found = FoundState()
    @ObservationIgnored let shellEnvironment: ShellEnvironment
    /// Test hook: wait this long before each reading.
    @ObservationIgnored var foundReadDelay: Duration {
        get { found.readDelay }
        set { found.readDelay = newValue }
    }
    /// Where MCP secrets (tokens, API keys) live: the Keychain, or a memory store in tests.
    @ObservationIgnored let secrets: any SecretStore
    /// The Settings window's copy of the MCP settings. Edits change it at once and reach `mcp.json` and the manager
    /// behind (`updateMCP`).
    public private(set) var mcpSettings = MCPSettings()
    /// Set when writing `mcp.json` failed; Settings shows it.
    public private(set) var mcpSaveError: String?
    /// How long after the last MCP edit the file is written and the manager told.
    @ObservationIgnored var mcpDebounceDelay: Duration = .milliseconds(300)
    @ObservationIgnored private var pendingMCP: MCPSettings?
    @ObservationIgnored private var mcpDebounce: Task<Void, Never>?
    @ObservationIgnored private var mcpChain: Task<Void, Never>?
    /// Reads `mcp.json` once at creation. Edits made before it lands wait in `mcpQueuedEdits` and are replayed on top of
    /// the stored settings, so an early edit never overwrites the saved servers with an empty list.
    @ObservationIgnored private var mcpLoad: Task<Void, Never>?
    @ObservationIgnored private var mcpLoaded = false
    @ObservationIgnored private var mcpQueuedEdits: [(inout MCPSettings) -> Void] = []
    /// The browser the web tools share. It makes no WebKit object until a web tool runs.
    @ObservationIgnored let browseSession: BrowseSession
    /// The search engine and data store the web tools read, kept current from `permissionSettings`.
    @ObservationIgnored private let browseSettings: BrowseSettingsBox
    /// The page snapshots on disk (`Snapshots/<chatID>/`).
    @ObservationIgnored let snapshotStore: SnapshotStore
    /// Where `Work/<chatID>` lives (tests point it at a temp folder).
    @ObservationIgnored let dataDirectory: URL
    /// The home folder the tools' deny-list is relative to.
    @ObservationIgnored let toolHome: URL
    /// How the loaded model writes tool calls, and its context length; set by each load.
    @ObservationIgnored private(set) var loadedToolFormat: ToolFormat = .generic
    @ObservationIgnored private(set) var loadedContextLength = 0 {
        didSet { if loadedContextLength != oldValue { clearStatusFigures() } }
    }

    /// The one place the status line's figures are cleared: a different model, or a reloaded window, makes the old
    /// context percent and reply speed wrong for every open chat. Writes are guarded so equal values never notify.
    private func clearStatusFigures() {
        for session in registry.sessions {
            if session.contextPercent != nil { session.contextPercent = nil }
            if session.replySpeed != nil { session.replySpeed = nil }
            session.contextUsed = nil
            session.contextFigure = nil
            session.contextMarks.reset()
        }
    }
    /// Whether the loaded model's generation prompt already opens a `<think>` block (its load result).
    @ObservationIgnored private(set) var loadedOpensThinking = false
    /// Whether the loaded model can see images (its load result). False until a load says so; every image goes as text then.
    @ObservationIgnored private(set) var loadedCanSeeImages = false
    /// The fewest tokens the loaded projector gives an image (its load result); 0 when it has no minimum.
    private(set) var loadedImageMinTokens = 0
    /// The most tokens the engine gives one picture; `Int.max` when it did not say.
    private(set) var loadedImageMaxTokens = Int.max
    /// Pixels one image token covers on a side (its load result); the default 28 when the projector does not say.
    @ObservationIgnored private(set) var loadedImageTokenPixels = ImagePolicy.defaultTokenPixels
    @ObservationIgnored private(set) var loadedMergesVideoFrames: Bool?
    /// KV cells the engine counted for each image path it was sent, until the next load.
    @ObservationIgnored private(set) var imageCosts: [String: Int] = [:]
    /// The images the chats attached (`Attachments/<chatID>/`).
    @ObservationIgnored let attachmentStore: AttachmentStore
    /// Loads the pictures in answers; tests replace it before a chat is made.
    @ObservationIgnored var answerImageLoader: any AnswerImageFetching
    /// Projector downloads running or failed, by model id.
    public private(set) var projectorStates: [String: ProjectorFetchState] = [:]
    @ObservationIgnored private var projectorTasks: [String: Task<Void, Never>] = [:]
    /// Which download is the current one per model; a finished or cancelled older task must not touch the newer one's state.
    @ObservationIgnored private var projectorTokens: [String: UUID] = [:]
    /// How a projector is fetched. Replaced in tests; never touches the network there.
    @ObservationIgnored var projectorFetcher: ProjectorFetcher
    @ObservationIgnored let projectorsDirectory: URL
    /// The DFlash 2 drafter's download, running or failed. It belongs to the file, not to one model (see `AppModel+DFlash.swift`).
    var dflashState: DFlashFetchState?
    /// Whether the drafter's file is there, whole. Kept here so a redraw never looks at the disk.
    var dflashFilePresent = false
    @ObservationIgnored var dflashTask: Task<Void, Never>?
    /// Which download is the current one; a finished or cancelled older task must not touch the newer one's state.
    @ObservationIgnored var dflashToken: UUID?
    /// How the drafter is fetched. Replaced in tests; never touches the network there.
    @ObservationIgnored var dflashFetcher: DFlashFetcher
    @ObservationIgnored let draftersDirectory: URL

    /// True under `swift test`. XCTest sets `XCTestConfigurationFilePath` or `XCTestBundlePath`; Swift Testing runs in
    /// `swiftpm-testing-helper`, which sets neither (checked), so the process name counts too.
    static let runningUnderTests: Bool = {
        let info = ProcessInfo.processInfo
        return info.environment["XCTestConfigurationFilePath"] != nil || info.environment["XCTestBundlePath"] != nil
            || info.processName.hasPrefix("swiftpm-testing") || info.processName == "xctest"
    }()

    public convenience init(engine: EngineClient, catalog: ModelCatalog, chats: ChatStore, settings: SettingsStore,
                            budget: MemoryBudget, budgetProvider: (@MainActor () -> MemoryBudget)? = nil,
                            permissions: PermissionsStore? = nil, tools: ToolRegistry? = nil,
                            dataDirectory: URL? = nil, toolHome: URL? = nil, projectorsDirectory: URL? = nil,
                            secrets: (any SecretStore)? = nil, serveStore: ServeStore? = nil,
                            serveSecrets: (any SecretStore)? = nil, mlxEngine: URL? = nil,
                            phoneSecrets: (any SecretStore)? = nil, shell: ShellEnvironment? = nil) {
        self.init(engine: engine, catalog: catalog, chatsLoader: { chats }, settings: settings, budget: budget,
                  budgetProvider: budgetProvider, permissions: permissions, tools: tools, dataDirectory: dataDirectory,
                  toolHome: toolHome, projectorsDirectory: projectorsDirectory, secrets: secrets, serveStore: serveStore,
                  serveSecrets: serveSecrets, mlxEngine: mlxEngine, phoneSecrets: phoneSecrets, shell: shell)
        chatStore = chats
    }

    /// The chat store is built on first use, off the main thread (its init reads every saved chat), so the window opens without it.
    public init(engine: EngineClient, catalog: ModelCatalog, chatsLoader: @escaping @Sendable () -> ChatStore,
                settings: SettingsStore, budget: MemoryBudget, budgetProvider: (@MainActor () -> MemoryBudget)? = nil,
                permissions: PermissionsStore? = nil, tools: ToolRegistry? = nil,
                dataDirectory: URL? = nil, toolHome: URL? = nil, projectorsDirectory: URL? = nil,
                secrets: (any SecretStore)? = nil, serveStore: ServeStore? = nil,
                serveSecrets: (any SecretStore)? = nil, mlxEngine: URL? = nil,
                phoneSecrets: (any SecretStore)? = nil, shell: ShellEnvironment? = nil) {
        self.engine = engine
        // A test that gives a `toolHome` but no shell gets a shell that reads nothing, never the real login shell.
        let underTest = Self.runningUnderTests
        shellEnvironment = shell ?? (underTest ? ShellEnvironment(shell: "/usr/bin/false") : ShellEnvironment())
        // Under a test runner discovery reads only a `toolHome` the test gave, never the real home.
        found.discoveryEnabled = toolHome != nil || !Self.runningUnderTests
        self.mlxEngine = mlxEngine
        let projectors = projectorsDirectory ?? (dataDirectory.map { $0.appendingPathComponent("Projectors", isDirectory: true) }
            ?? BismuthPaths.projectorsDirectory())
        self.projectorsDirectory = projectors
        // The directory is created by the download itself, never before.
        projectorFetcher = { known, model, progress in
            try await ProjectorDownload(directory: projectors).start(known, for: model, progress: progress)
        }
        self.permissions = permissions ?? PermissionsStore(file: BismuthPaths.permissionsFile())
        let defaults = PermissionSettings.defaults(home: toolHome ?? FileManager.default.homeDirectoryForCurrentUser)
        self.permissionSettings = defaults
        let box = BrowseSettingsBox(defaults)
        browseSettings = box
        let session = BrowseSession { onRelease in
            let browser = HiddenBrowser(dataStoreID: box.dataStoreID)
            browser.onRelease = onRelease
            return browser
        }
        browseSession = session
        let data = dataDirectory ?? BismuthPaths.dataDirectory()
        self.dataDirectory = data
        let drafters = BismuthPaths.draftersDirectory(environment: ["BISMUTH_DATA_DIR": data.path])
        draftersDirectory = drafters
        dflashFetcher = Self.dflashDownload(into: drafters)
        locationStore = ModelLocationStore(file: BismuthPaths.modelLocationsFile(environment: ["BISMUTH_DATA_DIR": data.path]))
        let snapshots = SnapshotStore(root: BismuthPaths.snapshotsDirectory(
            chatID: UUID(), environment: ["BISMUTH_DATA_DIR": data.path]).deletingLastPathComponent())
        snapshotStore = snapshots
        builtinTools = tools ?? .standard(browse: session, engine: { box.searchEngine }, snapshots: snapshots)
        attachmentStore = AttachmentStore(root: BismuthPaths.attachmentsDirectory(
            chatID: UUID(), environment: ["BISMUTH_DATA_DIR": data.path]).deletingLastPathComponent())
        let home = toolHome ?? FileManager.default.homeDirectoryForCurrentUser
        self.toolHome = home
        answerImageLoader = AnswerImageLoader(store: attachmentStore, home: home, dataDirectory: data)
        if !underTest { makeLauncher = { AgentLauncher(dataDirectory: data, home: home) } }
        mcpStore = MCPStore(file: BismuthPaths.mcpFile(environment: ["BISMUTH_DATA_DIR": data.path]))
        let secretStore = secrets ?? KeychainSecretStore()
        self.secrets = secretStore
        self.serveStore = serveStore ?? ServeStore(file: BismuthPaths.serveFile(environment: ["BISMUTH_DATA_DIR": data.path]))
        self.serveSecrets = serveSecrets ?? KeychainSecretStore(service: "Bismuth Serve")
        let phoneStore = phoneSecrets ?? KeychainSecretStore(service: PairedPhones.keychainService)
        self.phoneSecrets = phoneStore
        pairedPhones = PairedPhones(file: data.appendingPathComponent("phones.json"), secrets: phoneStore)
        mcp = MCPServerManager(settings: MCPSettings(), secrets: secretStore, dataDirectory: data, home: home,
                               scopes: defaults.scopes)
        self.catalog = catalog
        self.chatsLoader = chatsLoader
        self.settings = settings
        self.budget = budget
        self.budgetProvider = budgetProvider
        let first = ChatSession(app: self)
        registry.add(first, heldBy: .window)
        current = first
        observeDayChanges()
        session.onWait = { [weak self] chatID in
            Task { @MainActor in self?.sessionFor(chatID)?.browserWaiting(true) }
        }
        session.onGranted = { [weak self] chatID in
            Task { @MainActor in self?.sessionFor(chatID)?.browserWaiting(false) }
        }
        mcpLoad = Task { [weak self] in await self?.loadMCPSettings() }
        serveLoad = Task { [weak self] in await self?.loadServeSettings() }
        clearBrowserData = { [weak self] in
            guard let self else { return }
            // The browser lets go of its store first; then the store's data goes.
            let id = await MainActor.run { () -> UUID in
                self.browseSession.release()
                return self.permissionSettings.browserDataStoreID
            }
            try await HiddenBrowser.clearData(dataStoreID: id)
        }
    }

    // MARK: - Launch

    /// Gives the manager the loaded MCP settings (no server starts), then starts the first reading of other apps' servers
    /// in the background.
    func prepareMCP() async {
        await mcpLoad?.value
        mcp.load(effectiveMCP(mcpSettings), scopes: permissionSettings.scopes)
        found.managerLoaded = true
        found.started = true
        if found.discoveryEnabled, mcpSettings.findInOtherApps { requestFound(read: true) }
    }

    /// Lists chats and models, then reloads the last model when it is still there, online and fits.
    public func start() async {
        appearance.glass = await settings.glass && AppearanceStyle.glassEnabledAtLaunch
        hideToolPicturesInNewChats = await settings.hideToolPicturesInNewChats
        keepReadChats = await settings.keepReadChats
        // Only the choices are read: no program is looked for until the picker, Settings or an agent chat opens.
        agentsOn = await settings.agentsOn
        agentWebSearch = await settings.agentWebSearch
        codexModels = await settings.codexModels
        // An app killed between the switch and the delete left files behind. The launch does not wait for them.
        if !keepReadChats { Task { await clearSavedChats() } }
        await reloadPermissions()
        // The saved servers, with their cached tool lists. No server is started.
        await prepareMCP()
        await refreshChatList()
        sweepLeftovers()
        // The added places load before the first scan, so their models are listed (or offline) from the start.
        await loadLocationsIfNeeded()
        // The terminal client gives up after 15 s: its socket opens when the first scan is done or after `controlServerDelay`,
        // whichever comes first, and once.
        var controlServerStarted = false
        let timer = Task { [self, delay = controlServerDelay] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, !controlServerStarted else { return }
            controlServerStarted = true
            startControlServer()
        }
        await refreshModels()
        timer.cancel()
        if !controlServerStarted {
            controlServerStarted = true
            startControlServer()
        }
        phoneHost.start()
        await serveLoad?.value
        if serveSettings.enabled { scheduleServeReconcile() }
        await serveChain?.value
        guard let last = await settings.lastModelID, let model = models.first(where: { $0.id == last }),
              row(for: model).badge == .fits else { return }
        await select(model: model)
    }

    /// Launch housekeeping, off the main thread: partial projector and drafter downloads, and attachment folders of chats
    /// that were never saved (an image pasted into a chat that was then dropped).
    func sweepLeftovers() {
        let projectors = projectorsDirectory
        let drafters = draftersDirectory
        Task.detached(priority: .utility) {
            VerifiedDownload.removeLeftovers(in: projectors)
            VerifiedDownload.removeLeftovers(in: drafters)
        }
        // Image folders of API requests that a crash left behind. Only old ones: another Bismuth may be serving.
        let serveImages = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-serve", isDirectory: true)
        Task.detached(priority: .utility) { AppModel.sweepServeImages(root: serveImages) }
        Task { await sweepOrphanAttachments() }
        // With the switch off `start()` deletes every save.
        if keepReadChats { Task { await sweepSavedChats() } }
    }

    /// The chats that are saved, open or still being written; nil when the saved ones can't be listed, which must not read
    /// as none. Decided on the main actor, after the awaits, so a chat opened meanwhile is in it.
    func savedOrOpenChatIDs() async -> Set<UUID>? {
        let saved = await store().fileIDs()
        return saved?.union(writers.keys).union(queuedRecords.keys).union(registry.ids)
    }

    /// Deletes `Attachments/<id>` folders whose id is neither a saved chat nor a chat that is open or still being written.
    /// A folder changed since the sweep began, or within the last `recentWindow`, is a draft in use and stays.
    func sweepOrphanAttachments(recentWindow: TimeInterval = 60) async {
        let started = Date()
        let attachments = attachmentStore
        let store = await store()
        // A folder that can't be listed must not read as "no saved chats": that would delete every chat's images.
        guard let saved = await store.fileIDs() else { return }
        let folders = await Task.detached(priority: .utility) { attachments.chatIDs() }.value
        // Decided on the main actor, after the awaits: a chat opened meanwhile is kept.
        let keep = saved.union(writers.keys).union(queuedRecords.keys).union(registry.ids)
        let recent = started.addingTimeInterval(-recentWindow)
        let orphans = folders.filter { id in
            guard !keep.contains(id) else { return false }
            guard let changed = attachments.modificationDate(chatID: id) else { return true }
            return changed < recent
        }
        guard !orphans.isEmpty else { return }
        await Task.detached(priority: .utility) { for id in orphans { try? attachments.deleteAll(chatID: id) } }.value
    }

    /// A chat that was never saved (no message sent) leaves nothing behind: its attachment folder goes.
    private func discardIfUnsaved(_ session: ChatSession?) {
        guard let session, !session.isGenerating,
              !session.log.blocks.contains(where: { if case .user = $0 { true } else { false } }) else { return }
        let attachments = attachmentStore
        let id = session.id
        Task.detached(priority: .utility) { try? attachments.deleteAll(chatID: id) }
    }

    /// Stops the helper (app quit).
    /// Quit: every running reply is asked to stop and given about 2.5 s to end (partial text kept). If the helper does not answer
    /// (hung in a decode or a load), it is stopped, which ends the replies. Then every save is written (chats and settings).
    /// Idempotent: the first call starts the one shutdown, later calls (a ⌘Q during a close, the terminal's `quit`) await it.
    public func shutdown() async {
        isShuttingDown = true
        if shutdownTask == nil {
            shutdownTask = Task { @MainActor [self] in await runShutdown() }
        }
        await shutdownTask?.value
    }

    /// How long a quit gives running replies to end before the helper is stopped.
    static let replyStopLimit: Duration = .milliseconds(2500)
    /// How long a quit waits for agents' programs to close, from its start.
    static let agentCloseLimit: Duration = .milliseconds(2500)

    private func runShutdown() async {
        shutdownRuns += 1
        // What the helper gets, over both stops below, for the saved chats.
        var savingTime: Duration = .seconds(5)
        stopReadAhead()   // a read of the next prompt never delays the quit; the helper stop below ends it if it will not
        // Chats stop first: an API turn that ends must not hand the engine to a chat that is still waiting.
        let running = registry.sessions.filter(\.isGenerating)
        for session in running { session.stop(origin: .shutdown) }
        // Agents' programs end alongside the replies, within the same limit.
        let agentsDeadline = ContinuousClock.now + Self.agentCloseLimit
        endAgentCheck()
        // What an agent has written is queued for saving before its program is ended.
        for session in running where session.agent != nil { persist(session) }
        for session in registry.sessions { session.closeConversation() }
        let serving = serveHost
        stopServing()
        phoneHost.stop()
        await serving?.waitUntilIdle(within: .milliseconds(1000))
        if await !waitForReplies(within: Self.replyStopLimit) {
            for session in running {
                session.placeHeldSteers()
                persist(session)   // the partial text is queued before the helper is cut off
            }
            savingTime = await stopSavingHelper(within: savingTime)
            _ = await waitForReplies(within: .milliseconds(1000))
        }
        updateSaveRetry()
        await finishWrites()
        for id in failedRecords.keys { retrySave(id) }
        await flushSaves()
        controlServer?.stop()
        controlServer = nil
        browseSession.release()
        stopFoundServers()
        await mcp.stopAll()
        _ = await stopSavingHelper(within: savingTime)
        await finishSavedChats()
        await waitForClosedConversations(until: agentsDeadline)
        await readAhead?.task?.value   // the helper is gone, so a read ends at once
    }

    /// Opens the private socket the `bismuth` terminal command attaches to. Another Bismuth on this data directory
    /// keeps it; this one then runs without a terminal server.
    private func startControlServer() {
        guard controlServerEnabled, controlServer == nil else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: dataDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dataDirectory.path)
        let path = RemoteSocketPath.url(dataDirectory: dataDirectory, temporaryDirectory: fm.temporaryDirectory)
        let server = ControlServer(app: self, path: path, phones: pairedPhones, pairing: phonePairing, onQuit: { [weak self] in
            if let quit = self?.onQuit { quit() } else { exit(0) }
        })
        do {
            try server.start()
            controlServer = server
        } catch SocketServer.StartError.alreadyServed {
            Self.log.error("terminal server: another Bismuth serves this data directory")
        } catch {
            Self.log.error("terminal server did not start")
        }
    }

    /// Lets the control server accept phones on `listener` (the Tailscale addresses). Without a control server, this Bismuth
    /// isn't the one handling clients, so a phone listener would answer nobody.
    func attachPhoneListener(_ listener: TCPListener) throws {
        guard let controlServer else { throw PhoneHost.AttachError.noControlServer }
        try controlServer.attachListener(listener)
    }

    /// True when no reply is running any more, false when `limit` passed first.
    private func waitForReplies(within limit: Duration) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while activeReplies > 0 {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    // MARK: - Models

    /// Rescans the built-in and added places. Scans run one at a time: a call made during a scan waits for one more scan that
    /// starts after the call, and calls waiting together share it. When it returns, `models` reflects the state at the call.
    public func refreshModels() async {
        await withCheckedContinuation { continuation in
            scanWaiting.append(continuation)
            guard !scanActive else { return }
            scanActive = true
            Task { await self.runScans() }
        }
    }

    private func runScans() async {
        while !scanWaiting.isEmpty {
            let batch = scanWaiting
            scanWaiting = []
            // A scan of places that changed meanwhile is dropped and run again, so the batch gets a current list.
            while await scanOnce() == false {}
            for continuation in batch { continuation.resume() }
        }
        scanActive = false
    }

    /// Reads the saved places once, before anything scans or edits them.
    func loadLocationsIfNeeded() async {
        guard !locationsLoaded else { return }
        let loaded = await locationStore.load()
        if !locationsLoaded {
            addedLocations = loaded
            locationsLoaded = true
        }
    }

    /// One scan, published only when the places it scanned are still the current ones. Returns whether it was published.
    private func scanOnce() async -> Bool {
        await loadLocationsIfNeeded()
        let added = addedLocations
        let catalog = catalog
        let override = scanOverride
        let result = await Task.detached(priority: .utility) { override?(catalog, added) ?? catalog.scan(added: added) }.value
        for model in result.entries where settingsCache[model.id] == nil {
            settingsCache[model.id] = await settings.settings(for: model.id, info: model.info)
        }
        guard added == addedLocations else { return false }
        models = result.entries
        refreshDFlashFile()
        locationStatus = result.locations
        return true
    }

    private func store() async -> ChatStore {
        if let chatStore { return chatStore }
        let loader = chatsLoader
        let built = await Task.detached(priority: .utility) { loader() }.value
        if let chatStore { return chatStore }
        chatStore = built
        return built
    }

    public var currentModel: ModelEntry? { selectedModelID.flatMap { id in models.first { $0.id == id } } }

    private func traits(_ model: ModelEntry) -> (family: ModelFamily?, canThink: Bool) {
        if let known = familyCache[model.id] { return known }
        let family = ModelFamily.of(model)
        templateScans += 1
        let found = (family: family, canThink: templateCanThink(model.info?.chatTemplate, family: family))
        familyCache[model.id] = found
        return found
    }

    /// The model's family, worked out once per model until the list changes.
    public func family(for model: ModelEntry) -> ModelFamily? { traits(model).family }

    /// Whether the model's template can think, from the same per-model cache (never rescans the template).
    public func canThink(for model: ModelEntry) -> Bool { traits(model).canThink }

    private func resolved(_ model: ModelEntry, thinking: Bool?) -> (settings: ModelSettings, source: SamplingSource) {
        let known = traits(model)
        return RecommendedSettings.resolve(
            stored: settingsCache[model.id], info: model.info, format: model.format, family: known.family,
            budget: budget, thinking: thinking, canThink: known.canThink,
            projectorBytes: projectorFileBytes(model))
    }

    /// The settings the app uses: custom fields as saved, the rest recommended (R4). Never the raw stored value.
    public func modelSettings(for model: ModelEntry) -> ModelSettings { resolved(model, thinking: nil).settings }

    /// The same for a chosen Thinking value (the local server's request). Never save this back: it would flip the saved Thinking.
    public func modelSettings(for model: ModelEntry, thinking: Bool) -> ModelSettings { resolved(model, thinking: thinking).settings }

    public func samplingSource(for model: ModelEntry) -> SamplingSource { resolved(model, thinking: nil).source }

    /// Clears every custom flag, so the model goes back to all recommended values. Through `updateSettings`, from the stored value.
    public func useRecommended(for model: ModelEntry) {
        var stored = settingsCache[model.id] ?? ModelSettings.defaults(for: model.info)
        stored.custom = []
        updateSettings(stored, for: model)
    }

    /// The selected model's settings, nil with no model.
    public var currentSettings: ModelSettings? { currentModel.map(modelSettings(for:)) }

    /// Changes a model's settings now (the cache the badges and the next reply read) and writes them behind: about 500 ms after the
    /// last change, and at once on `flushSaves` (quit).
    public func updateSettings(_ new: ModelSettings, for model: ModelEntry) {
        settingsCache[model.id] = new
        dirtySettings[model.id] = new
        settingsDebounce?.cancel()
        let delay = settingsDebounceDelay
        settingsDebounce = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.enqueueSettingsWrite()
        }
    }

    /// Applies the saved Glass setting before `start()` has read the settings file, so the first frame is right.
    public func adoptSavedGlass(_ on: Bool) { appearance.glass = on && AppearanceStyle.glassEnabledAtLaunch }

    /// Turns the Glass setting on or off: the look changes at once and the choice is saved behind, in order with the model
    /// settings writes.
    func setGlass(_ on: Bool) {
        appearance.glass = on && AppearanceStyle.glassEnabledAtLaunch
        let previous = persistChain
        let store = settings
        persistChain = Task { [weak self] in
            await previous?.value
            do { try await store.setGlass(on) } catch {
                Self.log.error("glass setting save failed")
                await MainActor.run { self?.settingsSaveError = error.localizedDescription }
            }
        }
    }

    /// Whether chats started from now on hide their pictures from tools (read in `start()`).
    private(set) var hideToolPicturesInNewChats = false

    /// Sets it now and saves it behind, in order with the other settings writes.
    func setHideToolPicturesInNewChats(_ on: Bool) {
        hideToolPicturesInNewChats = on
        let previous = persistChain
        let store = settings
        persistChain = Task { [weak self] in
            await previous?.value
            do { try await store.setHideToolPicturesInNewChats(on) } catch {
                Self.log.error("hide-pictures setting save failed")
                await MainActor.run { self?.settingsSaveError = error.localizedDescription }
            }
        }
    }

    /// Whether what a model has read of each chat is kept on disk (read in `start()`; see `AppModel+SavedChats.swift`).
    var keepReadChats = true
    /// The size of what is kept, as last read.
    var savedChatsBytes: Int64 = 0
    @ObservationIgnored var savedChats = SavedChatsWork()

    /// Saves one setting behind the other settings writes, so a quit waits for it.
    func saveSetting(_ write: @escaping @Sendable (SettingsStore) async throws -> Void) {
        let previous = persistChain
        let store = settings
        persistChain = Task { @MainActor [weak self] in
            await previous?.value
            do { try await write(store) } catch {
                Self.log.error("setting save failed")
                self?.settingsSaveError = error.localizedDescription
            }
        }
    }

    /// Saves the switch behind the other settings writes, so a quit waits for it.
    func saveKeepReadChats(_ on: Bool) -> Task<Void, Never> {
        let previous = persistChain
        let store = settings
        let task = Task { @MainActor [weak self] in
            await previous?.value
            do { try await store.setKeepReadChats(on) } catch {
                Self.log.error("saved-chats setting save failed")
                self?.settingsSaveError = error.localizedDescription
            }
        }
        persistChain = task
        return task
    }

    /// Chains one write of whatever is dirty after the previous write, so writes stay in order.
    private func enqueueSettingsWrite() {
        let previous = persistChain
        persistChain = Task { [weak self] in
            await previous?.value
            await self?.writeDirtySettings()
        }
    }

    private func writeDirtySettings() async {
        let batch = dirtySettings
        dirtySettings = [:]
        guard !batch.isEmpty else { return }
        let store = settings
        var failure: String?
        for (id, value) in batch {
            do { try await store.update(value, for: id) } catch { failure = error.localizedDescription }
        }
        if let failure {
            Self.log.error("settings save failed")
            // Keep what could not be written so the next flush tries again.
            for (id, value) in batch where dirtySettings[id] == nil { dirtySettings[id] = value }
            settingsSaveError = failure
        } else {
            settingsSaveError = nil
        }
    }

    public func verdict(for model: ModelEntry) -> FitVerdict? {
        guard let info = model.info, model.unavailableReason == nil else { return nil }
        let s = modelSettings(for: model)
        return FitEstimator.verdict(fitEstimate(info, model, s), budget: budget)
    }

    func fitEstimate(_ info: GGUFInfo, _ model: ModelEntry, _ s: ModelSettings) -> MemoryEstimate {
        var estimate = model.format == .mlx ? FitEstimator.estimateMLX(info, contextLength: s.contextLength)
            : FitEstimator.estimate(info, contextLength: s.contextLength, kvCache: s.kvCache)
        let projector = projectorFileBytes(model)
        estimate.addProjector(fileBytes: projector)
        return estimate
    }

    /// The size of the model's vision projector file, 0 when it has none or the file is gone; read once per file.
    func projectorFileBytes(_ model: ModelEntry) -> UInt64 {
        guard let url = model.projectorURL else { return 0 }
        if let known = projectorSizes[url] { return known }
        let size = ModelCatalog.fileBytes(at: url)
        projectorSizes[url] = size
        return size
    }

    /// The helper that runs this model: the GGUF engine, or the MLX one (nil when this build has none).
    func engineExecutable(for model: ModelEntry) -> URL? {
        model.format == .mlx ? mlxEngine : engine.defaultExecutable
    }

    /// The memory this model needs at its settings, nil with no GGUF info.
    public func estimate(for model: ModelEntry) -> MemoryEstimate? {
        guard let info = model.info else { return nil }
        let s = modelSettings(for: model)
        return fitEstimate(info, model, s)
    }

    /// The memory the loaded model takes, from what it was loaded with; its settings may have changed since.
    var loadedEstimate: MemoryEstimate? {
        guard let params = loadedParams, let model = models.first(where: { $0.id == loadedModelID }),
              let info = model.info else { return nil }
        var settings = modelSettings(for: model)
        settings.contextLength = params.contextLength
        settings.kvCache = params.kvCache
        return fitEstimate(info, model, settings)
    }

    /// Why a model cannot be chosen or used right now, nil when it can: offline, or a part of a split model is missing.
    func unavailableReason(_ model: ModelEntry) -> String? {
        if model.isOffline { return Self.offlineReason }
        if model.format == .mlx, mlxEngine == nil { return Self.noMLXEngineReason }
        return model.unavailableReason
    }

    public func row(for model: ModelEntry) -> ModelRow {
        if let reason = unavailableReason(model) { return ModelRow(badge: .offline, disabledReason: reason) }
        switch verdict(for: model) {
        case nil: return ModelRow()
        case .fits?: return ModelRow(badge: .fits)
        case .fitsIfLimitRaised(let mb)?: return ModelRow(badge: .needsLimit, requiredMB: mb)
        case .tooBig?: return ModelRow(badge: .tooBig, disabledReason: Self.tooBigReason)
        }
    }

    /// Reads the system's limits again, after the user raised the GPU limit.
    public func recheckBudget() {
        if let budgetProvider { budget = budgetProvider() }
    }

    var canRecheckBudget: Bool { budgetProvider != nil }

    /// A tap on a picker row: a model that needs the limit raised opens the sheet; one that cannot run does nothing.
    public func choose(_ model: ModelEntry) async {
        let row = row(for: model)
        guard row.disabledReason == nil else { return }
        pickerOpen = false
        if let mb = row.requiredMB {
            limitPrompt = LimitPrompt(model: model, requiredMB: mb)
            return
        }
        leaveAgentChat()
        await select(model: model)
    }

    /// Unloads what is loaded and loads `model` with its settings. The chat stays; the next reply uses this model.
    /// Every reply that is generating, in any chat, is stopped first (partial text kept, and a "Stopped: the model changed."
    /// notice in each). An offline or too-big model is refused.
    /// Idle chats with a queue send it when the last switch in flight ends.
    public func select(model: ModelEntry) async {
        activeSwitches += 1
        await switchTo(model)
        activeSwitches -= 1
        // The run stops of the switches held back the queues; once the last one is over, loaded or not, they send.
        guard activeSwitches == 0 else { return }
        for session in registry.sessions where session.agent == nil { session.drainAfterModelSwitch() }
    }

    /// Model picks that have not finished yet (a newer pick may supersede an older one while it waits).
    @ObservationIgnored private var activeSwitches = 0

    private func switchTo(_ model: ModelEntry) async {
        guard row(for: model).disabledReason == nil else { return }
        selectedModelID = model.id
        // Already loaded with the settings it would load with now, and nothing pending: nothing to do (and a reply that is
        // generating keeps going). A changed context length, KV cache or MTP switch reloads it.
        if await isCurrentlyLoaded(model) { return }
        await stopAllRunning(origin: .modelSwitch)
        // The window's load waits for the engine turn, so it never cuts off an API request that is generating or loading.
        // (Not inside runLoad/ensureLoaded: a chat run already holds the turn there.) The chat was stopped above, so it holds none.
        // A pick still waiting for the turn is superseded by this one: it leaves the line (its take returns false). One that
        // already holds the turn is loading and is left alone.
        if let older = pendingPick, turnLine.waiting.contains(where: { $0.id == older }) { turnLine.withdraw(older) }
        let holder = EngineTurnLine.Holder(id: UUID(), label: "Chat", isChat: true)
        pendingPick = holder.id
        let got = await turnLine.take(holder, atFront: true)
        if pendingPick == holder.id { pendingPick = nil }
        guard got else { return }
        pickHolds = holder.id
        defer { turnLine.release(holder.id) }
        // The wait can be long: a quit may have started (no load while the app exits), a newer pick may have superseded this
        // one, and an API load may have loaded it already.
        guard !isShuttingDown else { return }
        guard selectedModelID == model.id else { return }
        if await isCurrentlyLoaded(model) { return }
        // What a load has to say is about the local model: not for an agent chat, which a phone's pick can find on the window.
        _ = await runLoad(model, notify: current?.agent == nil ? current : nil, remember: true)
    }

    /// The name of the model a window pick is loading while it holds the engine; nil otherwise. A chat that waits behind it
    /// says so.
    var pickLoadingName: String? {
        guard let pickHolds, turnLine.current?.id == pickHolds, case .loading(let name) = loadState else { return nil }
        return name
    }

    /// The client a window model pick waits behind (its request holds the engine); nil when no pick waits. The top bar shows
    /// `Waiting for <client>…`.
    public var pickWaitingFor: String? {
        guard let id = pendingPick, turnLine.waiting.contains(where: { $0.id == id }),
              let holder = turnLine.current, !holder.isChat else { return nil }
        return holder.label
    }

    func isCurrentlyLoaded(_ model: ModelEntry) async -> Bool {
        if loadedModelID == model.id { await adoptLoadedModel(model.id) }
        guard loadedModelID == model.id, loadState == .idle, !draining, queuedLoad == nil else { return false }
        return await matchesLoadedParams(model)
    }

    /// Whether `model` would load now as what is loaded was. Whether MTP or DFlash 2 is asked for counts only once its
    /// switch has been changed (for DFlash 2 also once its file has come or gone): on its own it follows the memory limit,
    /// which moves by itself, and a reload would stop a running reply.
    private func matchesLoadedParams(_ model: ModelEntry) async -> Bool {
        guard let loadedWith else { return false }
        let s = modelSettings(for: model)
        var wanted = params(for: model, with: s)
        var loaded = loadedWith.params
        if s.mtp != loadedWith.mtpSwitch, (wanted.mtp == nil) != (loaded.mtp == nil) { return false }
        if dflashWanted(s) != loadedWith.dflashWanted, (wanted.dflash == nil) != (loaded.dflash == nil) { return false }
        // The switch for read chats reaches a loaded model by message (`chats.saving`), never by a reload.
        wanted.savedChats = nil
        loaded.savedChats = nil
        wanted.mtp = nil
        loaded.mtp = nil
        wanted.dflash = nil
        loaded.dflash = nil
        return loaded == wanted
    }

    private func dflashWanted(_ s: ModelSettings) -> Bool { s.mtp && s.dflash && dflashFilePresent }

    /// The model must be loaded before a reply: waits out a load in progress, then reloads the selected model after a crash or a
    /// failed load. Nil on success, else the message.
    func ensureLoaded(_ model: ModelEntry, notify: ChatSession?) async -> String? {
        while true {
            while draining || queuedLoad != nil {
                await withCheckedContinuation { idleWaiters.append($0) }
            }
            let target = currentModel ?? model
            if loadedModelID == target.id {
                let ready = await engine.state == .ready
                // A selection may have started during that await: decide again against the latest one.
                if draining || queuedLoad != nil || (currentModel ?? model).id != target.id { continue }
                if ready {
                    await adoptLoadedModel(target.id)
                    return nil
                }
            }
            return await runLoad(target, notify: notify, remember: true)
        }
    }

    /// The params `model.load` is sent with: the model's settings, and MTP when it fits too.
    func loadParams(for model: ModelEntry) async -> LoadParams {
        params(for: model, with: modelSettings(for: model))
    }

    private func params(for model: ModelEntry, with s: ModelSettings) -> LoadParams {
        LoadParams(path: model.fileURL.path, contextLength: s.contextLength, kvCache: s.kvCache, gpuLayers: -1,
                          projectorPath: model.projectorURL?.path, mtp: mtpParams(for: model, s),
                          dflash: dflashParams(for: model, s), savedChats: savedChatsParams(for: model))
    }

    /// MTP is asked for only when its switch is on and it fits beside the settings already chosen without it (`FitEstimator.mtpParams`).
    func mtpParams(for model: ModelEntry, _ s: ModelSettings) -> MTPParams? {
        guard s.mtp, model.format == .gguf, let source = model.mtp, let info = model.info else { return nil }
        return FitEstimator.mtpParams(info, source: source, beside: fitEstimate(info, model, s), contextLength: s.contextLength,
                                      kvCache: s.kvCache, budget: budget)
    }

    // MARK: - Image support

    /// Downloads the projector of a model that can see but has none, then (when it is the current model) reloads it
    /// with the projector, once any reply that is running has ended. Failure leaves `.failed`; a cancel clears the state.
    public func getImageSupport(for model: ModelEntry) {
        guard let known = model.knownVisionModel, projectorTasks[model.id] == nil else { return }
        projectorStates[model.id] = .downloading(0)
        let token = UUID()
        projectorTokens[model.id] = token
        let fetch = projectorFetcher
        let id = model.id
        let throttle = ProgressThrottle()
        let report: @Sendable (Double) -> Void = { [weak self] fraction in
            guard throttle.admit(fraction) else { return }
            Task { @MainActor in
                guard let self, case .downloading? = self.projectorStates[id] else { return }
                self.projectorStates[id] = .downloading(fraction)
            }
        }
        projectorTasks[id] = Task { [weak self] in
            do {
                _ = try await fetch(known, model, report)
                try Task.checkCancellation()
                await self?.projectorArrived(id, token: token)
            } catch {
                self?.projectorEnded(id, token: token, failed: !(error is CancellationError) && !Task.isCancelled)
            }
        }
    }

    /// Stops a running projector download (its partial file is removed by the download).
    public func cancelImageSupport(for model: ModelEntry) {
        projectorTasks[model.id]?.cancel()
        projectorTasks[model.id] = nil
        projectorTokens[model.id] = nil
        projectorStates[model.id] = nil
    }

    private func projectorEnded(_ id: String, token: UUID, failed: Bool) {
        guard projectorTokens[id] == token else { return }
        projectorTokens[id] = nil
        projectorTasks[id] = nil
        if failed { projectorStates[id] = .failed } else if case .downloading? = projectorStates[id] { projectorStates[id] = nil }
    }

    private func projectorArrived(_ id: String, token: UUID) async {
        await refreshModels()
        guard projectorTokens[id] == token else { return }
        projectorTokens[id] = nil
        projectorTasks[id] = nil
        projectorStates[id] = nil
        guard selectedModelID == id, models.first(where: { $0.id == id })?.projectorURL != nil else { return }
        while registry.sessions.contains(where: { $0.isGenerating && $0.agent == nil }) {
            if Task.isCancelled { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
        // The wait can last minutes: the user may have switched models meanwhile.
        guard !Task.isCancelled, selectedModelID == id, let refreshed = models.first(where: { $0.id == id }),
              refreshed.projectorURL != nil else { return }
        await select(model: refreshed)
    }

    /// Whether the current model can see images: the loaded one by its load result (a projector that failed to load leaves
    /// it text-only), otherwise by having a projector. False with no model chosen.
    var currentModelCanSee: Bool? {
        guard let model = currentModel else { return nil }
        return loadedModelID == model.id ? loadedCanSeeImages : model.canSee
    }

    /// The composer's line for an attached image: nil when the current model can see (or none is chosen). Names the first
    /// model in the library that can see; with none, it ends after "them."
    func imageNotice() -> String? {
        guard currentModelCanSee == false else { return nil }
        let base = "This model can't see images; it will get the text in them."
        guard let other = models.first(where: { $0.canSee && $0.id != selectedModelID && unavailableReason($0) == nil })
        else { return base }
        return base + " Switch to \(other.displayName) to show it the image."
    }

    final class LoadRequest {
        let model: ModelEntry
        let notify: ChatSession?
        /// A chat load keeps `lastModelID` and clears `loadedForClient`; a serve load does neither. A chat request that
        /// shares a serve load turns this on.
        var remember: Bool
        let client: String?
        var waiters: [CheckedContinuation<String?, Never>] = []
        init(model: ModelEntry, notify: ChatSession?, remember: Bool, client: String?) {
            self.model = model; self.notify = notify; self.remember = remember; self.client = client
        }
    }

    /// Latest request wins: while a load runs, a newer request replaces any queued one (the dropped one makes no engine call and
    /// answers nil), and the queue is re-read after every load.
    func runLoad(_ model: ModelEntry, notify: ChatSession?, remember: Bool, client: String? = nil) async -> String? {
        // The same model is already queued, or loading with nothing newer queued: share that load.
        if let queued = queuedLoad, queued.model.id == model.id {
            queued.remember = queued.remember || remember
            return await withCheckedContinuation { queued.waiters.append($0) }
        }
        if queuedLoad == nil, let running = inFlightLoad, running.model.id == model.id {
            running.remember = running.remember || remember
            return await withCheckedContinuation { running.waiters.append($0) }
        }
        let request = LoadRequest(model: model, notify: notify, remember: remember, client: client)
        if let dropped = queuedLoad {
            for waiter in dropped.waiters { waiter.resume(returning: nil) }
        }
        queuedLoad = request
        if !draining {
            draining = true
            Task { await self.drainLoads() }
        }
        return await withCheckedContinuation { request.waiters.append($0) }
    }

    private func drainLoads() async {
        while let request = queuedLoad {
            queuedLoad = nil
            if isShuttingDown {   // no load once the app is quitting: it could respawn the helper
                for waiter in request.waiters { waiter.resume(returning: "Bismuth is quitting.") }
                continue
            }
            inFlightLoad = request
            let result = await performLoad(request)
            inFlightLoad = nil
            for waiter in request.waiters { waiter.resume(returning: result) }
        }
        draining = false
        let waiting = idleWaiters
        idleWaiters = []
        for waiter in waiting { waiter.resume() }
    }

    private func performLoad(_ request: LoadRequest) async -> String? {
        guard !isShuttingDown else { return "Bismuth is quitting." }
        let model = request.model, notify = request.notify
        loadState = .loading(model.displayName)
        loadHistory.append(model.id)
        FrameMarkers.shared.mark(FrameMarker.loadStart)
        defer { FrameMarkers.shared.mark(FrameMarker.loadEnd) }
        do {
            guard let helper = engineExecutable(for: model) else { throw EngineError.launchFailed(Self.noMLXEngineReason) }
            if await engine.currentExecutable != helper {
                await engine.setExecutable(helper)   // the other helper and its model are gone
                loadedModelID = nil
                loadedWith = nil
            }
            let wasReady = await engine.state == .ready
            _ = try await engine.start()
            if wasReady, loadedModelID != nil { try await engine.unload() }
            loadedModelID = nil
            loadedWith = nil
            loadedImageMinTokens = 0
            loadedImageMaxTokens = Int.max
            loadedImageTokenPixels = ImagePolicy.defaultTokenPixels
            loadedMergesVideoFrames = nil
            imageCosts = [:]
            // Read once: the switch can change while the load runs.
            let chosen = modelSettings(for: model)
            let params = params(for: model, with: chosen)
            let wantsDFlash = dflashWanted(chosen)
            loadingWithDFlash = params.dflash != nil
            defer { loadingWithDFlash = false }
            let result = try await engine.load(params)
            if model.format == .gguf { await savedChatsLoaded(params) }
            loadedModelID = model.id
            loadedWith = (params, chosen.mtp, wantsDFlash)
            loadedDrafting = LoadedDrafting(givenDFlash: params.dflash != nil, dflashActive: result.dflashActive,
                                            mtpActive: result.mtpActive)
            loadedToolFormat = result.toolFormat
            loadedContextLength = result.contextLength
            loadedCanSeeImages = result.canSeeImages
            loadedImageMinTokens = result.imageMinTokens ?? 0
            loadedImageMaxTokens = result.imageMaxTokens ?? Int.max
            loadedImageTokenPixels = result.imageTokenPixels ?? ImagePolicy.defaultTokenPixels
            loadedMergesVideoFrames = result.mergesVideoFrames
            imageCosts = [:]
            loadedOpensThinking = result.opensThinking
            loadState = .idle
            // A chat load (even one that joined a serve load) is the window's choice; a serve load keeps it.
            if request.remember {
                loadedForClient = nil
                try? await settings.setLastModelID(model.id)
            } else {
                loadedForClient = model.id == selectedModelID ? nil : request.client
            }
            if result.chatTemplateFallback { notify?.noteTemplateFallback() }
            return nil
        } catch {
            loadedModelID = nil
            loadedWith = nil
            loadedCanSeeImages = false
            loadedImageMinTokens = 0
            loadedImageMaxTokens = Int.max
            loadedImageTokenPixels = ImagePolicy.defaultTokenPixels
            loadedMergesVideoFrames = nil
            imageCosts = [:]
            loadedOpensThinking = false
            loadedForClient = nil
            let message = "Couldn't load \(model.displayName): \(Self.describe(error))"
            loadState = .failed(message)
            Self.log.error("model load failed")
            return message
        }
    }

    /// The engine could not load the projector on the first image: the loaded model goes text-only until it is loaded again.
    func projectorFailedToLoad() {
        loadedCanSeeImages = false
    }

    /// The helper died: whatever was loaded is gone.
    func engineDidStop() {
        loadedCanSeeImages = false
        loadedImageMinTokens = 0
        loadedImageMaxTokens = Int.max
        loadedImageTokenPixels = ImagePolicy.defaultTokenPixels
        loadedMergesVideoFrames = nil
        imageCosts = [:]
        loadedForClient = nil
        loadedModelID = nil
        loadedWith = nil
        loadState = .idle
    }

    static func describe(_ error: any Error) -> String {
        switch error as? EngineError {
        case .crashed(let reason)?: reason.isEmpty ? "the engine stopped" : reason
        case .rpc(let rpc)?: rpc.message
        case .launchFailed(let message)?: message
        case .restartLimit?: "the engine keeps stopping; Bismuth will try again in a few minutes"
        default: "\(error)"
        }
    }

    // MARK: - Autopilot

    /// The dev hook (BISMUTH_AUTOPILOT_*): selects the model, starts a new chat, sends the prompt and waits for the reply to end and be
    /// saved. True when the reply holds assistant text. Logs each step to stderr, never any content.
    public func runAutopilot(_ config: AutopilotConfig) async -> Bool {
        func step(_ text: String) { FileHandle.standardError.write(Data("autopilot: \(text)\n".utf8)) }
        guard let model = config.pick(from: models) else { step("model not found"); return false }
        step("selecting model")
        await select(model: model)
        guard loadedModelID == model.id else { step("model did not load"); return false }
        newChat()
        step("sending prompt")
        guard let session = current else { return false }
        session.send(config.prompt)
        var pasteTask: Task<Void, Never>?
        if let path = config.image {
            pasteTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                let data = await Task.detached { try? Data(contentsOf: URL(fileURLWithPath: path)) }.value
                guard let data else { step("image unreadable"); return }
                let start = ContinuousClock.now
                func elapsedMs() -> Int {
                    let e = start.duration(to: .now).components
                    return Int(e.seconds * 1000 + e.attoseconds / 1_000_000_000_000_000)
                }
                step("pasting image while \(session.isGenerating ? "streaming" : "idle")")
                let composer = session.ui.composer
                composer.attach(data: data, typeHint: "public.png", name: "Screenshot")
                var chip = false
                while composer.isBusy || composer.attachments.isEmpty {
                    if !chip, composer.attachments.count == 1 { chip = true; step("chip added after \(elapsedMs()) ms, still generating: \(session.isGenerating)") }
                    try? await Task.sleep(for: .milliseconds(5))
                }
                step("text read after \(elapsedMs()) ms, still generating: \(session.isGenerating)")
            }
        }
        while session.isGenerating { try? await Task.sleep(for: .milliseconds(50)) }
        await pasteTask?.value
        await flushSaves()
        let replied = session.log.blocks.contains { if case .assistantText(_, let text, _) = $0 { !text.isEmpty } else { false } }
        step(replied ? "reply finished" : "no reply")
        return replied
    }

    // MARK: - Chats

    /// Reloads the sidebar's list. `chatsChanged` is false when only the search changed, not the saved chats.
    public func refreshChatList(chatsChanged: Bool = true) async {
        if chatsChanged { chatsRevision += 1 }
        listGeneration += 1
        let generation = listGeneration
        let query = searchText
        let store = await store()
        let found = query.isEmpty ? await store.list() : await store.search(query)
        let unreadable = await store.unreadableCount
        if generation == listGeneration {
            chatList = found.map(shownChats.shown)
            listQuery = query
            unreadableChatCount = unreadable
        }
    }

    /// Every saved chat, newest first, whatever the sidebar's search shows (the terminal lists all of them).
    func allChats() async -> [ChatSummary] { await store().list().map(shownChats.shown) }

    /// A fresh chat for the window; an open chat with nothing in it is reused. The chat it replaces keeps running if it
    /// has a reply going.
    public func newChat() {
        if let current, current.log.blocks.isEmpty, !current.isGenerating, !current.holdsUnsentInput {
            current.setAgent(nil)   // a new chat is always a local one, at the default level
            current.permissionLevel = nil
            draftRows.removeAll { $0.id == current.id }   // its words are gone
            return
        }
        let previous = current
        current = newSession(by: .window)
        if let previous { release(previous.id, by: .window) }
    }

    /// Opens a saved chat in the window. A chat that is live (running, or open on a phone) is the same session.
    public func open(_ id: UUID) async {
        retrySave(id)
        guard current?.id != id else { return }
        guard let session = await holdSession(id, by: .window) else { return }
        // Another open may have landed during the wait.
        if current?.id == id { return }
        let previous = current
        current = session
        if let previous { release(previous.id, by: .window) }
        if session.agent != nil { Task { await refreshAgents() } }
    }

    /// The live session of a chat for `holder` (it is kept open until released), else the chat loaded from the store. Nil
    /// when the chat is not saved.
    func holdSession(_ id: UUID, by holder: SessionHolder) async -> ChatSession? {
        retrySave(id)
        if let live = registry.hold(id, by: holder) { return live }
        // A save of this chat still being written must land before it is read back.
        await writers[id]?.value
        if let live = registry.hold(id, by: holder) { return live }
        guard let record = try? await store().load(id) else { return nil }
        // Deleted while it was being read: it must not come back for this holder.
        guard !discarded.contains(id) else { return nil }
        // Loaded while another holder loaded it too: the first one in stays.
        if let live = registry.hold(id, by: holder) { return live }
        let session = ChatSession(record: record, app: self)
        registry.add(session, heldBy: holder)
        return session
    }

    /// A new chat held by `holder`.
    func newSession(by holder: SessionHolder) -> ChatSession {
        let session = ChatSession(app: self)
        registry.add(session, heldBy: holder)
        return session
    }

    /// `holder` no longer has the chat open. The session stays while it is held elsewhere or its reply runs.
    func release(_ id: UUID, by holder: SessionHolder) {
        guard let session = registry.release(id, by: holder) else { return }
        dropIfUnneeded(session)
    }

    /// Puts back in the queue what `holder` took to edit, in every live chat (its connection went away).
    func releaseTaken(by holder: SessionHolder) {
        for session in registry.sessions where session.queue.items.contains(where: {
            if case .taken(let taker, _) = $0.state { taker == holder } else { false }
        }) {
            session.releaseTaken(by: holder)
        }
    }

    /// Releases every chat `holder` has open (a phone disconnected).
    func releaseAll(heldBy holder: SessionHolder) {
        for id in registry.releaseAll(heldBy: holder) {
            if let session = registry.session(id) { dropIfUnneeded(session) }
        }
    }

    /// A session nobody holds and that is not generating ends its agent's program. It is then dropped, unless it has
    /// something that is nowhere else: a save that is not done or failed, or input not sent. A chat with nothing sent
    /// leaves nothing behind.
    private func dropIfUnneeded(_ session: ChatSession) {
        guard registry.session(session.id) === session else { return }
        noteDraftRow(session)
        // A queue with messages in it keeps the session live: it still has them to send.
        guard !registry.isHeld(session.id), !session.isGenerating, session.queue.isEmpty else { return }
        session.closeConversation()
        guard writers[session.id] == nil, failedRecords[session.id] == nil, !session.holdsUnsentInput else { return }
        registry.remove(session.id)
        discardIfUnsaved(session)
    }

    /// A session's queue changed or was drained: one nobody holds goes once its queue is empty and it is idle.
    func queueChanged(_ session: ChatSession) { dropIfUnneeded(session) }

    /// What a Stop in a chat list does: stops the chat's reply, wherever the chat is open.
    func stopReply(in chatID: UUID) { registry.session(chatID)?.stop() }

    /// Stops every running reply and waits for each to end. A run stopped by a model switch writes its own "Stopped: the
    /// model changed." notice as it ends, while its session is still live.
    private func stopAllRunning(origin: ChatSession.StopOrigin) async {
        // Another local model says nothing to an agent's reply.
        let running = registry.sessions.filter { $0.isGenerating && (origin != .modelSwitch || $0.agent == nil) }
        for session in running { session.stop(origin: origin) }
        for session in running { await session.stopAndWait(origin: origin) }
    }

    static let modelChangedNotice = "Stopped: the model changed."

    /// What a live chat's row says, with the name of who it waits for.
    func rowActivity(_ session: ChatSession) -> ChatActivity {
        var activity = session.activity
        // The model's own words.
        activity.step = activity.step.map(VisibleText.label)
        // Read now, not from the stored value: the wait turns into a model's load without the chat hearing of it.
        if let working = session.working {
            activity.waits = working.wait == .otherChat
            activity.doing = working.words
            if case .loading = working.wait { activity.step = nil }
        }
        if activity.waits { activity.waitsFor = nameAhead(of: session) }
        return activity
    }

    /// Whoever is directly ahead of the chat in the engine's line.
    private func nameAhead(of session: ChatSession) -> String? {
        let ahead: EngineTurnLine.Holder?
        if let place = turnLine.waiting.firstIndex(where: { $0.id == session.turnID }) {
            ahead = place > 0 ? turnLine.waiting[place - 1] : turnLine.current
        } else {
            ahead = turnLine.current?.id == session.turnID ? nil : turnLine.current
        }
        guard let ahead else { return nil }
        return ahead.isChat ? registry.sessions.first { $0.turnID == ahead.id }?.shownTitle : ahead.label
    }

    /// How a chat shows in the list.
    func rowState(for id: UUID) -> ChatRowState {
        ChatRowState(id, running: runningChatIDs, awaitingApproval: awaitingApprovalChatIDs)
    }

    /// Queued messages are numbered across all chats, since a request names the item but not its chat.
    private var queueIDCounter = 0

    func nextQueueID() -> String {
        queueIDCounter += 1
        return "q\(queueIDCounter)"
    }

    /// Deletes a chat for good: its reply (if one is running) is stopped and waited for first, and nothing saves it afterwards.
    public func delete(_ id: UUID) async {
        discarded.insert(id)
        queuedRecords[id] = nil
        failedRecords[id] = nil
        updateSaveRetry()
        draftRows.removeAll { $0.id == id }
        // At once, and by itself: a hung helper may never let the reply end.
        let forgetting = startForgetting(id)
        let running = registry.session(id)
        // Nothing waiting in the queue may send as the stopped reply ends.
        running?.dropQueue()
        running?.ui.composer.cancelSend()
        if current?.id == id { current = newSession(by: .window) }
        let closing = running?.closeConversation()
        await running?.stopAndWait()
        // A video still being added would save its frames again after the folder is gone.
        await running?.ui.composer.cancelAllPending()
        registry.remove(id)
        replyStartTimes[id] = nil
        setReached(nil, of: id)
        await writers[id]?.value
        do { try await store().delete(id) } catch { Self.log.error("chat delete failed") }
        shownChats.forget(id)
        let snapshots = snapshotStore
        let attachments = attachmentStore
        let work = BismuthPaths.workDirectory(chatID: id, environment: ["BISMUTH_DATA_DIR": dataDirectory.path])
        await Task.detached {
            snapshots.deleteAll(chatID: id)
            try? attachments.deleteAll(chatID: id)
            try? FileManager.default.removeItem(at: work)
        }.value
        saveFailedChatIDs.remove(id)
        await refreshChatList()   // the row goes without waiting for the helper
        await closing?.value
        await forgetting.value
    }

    /// Remembers what the engine counted for the images of a chat generate; ignored unless there is one count per path.
    func noteImageCosts(paths: [String], tokens: [Int]?) {
        guard let tokens, tokens.count == paths.count else { return }
        for (path, count) in zip(paths, tokens) { imageCosts[path] = count }
    }

    /// Remembers what the engine counted for the video moments of a chat generate, by each moment's first frame path; ignored
    /// unless there is one count per moment.
    func noteMomentCosts(paths: [String], tokens: [Int]?) {
        noteImageCosts(paths: paths, tokens: tokens)
    }

    /// What pictures cost the loaded model: the projector's minimum and the engine's counts.
    var currentImageCosts: ImageCosts {
        ImageCosts(minimum: loadedImageMinTokens, measured: imageCosts, tokenPixels: loadedImageTokenPixels,
                   maximum: loadedImageMaxTokens, mergesVideoFrames: loadedMergesVideoFrames)
    }

    /// The context length images are measured against: the loaded model's, else the chosen model's setting (0 with no model).
    var imageContextLength: Int {
        loadedContextLength > 0 ? loadedContextLength : (currentSettings?.contextLength ?? 0)
    }

    /// Whether the network scope is on (the composer fetches a dropped image URL only then).
    func networkAllowed() async -> Bool { await currentPermissions().scopes.network }

    /// Writes a page snapshot off the main actor and returns its file name (nil when it could not be written).
    func saveSnapshot(_ jpeg: Data, chatID: UUID, blockID: String) async -> String? {
        let store = snapshotStore
        return await Task.detached { try? store.save(jpeg, chatID: chatID, blockID: blockID) }.value
    }

    // MARK: - Sessions

    /// Tells the helper that the chat's turn is over, so it can be saved.
    func endTurn(chatID: UUID) async {
        guard !discarded.contains(chatID) else { return }
        await engine.turnEnded(chatID: chatID)
    }

    func replyStarted(_ id: UUID) {
        activeReplies += 1
        sleepGuard.runStarted()
        replyStartTimes[id] = Date()
        runningChatIDs.insert(id)
    }

    func replyEnded(_ id: UUID) {
        activeReplies -= 1
        sleepGuard.runEnded()
        runningChatIDs.remove(id)
        awaitingApprovalChatIDs.remove(id)
        // Reply over: a chat nobody has open is saved (by the caller) and let go.
        if let session = registry.session(id) { dropIfUnneeded(session) }
    }

    /// The control server, which knows which phones are in the foreground and which connections are phones (push decisions).
    @ObservationIgnored weak var phoneProbe: ControlServer?

    /// A tool call is waiting for approval: push it to the paired phones (the rules decide). Free with no phone token paired.
    func pushApprovalNeeded(chatID: UUID, blockID: String) {
        push(.approval(chatID: chatID, blockID: blockID), startedFromPhone: false)
    }

    /// A reply ended: push how, unless it never pushes (a user Stop or a shutdown).
    func pushReplyEnded(_ session: ChatSession, outcome: ReplyOutcome) {
        guard let kind = outcome.pushKind(chatID: session.id) else { return }
        push(kind, startedFromPhone: session.startedFromPhone)
    }

    private func push(_ kind: PushKind, startedFromPhone: Bool) {
        let host = phoneHost
        guard host.isOn, host.phones.phones.contains(where: { $0.pushToken != nil }) else { return }
        let foreground = phoneProbe?.foregroundPhones ?? [:]
        let sender: PushSender = host.push
        Task { await sender.notify(kind, startedFromPhone: startedFromPhone, foregroundPhones: foreground) }
    }

    func approvalsChanged(_ id: UUID, waiting: Bool) {
        if waiting { awaitingApprovalChatIDs.insert(id) } else { awaitingApprovalChatIDs.remove(id) }
    }

    /// Saves a chat: the snapshot is taken now, encoded and written by the store off the main actor. Saves of one chat are written
    /// in order, and only the newest waiting snapshot is written (a burst coalesces). Called on send, about every 2 s during a
    /// reply, and when a reply ends; never per token. `updatedAt` is given when a failed save is tried again.
    func persist(_ session: ChatSession, updatedAt: Date = Date()) {
        guard !discarded.contains(session.id),
              session.log.blocks.contains(where: { if case .user = $0 { true } else { false } }) else { return }
        var record = ChatRecord(id: session.id, createdAt: session.createdAt, updatedAt: updatedAt,
                                modelID: session.lastReplyModelID,
                                // A save that works makes its notice untrue, so none is ever written.
                                blocks: session.log.blocks.filter { !ChatSession.isSaveNotice($0) }.map(StoredBlock.init))
        record.permissionLevel = session.permissionLevel
        record.agent = session.agent
        // A chat that never had a card writes none, so older builds see the same file as before.
        record.taskCard = session.cardState.history.isEmpty ? nil : session.cardState
        record.steeredUserIDs = session.log.steeredUserIDs.isEmpty ? nil : session.log.steeredUserIDs.sorted()
        record.hidesToolPictures = session.toolPicturesStartHidden == true ? true : nil
        record.times = session.log.times.isEmpty ? nil : session.log.times
        record.thinkingSeconds = session.log.thinkingSeconds.isEmpty ? nil : session.log.thinkingSeconds
        enqueue(record)
    }

    private func enqueue(_ record: ChatRecord) {
        let id = record.id
        queuedRecords[id] = record
        guard writers[id] == nil else { return }
        writers[id] = Task { [weak self] in
            await self?.drainWrites(for: id)
        }
    }

    /// Writes a chat whose last save failed again, unless something newer waits or is being written: a retry has the old
    /// time.
    private func retrySave(_ id: UUID) {
        guard let record = failedRecords[id], queuedRecords[id] == nil, writers[id] == nil else { return }
        if let session = registry.session(id) {
            persist(session, updatedAt: record.updatedAt)
        } else {
            enqueue(record)
        }
    }

    /// One task while any chat is unsaved, none otherwise. A running reply saves itself.
    private func updateSaveRetry() {
        guard !failedRecords.isEmpty, !isShuttingDown else {
            saveRetry?.cancel()
            saveRetry = nil
            return
        }
        guard saveRetry == nil else { return }
        saveRetry = Task { [weak self] in
            while let interval = self?.saveRetryInterval {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                for id in failedRecords.keys where registry.session(id)?.isGenerating != true { retrySave(id) }
            }
        }
    }

    private func drainWrites(for id: UUID) async {
        // A retry that fails again leaves the list as it was.
        var changed = false
        while let record = queuedRecords.removeValue(forKey: id) {
            guard !discarded.contains(id) else { break }
            let store = await store()
            do {
                try await beforeSave?(record)
                try await store.save(record)
                changed = true
                failedRecords[id] = nil
                noteSaved(id)
            } catch {
                guard !discarded.contains(id) else { break }
                changed = changed || failedRecords[id]?.updatedAt != record.updatedAt
                failedRecords[id] = record
                noteSaveFailed(id, error)
            }
            savesEnded[id, default: 0] += 1
            updateSaveRetry()
        }
        writers[id] = nil
        if let session = registry.session(id) { dropIfUnneeded(session) }
        if changed || discarded.contains(id) { await refreshChatList() }
        if chatList.contains(where: { $0.id == id }) { draftRows.removeAll { $0.id == id } }
    }

    /// Whether quitting now would lose something that could not be written.
    public var hasUnsavedChats: Bool { !failedRecords.isEmpty }

    /// Tries the failed saves once more and says how many chats still can't be saved.
    func saveFailedChatsAgain() async -> Int {
        guard hasUnsavedChats else { return 0 }
        await finishWrites()
        for id in failedRecords.keys { retrySave(id) }
        await finishWrites()
        return failedRecords.count
    }

    private func finishWrites() async {
        while let writer = writers.values.first { await writer.value }
    }

    /// Waits for the saves of one chat that are pending now: not for later ones, and no longer once a reply is running.
    func finishSaving(_ session: ChatSession) async {
        let id = session.id
        // The one being written and the one queued behind it, at most.
        let last = savesEnded[id, default: 0] + (queuedRecords[id] == nil ? 1 : 2)
        while writers[id] != nil, savesEnded[id, default: 0] < last, !session.isGenerating {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// The chats, with every save of `session` that was pending when they were asked for. A save that ends or begins while
    /// the list is read means reading it again, a few times at most.
    func allChats(afterSaving session: ChatSession) async -> [ChatSummary] {
        let id = session.id
        var chats: [ChatSummary] = []
        for _ in 0..<3 {
            await finishSaving(session)
            let ended = savesEnded[id]
            chats = await allChats()
            if session.isGenerating || (writers[id] == nil && savesEnded[id] == ended) { break }
        }
        return chats
    }

    private func noteSaved(_ id: UUID) {
        if saveFailedChatIDs.contains(id) { saveFailedChatIDs.remove(id) }
        sessionFor(id)?.saveSucceeded()
    }

    func noteSaveFailed(_ id: UUID, _ error: any Error) {
        Self.log.error("chat save failed")
        // Written only on a change: the list is drawn again for each write.
        if !saveFailedChatIDs.contains(id) { saveFailedChatIDs.insert(id) }
        sessionFor(id)?.saveFailed(reason: error.localizedDescription, newerWaits: queuedRecords[id] != nil)
    }

    /// The live session of a chat (open anywhere, or running), if any.
    func sessionFor(_ id: UUID) -> ChatSession? { registry.session(id) }

    /// Waits for every save started so far, chats and settings (tests, and quit).
    public func flushSaves() async {
        await finishWrites()
        settingsDebounce?.cancel()
        settingsDebounce = nil
        await flushPermissionWrites()
        await flushMCP()
        await flushServe()
        enqueueSettingsWrite()
        await persistChain?.value
    }

    // MARK: - Permissions

    /// Takes the store's settings into the copy Settings shows (after writes settle).
    public func reloadPermissions() async {
        let edits = permissionEdits
        await flushPermissionWrites()
        let stored = await permissions.settings
        // An edit made while the store was read, or one that could not be written, is newer than the store's copy.
        if pendingPermissions == nil, permissionEdits == edits { permissionSettings = stored }
    }

    /// Changes the permission settings now (the copy Settings shows) and writes them behind: about 300 ms after the last
    /// change, and at once when a reply reads them or on `flushSaves`.
    public func updatePermissions(_ change: (inout PermissionSettings) -> Void) {
        var next = permissionSettings
        change(&next)
        guard next != permissionSettings else { return }
        permissionSettings = next
        permissionEdits += 1
        pendingPermissions = next
        permissionsDebounce?.cancel()
        let delay = permissionsDebounceDelay
        permissionsDebounce = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.flushPermissionWrites()
        }
    }

    // MARK: - MCP settings

    /// Changes the MCP settings now (the copy Settings shows) and writes them behind: about 300 ms after the last change,
    /// and at once on `flushMCP` or `flushSaves`. After the write the manager applies them, which lists the tools of a
    /// server that was added or switched on.
    public func updateMCP(_ change: @escaping (inout MCPSettings) -> Void) {
        // Before mcp.json has loaded an edit may be a no-op on the placeholder settings yet matter on the stored ones
        // (an Enable for a found server saved in an earlier run), so it is always queued.
        if !mcpLoaded { mcpQueuedEdits.append(change) }
        var next = mcpSettings
        change(&next)
        guard next != mcpSettings else { return }
        let old = mcpSettings
        mcpSettings = next
        guard mcpLoaded else { return }
        scheduleMCPWrite(next)
        foundSettingsChanged(old: old, new: next)
    }

    private func scheduleMCPWrite(_ next: MCPSettings) {
        pendingMCP = next
        mcpDebounce?.cancel()
        let delay = mcpDebounceDelay
        mcpDebounce = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.flushMCP()
        }
    }

    private func loadMCPSettings() async {
        let stored = await mcpStore.load()
        // Found servers saved as enabled are adopted without starting; an Enable queued before this load is not.
        found.adoptable = Set(stored.found.filter(\.enabled).map(\.id))
        var next = stored
        for edit in mcpQueuedEdits { edit(&next) }
        mcpQueuedEdits = []
        mcpLoaded = true
        mcpSettings = next
        if next != stored { scheduleMCPWrite(next) }
    }

    /// Writes the MCP edit waiting, after any write already running, and hands it to the manager.
    public func flushMCP() async {
        await mcpLoad?.value
        mcpDebounce?.cancel()
        mcpDebounce = nil
        let previous = mcpChain
        let task = Task { [weak self] in
            await previous?.value
            await self?.writePendingMCP()
        }
        mcpChain = task
        await task.value
    }

    private func writePendingMCP() async {
        guard let batch = pendingMCP else { return }
        pendingMCP = nil
        do {
            try await mcpStore.save(batch)
            mcpSaveError = nil
        } catch {
            mcpSaveError = error.localizedDescription
        }
        // The manager follows the edit even when the file could not be written: Settings shows what runs.
        mcp.apply(effectiveMCP(batch), scopes: permissionSettings.scopes)
    }

    /// What `addImportedMCPServers` did: the ids it added and, when a secret could not be stored, why a server was left out.
    struct MCPImportResult {
        var added: Set<UUID> = []
        var failure: String?
    }

    /// Writes the secrets of servers the user confirmed, then adds them. A server whose id or name is already in the
    /// settings is skipped (a retry after a partial failure adds nothing twice). A server whose secrets cannot all be
    /// stored is not added, and its secrets are removed again.
    @discardableResult
    func addImportedMCPServers(_ servers: [MCPImportedServer], copiedFrom: UUID? = nil) -> MCPImportResult {
        var result = MCPImportResult()
        var ids = Set(mcpSettings.servers.map(\.id)), names = Set(mcpSettings.servers.map(\.name))
        var added: [MCPServerConfig] = []
        for server in servers {
            let config = server.config
            if ids.contains(config.id) || names.contains(config.name) { continue }
            do {
                for (account, value) in server.secrets { try secrets.set(value, for: account) }
                added.append(config)
                ids.insert(config.id)
                names.insert(config.name)
                result.added.insert(config.id)
            } catch {
                result.failure = "Couldn\u{2019}t store the secrets for \(config.name): \(error.localizedDescription)"
                for account in server.secrets.keys { try? secrets.remove(account) }
            }
        }
        if !added.isEmpty {
            let copyID = added.first?.id
            updateMCP { settings in
                settings.servers.append(contentsOf: added)
                // "Make a copy": the found server is switched off and hidden while its copy exists, in this same edit.
                if let copiedFrom, let copyID, let index = settings.found.firstIndex(where: { $0.id == copiedFrom }) {
                    settings.found[index].enabled = false
                    settings.found[index].copiedTo = copyID
                }
            }
        }
        return result
    }

    /// Stops a server, then removes it with its Keychain items and state folder, and the rules kept for it. The stop
    /// comes first so nothing the server or a listing does can bring the folder back. The folder is moved aside here and
    /// deleted in the background; the settings edit itself only drops the entry.
    func removeMCPServer(_ id: UUID) async {
        guard let server = mcpSettings.servers.first(where: { $0.id == id }) else { return }
        let name = server.name
        await mcp.stopAndWait(id)
        // A found server with this name (the one this was copied from) keeps the tool cache and the rules.
        let sharedWithFound = mcpSettings.found.contains { $0.name == name }
        if sharedWithFound {
            for account in server.secretAccounts { try? secrets.remove(account) }
        } else {
            MCPSettings.discardState(of: server, secrets: secrets, dataDirectory: dataDirectory)
        }
        updateMCP { $0.removeServer(id: id) }
        let key = PermissionSettings.serverRuleKey(name)
        if !sharedWithFound {
            updatePermissions { settings in
                for rule in settings.rules.keys where rule == key || rule.hasPrefix(key + "/") { settings.rules[rule] = nil }
            }
        }
        await flushMCP()
    }

    /// The settings the next decision reads: edits still waiting are written first, and the copy Settings shows (which
    /// includes any edit that could not be written) is what the decision uses.
    func currentPermissions() async -> PermissionSettings {
        await flushPermissionWrites()
        return permissionSettings
    }

    /// Remembers "always allow" for a tool (a chat approval) and shows it in Settings.
    func addAlwaysRule(for spec: ToolSpec) async { await addAlwaysRule(for: spec.ruleKey) }

    /// The same by rule key (the tool's name, or `mcp:<server>/<tool>`).
    func addAlwaysRule(for key: String) async {
        updatePermissions { $0.rules[key] = .always }   // before any await, so a later edit starts from it
        await flushPermissionWrites()
    }

    /// The built-in tools and the MCP tools the manager has switched on, in that order.
    func buildTools() -> ToolRegistry {
        let handles = mcp.tools()
        guard !handles.isEmpty else { return builtinTools }
        let reserved = Set(builtinTools.specs.map(\.name)).union([TaskUpdate.spec.name, Recall.spec.name, "find_tools"])
        let mcpTools = MCPTool.tools(handles, reserved: reserved, manager: mcp, snapshots: snapshotStore,
                                     canSeeImages: { [weak self] in await self?.loadedCanSeeImages ?? false })
        return builtinTools.adding(mcpTools)
    }

    /// Writes the edit waiting, after any write already running, so writes stay in order.
    private func flushPermissionWrites() async {
        permissionsDebounce?.cancel()
        permissionsDebounce = nil
        let previous = permissionsChain
        let task = Task { [weak self] in
            await previous?.value
            await self?.writePendingPermissions()
        }
        permissionsChain = task
        await task.value
    }

    private func writePendingPermissions() async {
        guard let batch = pendingPermissions else { return }
        pendingPermissions = nil
        do {
            try await permissions.update(batch)
            permissionsSaveError = nil
        } catch {
            Self.log.error("permissions save failed")
            if pendingPermissions == nil { pendingPermissions = batch }
            permissionsSaveError = error.localizedDescription
        }
    }

    /// Runs the clear-browser-data closure the app provided and records how it went.
    public func clearBrowsingData() async {
        guard let clear = clearBrowserData else { return }
        browserDataStatus = "Clearing\u{2026}"
        do {
            try await clear()
            browserDataStatus = "Browsing data cleared."
        } catch {
            browserDataStatus = "Couldn\u{2019}t clear browsing data: \(error.localizedDescription)"
        }
    }

    /// The folders the model scan looks in by itself, home shown as `~`.
    public var builtInFolderLabels: [String] { catalog.searchedFolders.map { Self.homeLabel($0.path) } }

    /// The folders the model scan looks in, shown when no model is found (home shown as `~`): the built-in ones and the added folders.
    public var scannedFolderLabels: [String] {
        var labels = builtInFolderLabels
        for location in addedLocations where location.kind == .folder {
            let label = Self.homeLabel(location.path)
            if !labels.contains(label) { labels.append(label) }
        }
        return labels
    }

    static func homeLabel(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}

/// The settings the web tools read from any thread: the search engine and the browser's data store. `AppModel` keeps it
/// equal to `permissionSettings`, so a tool never hops to the main actor to read them.
final class BrowseSettingsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var engine: SearchEngine
    private var store: UUID

    init(_ settings: PermissionSettings) {
        engine = settings.searchEngine
        store = settings.browserDataStoreID
    }

    var searchEngine: SearchEngine { lock.withLock { engine } }
    var dataStoreID: UUID { lock.withLock { store } }

    func update(from settings: PermissionSettings) {
        lock.withLock {
            engine = settings.searchEngine
            store = settings.browserDataStoreID
        }
    }
}


/// Lets a download's progress through to the main actor only when it grew by 0.5% or 100 ms passed; the final value always.
final class ProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var lastFraction = -1.0
    private var lastTime: ContinuousClock.Instant?

    func admit(_ fraction: Double, now: ContinuousClock.Instant = .now) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let final = fraction >= 1
        if !final, let lastTime, fraction - lastFraction < 0.005, now - lastTime < .milliseconds(100) { return false }
        lastFraction = fraction
        lastTime = now
        return true
    }
}
