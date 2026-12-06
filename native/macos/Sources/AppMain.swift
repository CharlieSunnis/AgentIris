import AppKit
import Combine
import ServiceManagement
import SwiftUI

// MARK: - Unified Multi-Agent View Model

enum AgentRowKind {
    case hookIntegration(installed: Bool, detected: Bool)
    case workbuddyDesktop(enabled: Bool, detected: Bool)
    case dynamicExternal
}

struct AgentRowModel: Identifiable {
    let id: String
    let name: String
    let kind: AgentRowKind
    let activeState: AgentLightState
    let sessionCount: Int
    let startedAt: Date?
    let lastUpdatedAt: Date?
    let detail: String
    let project: String
    var children: [AgentRowModel] = []

    var isActive: Bool { activeState != .idle }

    var anyActive: Bool {
        isActive || children.contains(where: { $0.isActive })
    }

    var effectivePriority: Int {
        children.reduce(activeState.priority) { max($0, $1.activeState.priority) }
    }

    var newestActivityDate: Date {
        children.reduce(lastUpdatedAt ?? .distantPast) { max($0, $1.lastUpdatedAt ?? .distantPast) }
    }

    var anyConnected: Bool {
        isConnected || children.contains(where: { $0.isConnected })
    }

    var groupHighlightColor: Color {
        var best: AgentRowModel = self
        for c in children where c.activeState.priority > best.activeState.priority {
            best = c
        }
        return best.statusColor
    }

    var isConnected: Bool {
        switch kind {
        case .hookIntegration(let installed, _): return installed
        case .workbuddyDesktop(let enabled, _): return enabled
        case .dynamicExternal: return true
        }
    }

    /// Short status label without trailing clock (so the live Apple-style rolling timer renders alongside it).
    var statusLabelOnly: String {
        if isActive {
            return activeState.displayName
        }
        switch kind {
        case .hookIntegration(let installed, let detected):
            if installed { return L10n.tr("空闲", "Idle") }
            return detected
                ? L10n.tr("已检测 · 未接入", "Detected · Not connected")
                : L10n.tr("未检测到", "Not detected")
        case .workbuddyDesktop(let enabled, let detected):
            if !detected { return L10n.tr("未检测到", "Not detected") }
            return enabled ? L10n.tr("空闲", "Idle") : L10n.tr("已关闭检测", "Monitoring off")
        case .dynamicExternal:
            return L10n.tr("空闲", "Idle")
        }
    }

    /// Live elapsed clock string (`00:42` or `1:03:12`) for Apple Timer numeric-flip display.
    func liveTimerText(now: Date) -> String? {
        guard isActive else { return nil }
        switch activeState {
        case .working, .waiting:
            guard let start = startedAt ?? lastUpdatedAt else { return nil }
            return Self.formatClockTimer(since: start, now: now)
        case .stalled:
            guard let updated = lastUpdatedAt else { return nil }
            return Self.formatClockTimer(since: updated, now: now)
        case .done, .error, .idle:
            return nil
        }
    }

    static func formatClockTimer(since start: Date, now: Date) -> String {
        let sec = max(0, Int(now.timeIntervalSince(start)))
        if sec >= 3600 {
            return String(format: "%d:%02d:%02d", sec / 3600, (sec % 3600) / 60, sec % 60)
        }
        return String(format: "%02d:%02d", sec / 60, sec % 60)
    }

    var statusColor: Color {
        if isActive {
            switch activeState {
            case .working:
                return Color(red: 0.16, green: 0.89, blue: 0.36)
            case .waiting:
                return Color(red: 1.00, green: 0.72, blue: 0.16)
            case .done:
                return Color(red: 0.22, green: 0.84, blue: 0.76)
            case .error:
                return Color(red: 1.00, green: 0.36, blue: 0.32)
            case .stalled:
                return Color(red: 1.00, green: 0.54, blue: 0.04)
            case .idle:
                return .secondary
            }
        }
        return isConnected ? Color.secondary : Color.secondary.opacity(0.65)
    }
}

// MARK: - Navigation & Menu Bar Appearance Models

enum PopoverPage: Hashable {
    case main
    case appearance
    case patternEditor
    case alerts
    case behavior
    case relay
    case relayTimeline
    case history
}

enum MenuBarStyle: String, CaseIterable, Identifiable {
    case dotOnly
    case dotAndCount
    case dotAndTimer

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dotOnly: return L10n.tr("极简光点", "Dot Only")
        case .dotAndCount: return L10n.tr("光点+计数", "Dot + Count")
        case .dotAndTimer: return L10n.tr("光点+计时", "Dot + Timer")
        }
    }

    var previewBadge: String {
        switch self {
        case .dotOnly: return "●"
        case .dotAndCount: return "● 2"
        case .dotAndTimer: return "● 03:42"
        }
    }
}

// MARK: - Isolated High-Frequency UI State

/// Isolated 1Hz clock state so ticking timers only re-render tiny timer pills, never the full popover.
final class PopoverClockState: ObservableObject {
    @Published var now: Date = Date()
}

/// Isolated LED optical state so two-phase fade animations only re-render the orb & ambient glow.
final class PopoverLedVisualState: ObservableObject {
    @Published var color: MagSafeColor = .system
    @Published var opacity: Double = 0.38
}

/// Isolated pointer hover state so moving the mouse never re-runs `buildAgentRows()` or redraws the panel.
final class PopoverHoverState: ObservableObject {
    @Published var agentId: String?
    @Published var tileId: String?
}

// MARK: - App Controller

final class AppController: ObservableObject {
    let engine = AgentStateEngine()
    let driver = MagSafeDriver()
    let integrations = AgentIntegrationManager()
    let patternStore = PatternStore.shared
    let patternEditor: PatternEditorController
    let phoneNotifier = NativePhoneNotifier()
    let desktopAlerts = DesktopAlertController()
    let quiet = QuietModeController()
    let edgeIris = EdgeIrisOverlayController()
    let history = ActivityHistoryStore()
    let shortcuts = ShortcutsAndCLIController()
    let relay = AgentRelayController()
    let updateChecker = ReleaseUpdateChecker()
    let server: LocalHookServer
    let workbuddyProbe: WorkBuddyDesktopProbe

    @Published var workbuddyDesktopInstalled: Bool = false
    @Published var workbuddyProbeEnabled: Bool = true {
        didSet {
            UserDefaults.standard.set(workbuddyProbeEnabled, forKey: "agentiris.workbuddyProbe")
            if workbuddyProbeEnabled && workbuddyDesktopInstalled {
                workbuddyProbe.start()
            } else {
                workbuddyProbe.stop()
                engine.report(agent: "workbuddy-desktop", state: .idle, sessionId: "desktop")
            }
        }
    }
    @Published var menuBarStyle: MenuBarStyle {
        didSet {
            UserDefaults.standard.set(menuBarStyle.rawValue, forKey: "agentiris.menuBar.style")
            updateUiClockTimer()
            emitClockTick(Date())
        }
    }
    @Published var autoStart: Bool = false
    @Published var toastMessage: String?
    @Published var workbuddyExpanded: Bool = true
    @Published var activePage: PopoverPage = .main
    @Published var isNavigatingForward: Bool = true
    @Published var panelPresented: Bool = false

    // High-frequency UI states isolated into dedicated ObservableObjects so clock ticks,
    // LED optical fades, and pointer hover never re-render the full popover or re-sort agent rows.
    let clockState = PopoverClockState()
    let ledVisualState = PopoverLedVisualState()
    let hoverState = PopoverHoverState()

    private var latestLedColor: MagSafeColor = .system
    private var ledTransitionGen: Int = 0
    private var isVisuallyLit: Bool = false
    private var popoverVisible: Bool = false
    private var patternReturnPage: PopoverPage = .appearance
    private var relayReturnPage: PopoverPage = .behavior
    private var relayTimelineReturnPage: PopoverPage = .main
    private var uiClockTimer: Timer?
    private var clockAnchorDate: Date?
    private var cancellables = Set<AnyCancellable>()
    private var didShutdown: Bool = false
    var onStatusTooltipRefresh: (() -> Void)?
    var onMasterClockTick: ((Date) -> Void)?
    var onRequestTogglePopover: (() -> Void)?
    var onRequestOpenPopover: (() -> Void)?
    var onRequestClosePopover: (() -> Void)?
    var onRequestQuit: (() -> Void)?

    init() {
        let savedStyle = UserDefaults.standard.string(forKey: "agentiris.menuBar.style") ?? ""
        self.menuBarStyle = MenuBarStyle(rawValue: savedStyle) ?? .dotOnly
        self.patternEditor = PatternEditorController(store: PatternStore.shared, driver: driver)
        self.server = LocalHookServer(engine: engine, port: 4789)
        self.workbuddyProbe = WorkBuddyDesktopProbe(engine: engine)
        self.workbuddyDesktopInstalled = WorkBuddyDesktopProbe.isInstalled()
        if let stored = UserDefaults.standard.object(forKey: "agentiris.workbuddyProbe") as? Bool {
            self.workbuddyProbeEnabled = stored
        }
        if #available(macOS 13.0, *) {
            self.autoStart = SMAppService.mainApp.status == .enabled
        }

        patternStore.onPatternsChanged = { [weak self] nextMap in
            self?.driver.reloadPatterns(nextMap)
        }
        patternEditor.onToast = { [weak self] msg in
            self?.showToast(msg)
        }
        phoneNotifier.onToast = { [weak self] msg in
            self?.showToast(msg)
        }
        desktopAlerts.onToast = { [weak self] msg in
            self?.showToast(msg)
        }
        desktopAlerts.onBannerClicked = { [weak self] agentId, project in
            self?.focusAgent(agentId: agentId, project: project, preferRunning: true)
        }
        phoneNotifier.isLidClosedProvider = { [weak self] in
            self?.driver.lidClosed ?? false
        }

        shortcuts.onTogglePopover = { [weak self] in
            self?.onRequestTogglePopover?()
        }
        shortcuts.onResetLed = { [weak self] in
            self?.engine.clearAll()
            self?.relay.dismissActiveRelay()
            self?.showToast(L10n.tr("指示灯已重置", "LED reset"))
        }
        shortcuts.onToggleSnooze = { [weak self] in
            self?.toggleQuickSnooze()
        }

        engine.onSessionRecorded = { [weak self] sessionId, agent, proj, outcome, detail, started, finished in
            self?.history.record(
                sessionId: sessionId,
                agent: agent,
                project: proj,
                outcome: outcome,
                detail: detail,
                startedAt: started,
                finishedAt: finished
            )
        }

        engine.onSessionEvent = { [weak self] session, prevState in
            guard let self else { return }
            let stallLabel = self.engine.stallThresholdLabel
            self.phoneNotifier.handleSessionEvent(
                session: session,
                previousState: prevState,
                lidClosed: self.driver.lidClosed,
                suppressedByQuiet: self.quiet.isPushSuppressed,
                stallLabel: stallLabel
            )
            self.desktopAlerts.handleSessionEvent(
                session: session,
                previousState: prevState,
                lidClosed: self.driver.lidClosed,
                suppressedByQuiet: self.quiet.isPushSuppressed,
                shouldNotifyState: self.phoneNotifier.shouldNotify(for: session.state),
                stallMinutesLabel: stallLabel
            )
        }

        server.onSnoozeRequest = { [weak self] mins in
            guard let self else { return }
            if let mins {
                self.quiet.snooze(minutes: mins)
                self.showToast(L10n.tr("已暂挂提醒 \(mins) 分钟", "Snoozed alerts for \(mins)m"))
            } else {
                self.quiet.cancelSnooze()
                self.showToast(L10n.tr("已恢复灯效与推送", "Alerts resumed"))
            }
        }
        server.onQuietToggle = { [weak self] on in
            self?.quiet.quietHoursEnabled = on
        }
        server.onRelayEvent = { [weak self] payload in
            self?.relay.handleRelayEvent(payload)
        }
        server.onRelayStatusQuery = { [weak self] in
            self?.relay.statusJSONThreadSafe() ?? #"{"ok":true}"#
        }
        server.onResetRelay = { [weak self] in
            self?.relay.dismissActiveRelay()
        }

        relay.$activeRelay
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateUiClockTimer()
            }
            .store(in: &cancellables)

        driver.liveLedColorPublisher
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] nextColor in
                self?.transitionLed(to: nextColor)
            }
            .store(in: &cancellables)

        driver.$hardwareActive
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.onStatusTooltipRefresh?()
            }
            .store(in: &cancellables)

        engine.$effectiveState
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self else { return }
                let active = state == .working || state == .waiting || state == .error || state == .stalled
                self.driver.setNoSleepForActiveTask(active)
                self.onStatusTooltipRefresh?()
                self.emitClockTick(Date())
            }
            .store(in: &cancellables)

        engine.$sessions
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let now = Date()
                self.updateUiClockTimer()
                self.onStatusTooltipRefresh?()
                self.emitClockTick(now)
            }
            .store(in: &cancellables)

        engine.onStateChange = { [weak self] state, hasManual in
            guard let self = self else { return }
            self.driver.updateState(state, forcePreview: hasManual)
            if state == .idle && self.engine.sessions.isEmpty {
                self.phoneNotifier.handleGlobalReset()
                self.desktopAlerts.clearDeliveredBanners()
            }
            self.onStatusTooltipRefresh?()
            self.emitClockTick(Date())
        }

        quiet.onSuppressionChanged = { [weak self] in
            guard let self else { return }
            self.driver.setLedMutedForQuiet(self.quiet.isLedSuppressed)
            self.edgeIris.setSuppressed(self.quiet.isLedSuppressed)
            if self.quiet.isPushSuppressed {
                self.phoneNotifier.handleSuppressionActivated()
                self.desktopAlerts.clearDeliveredBanners()
            }
            self.onStatusTooltipRefresh?()
        }
        driver.setLedMutedForQuiet(quiet.isLedSuppressed)
        edgeIris.setSuppressed(quiet.isLedSuppressed)

        driver.$lidClosed
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] closed in
                guard let self, closed else { return }
                let stallLabel = self.engine.stallThresholdLabel
                for s in self.engine.sessions
                where s.agent != "manual" && (s.state == .waiting || s.state == .error || s.state == .stalled) {
                    self.phoneNotifier.handleSessionEvent(
                        session: s,
                        previousState: nil,
                        lidClosed: true,
                        suppressedByQuiet: self.quiet.isPushSuppressed,
                        stallLabel: stallLabel
                    )
                }
            }
            .store(in: &cancellables)

        driver.onLidOpen = { [weak self] in
            self?.engine.clearDoneSessions()
            self?.phoneNotifier.handleLidOpened()
            self?.desktopAlerts.clearDeliveredBanners()
        }

        driver.onUnpluggedToBattery = { [weak self] in
            self?.showToast(L10n.tr("已切电池供电，合盖休眠已自动恢复防发烫", "Switched to battery — clamshell sleep restored for safety"))
        }

        server.onFailure = { [weak self] msg in
            self?.showToast(msg)
        }

        // If the previous process died without a clean shutdown, disablesleep=1 may
        // still be set system-wide. Recover it on launch instead of leaving the machine awake.
        let defaults = UserDefaults.standard
        let hadPreviousRun = defaults.object(forKey: "agentiris.cleanExit") != nil
        let wasClean = defaults.bool(forKey: "agentiris.cleanExit")
        if hadPreviousRun && !wasClean {
            driver.recoverStaleNoSleep()
            NSLog("[AgentIris] recovered stale SleepDisabled after unclean exit")
        }
        defaults.set(false, forKey: "agentiris.cleanExit")

        server.start()
        driver.start()
        if workbuddyProbeEnabled && workbuddyDesktopInstalled { workbuddyProbe.start() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.driver.armStartupNoSleepFallback()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
            self?.updateChecker.checkIfDue()
        }
    }

    func refreshAllDetected(clearIcons: Bool = false) {
        if clearIcons {
            AgentVisualCatalog.invalidateCache()
        }
        quiet.recompute()
        driver.refreshPrivilegeAndSleepStatus()
        phoneNotifier.refreshAuthStatus()
        desktopAlerts.refreshBannerAuth()
        shortcuts.refreshCliStatus()
        relay.refreshEnvironmentAndHistory()
        integrations.refreshAsync()
        updateChecker.checkIfDue()
        let wb = WorkBuddyDesktopProbe.isInstalled()
        if wb != workbuddyDesktopInstalled {
            workbuddyDesktopInstalled = wb
            if wb && workbuddyProbeEnabled {
                workbuddyProbe.start()
            }
        }
        if !engine.sessions.isEmpty {
            clockState.now = Date()
        }
    }

    func setPopoverVisible(_ visible: Bool, now: Date = Date()) {
        popoverVisible = visible
        if visible {
            // Sync hidden-state LED & clock cleanly on open without animating offscreen frames.
            ledTransitionGen += 1
            let synced = latestLedColor
            if synced == .off {
                isVisuallyLit = false
                ledVisualState.opacity = 0.0
            } else {
                ledVisualState.color = synced
                isVisuallyLit = (synced != .system)
                ledVisualState.opacity = (synced == .system) ? 0.38 : 1.0
            }
            clockState.now = now
        } else {
            hoverState.agentId = nil
            hoverState.tileId = nil
            if activePage == .patternEditor {
                patternEditor.close()
            }
            if activePage != .main {
                isNavigatingForward = false
                activePage = .main
            }
        }
        updateUiClockTimer()
    }

    private func navigate(to page: PopoverPage, forward: Bool) {
        guard activePage != page else { return }
        hoverState.tileId = nil
        hoverState.agentId = nil
        isNavigatingForward = forward
        // Apply page change on next runloop tick so outgoing view's removal transition
        // already reflects the updated direction before animation starts.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            withAnimation(IrisMotion.page) {
                self.activePage = page
            }
        }
    }

    func openAppearance() {
        if activePage == .patternEditor { patternEditor.close() }
        navigate(to: .appearance, forward: true)
    }

    func openAlerts() {
        if activePage == .patternEditor { patternEditor.close() }
        phoneNotifier.refreshAuthStatus()
        desktopAlerts.refreshBannerAuth()
        navigate(to: .alerts, forward: true)
    }

    func openBehavior() {
        if activePage == .patternEditor { patternEditor.close() }
        shortcuts.refreshCliStatus()
        relay.refreshEnvironmentAndHistory()
        navigate(to: .behavior, forward: true)
    }

    func openRelay(returnTo: PopoverPage = .behavior) {
        if activePage == .patternEditor { patternEditor.close() }
        relayReturnPage = returnTo
        relay.refreshEnvironmentAndHistory()
        navigate(to: .relay, forward: true)
    }

    func closeRelay() {
        navigate(to: relayReturnPage, forward: false)
    }

    func openRelayTimeline(relayId: String?, returnTo: PopoverPage = .main) {
        if activePage == .patternEditor { patternEditor.close() }
        relayTimelineReturnPage = returnTo
        relay.timelineFilterRelayId = relayId
        relay.reloadRecentHistory()
        navigate(to: .relayTimeline, forward: true)
    }

    func closeRelayTimeline() {
        navigate(to: relayTimelineReturnPage, forward: false)
    }

    func openHistory() {
        if activePage == .patternEditor { patternEditor.close() }
        navigate(to: .history, forward: true)
    }

    func openPatternEditor(returnTo: PopoverPage = .appearance) {
        patternReturnPage = returnTo
        patternEditor.open()
        navigate(to: .patternEditor, forward: true)
    }

    func closePatternEditor() {
        patternEditor.close()
        navigate(to: patternReturnPage, forward: false)
    }

    func closeSubPage() {
        if activePage == .patternEditor {
            patternEditor.close()
        }
        navigate(to: .main, forward: false)
    }

    func toggleQuickSnooze() {
        if quiet.isSnoozed {
            quiet.cancelSnooze()
            showToast(L10n.tr("已恢复灯效与推送", "Alerts & LED resumed"))
        } else {
            quiet.snooze(minutes: 30)
            showToast(L10n.tr("已暂挂提醒与灯效 30 分钟", "Snoozed alerts & LED for 30m"))
        }
    }

    func launchAgent(_ row: AgentRowModel) {
        focusAgent(agentId: row.id, project: row.project, preferRunning: row.isActive)
    }

    func focusAgent(agentId: String, project: String = "", preferRunning: Bool = false) {
        AgentVisualCatalog.focusOrLaunch(
            agentId: agentId,
            project: project,
            preferFocusRunning: preferRunning
        ) { [weak self] ok, err in
            guard let self else { return }
            if ok {
                self.onRequestClosePopover?()
            } else if let err {
                self.showToast(err)
            }
        }
    }

    /// Handles `agentiris://` URL scheme invocations from Apple Shortcuts, Raycast, or terminal `open`.
    func handleURLScheme(_ url: URL) {
        guard url.scheme?.lowercased() == "agentiris" else { return }
        let host = (url.host ?? "").lowercased()
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let query = comps?.queryItems ?? []
        func q(_ name: String) -> String { query.first(where: { $0.name == name })?.value ?? "" }

        switch host {
        case "open", "show", "":
            onRequestOpenPopover?()
        case "reset":
            engine.clearAll()
            relay.dismissActiveRelay()
            showToast(L10n.tr("指示灯已重置", "LED reset"))
        case "snooze":
            if q("off") == "1" || q("min") == "0" {
                quiet.cancelSnooze()
                showToast(L10n.tr("已恢复灯效与推送", "Alerts resumed"))
            } else {
                let mins = max(1, min(480, Int(q("min")) ?? 30))
                quiet.snooze(minutes: mins)
                showToast(L10n.tr("已暂挂提醒 \(mins) 分钟", "Snoozed alerts for \(mins)m"))
            }
        case "quiet":
            let on = !(q("on") == "0" || q("on").lowercased() == "false")
            quiet.quietHoursEnabled = on
        case "glow":
            let on = !(q("on") == "0" || q("on").lowercased() == "false")
            edgeIris.enabled = on
        case "state":
            let raw = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            if let st = AgentLightState(rawValue: raw) {
                let agent = q("agent").isEmpty ? "shortcut" : q("agent")
                let session = q("session").isEmpty ? "default" : q("session")
                engine.report(agent: agent, state: st, sessionId: session, detail: q("detail"), project: q("project"))
            }
        default:
            break
        }
    }

    /// Always forwards fresh wall-clock `now` to the menu bar timer (preventing backwards jumps when hidden)
    /// while updating isolated `clockState.now` only when the floating panel is visible.
    private func emitClockTick(_ now: Date) {
        if popoverVisible {
            clockState.now = now
        }
        onMasterClockTick?(now)
    }

    /// Single master clock driving Menu Bar timer, Hero Card timer, and Active Agent row timers
    /// on the exact same RunLoop tick & Date instance, phase-locked to `activeRunStartedAt`.
    private func updateUiClockTimer() {
        let relayStart = (relay.activeRelay?.phase == .running) ? relay.activeRelay?.startedAt : nil
        let activeStart = engine.activeRunStartedAt ?? relayStart
        let shouldTick = (activeStart != nil) && (popoverVisible || (engine.activeRunStartedAt != nil && menuBarStyle == .dotAndTimer))
        if !shouldTick {
            uiClockTimer?.invalidate()
            uiClockTimer = nil
            clockAnchorDate = nil
            return
        }

        // Rebuild timer if not running or if the active run anchor changed so integer seconds stay phase-locked.
        if uiClockTimer != nil && clockAnchorDate == activeStart {
            return
        }

        uiClockTimer?.invalidate()
        uiClockTimer = nil
        clockAnchorDate = activeStart

        let now = Date()
        let anchor = activeStart ?? now
        let elapsed = max(0.0, now.timeIntervalSince(anchor))
        let nextSecondMark = floor(elapsed) + 1.0
        let firstFire = anchor.addingTimeInterval(nextSecondMark + 0.015)

        let timer = Timer(fire: firstFire, interval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.emitClockTick(Date())
        }
        uiClockTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// Aggregates only genuinely detected (or currently active) Agents into ordered UI rows.
    func buildAgentRows() -> (rows: [AgentRowModel], activeCount: Int) {
        let grouped = Dictionary(grouping: engine.sessions, by: { $0.agent })
        var builtIds = Set<String>()
        var visible: [AgentRowModel] = []

        func sessionSummary(for agentId: String) -> (AgentLightState, Int, Date?, Date?, String, String) {
            guard let list = grouped[agentId], !list.isEmpty else {
                return (.idle, 0, nil, nil, "", "")
            }
            var best = list[0]
            var newest = list[0].updatedAt
            var earliestStart = list[0].startedAt
            for s in list {
                if s.state.priority > best.state.priority
                    || (s.state.priority == best.state.priority && s.updatedAt > best.updatedAt) {
                    best = s
                }
                if s.updatedAt > newest { newest = s.updatedAt }
                if s.startedAt < earliestStart { earliestStart = s.startedAt }
            }
            return (best.state, list.count, earliestStart, newest, best.detail, best.project)
        }

        // Prepare WorkBuddy Desktop client row first so it nests cleanly under WorkBuddy Code.
        let wbDesktopId = "workbuddy-desktop"
        builtIds.insert(wbDesktopId)
        let (wbSt, wbCnt, wbStart, wbUpd, wbDetail, wbProject) = sessionSummary(for: wbDesktopId)
        let wbDesktopRow: AgentRowModel? = (workbuddyDesktopInstalled || wbCnt > 0)
            ? AgentRowModel(
                id: wbDesktopId,
                name: AgentVisualCatalog.displayName(for: wbDesktopId),
                kind: .workbuddyDesktop(enabled: workbuddyProbeEnabled, detected: workbuddyDesktopInstalled),
                activeState: wbSt,
                sessionCount: wbCnt,
                startedAt: wbStart,
                lastUpdatedAt: wbUpd,
                detail: wbDetail,
                project: wbProject
            )
            : nil

        for item in integrations.items {
            builtIds.insert(item.id)
            let (st, cnt, startAt, upd, detail, proj) = sessionSummary(for: item.id)
            if item.id == "workbuddy-code" {
                let nested = wbDesktopRow.map { [$0] } ?? []
                guard item.detected || cnt > 0 || !nested.isEmpty else { continue }
                visible.append(AgentRowModel(
                    id: item.id,
                    name: item.name,
                    kind: .hookIntegration(installed: item.installed, detected: item.detected),
                    activeState: st,
                    sessionCount: cnt,
                    startedAt: startAt,
                    lastUpdatedAt: upd,
                    detail: detail,
                    project: proj,
                    children: nested
                ))
            } else {
                guard item.detected || cnt > 0 else { continue }
                visible.append(AgentRowModel(
                    id: item.id,
                    name: item.name,
                    kind: .hookIntegration(installed: item.installed, detected: item.detected),
                    activeState: st,
                    sessionCount: cnt,
                    startedAt: startAt,
                    lastUpdatedAt: upd,
                    detail: detail,
                    project: proj
                ))
            }
        }

        // Any ad-hoc / custom HTTP webhook or manual preview sessions
        for (agentId, _) in grouped where !builtIds.contains(agentId) {
            let (st, cnt, startAt, upd, detail, proj) = sessionSummary(for: agentId)
            visible.append(AgentRowModel(
                id: agentId,
                name: AgentVisualCatalog.displayName(for: agentId),
                kind: .dynamicExternal,
                activeState: st,
                sessionCount: cnt,
                startedAt: startAt,
                lastUpdatedAt: upd,
                detail: detail,
                project: proj
            ))
        }

        let sorted = visible.sorted { a, b in
            if a.effectivePriority != b.effectivePriority {
                return a.effectivePriority > b.effectivePriority
            }
            if a.anyActive && b.anyActive {
                return a.newestActivityDate > b.newestActivityDate
            }
            if a.anyConnected != b.anyConnected {
                return a.anyConnected && !b.anyConnected
            }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }

        let activeCount = sorted.reduce(0) { sum, row in
            sum + (row.isActive ? 1 : 0) + row.children.filter { $0.isActive }.count
        }
        return (sorted, activeCount)
    }

    /// Mimics real Apple MagSafe 3 hardware: always fades out to dark (preserving the
    /// current LED color during fade-out) before switching color and fading back in.
    private func transitionLed(to next: MagSafeColor) {
        latestLedColor = next
        // Skip SwiftUI animations completely while the floating panel is hidden (saves ~20% CPU!).
        guard popoverVisible else { return }
        if next == .system && ledVisualState.color == .system && !isVisuallyLit {
            return
        }

        ledTransitionGen += 1
        let gen = ledTransitionGen

        if next == .off {
            isVisuallyLit = false
            // Keep ledVisualState.color unchanged so emerald/amber smoothly breathes down to dark.
            withAnimation(.easeOut(duration: MagSafeOptics.fadeOutToDark)) {
                ledVisualState.opacity = 0.0
            }
            return
        }

        let targetOpacity = (next == .system) ? 0.38 : 1.0
        let needsTwoPhase = isVisuallyLit && ledVisualState.color != next

        if needsTwoPhase {
            isVisuallyLit = false
            withAnimation(.easeOut(duration: MagSafeOptics.twoPhaseFadeOut)) {
                ledVisualState.opacity = 0.0
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + MagSafeOptics.twoPhaseSwitchDelay) { [weak self] in
                guard let self = self, gen == self.ledTransitionGen else { return }
                self.ledVisualState.color = next
                self.isVisuallyLit = (next != .system)
                withAnimation(.easeIn(duration: MagSafeOptics.fadeInFromDark)) {
                    self.ledVisualState.opacity = targetOpacity
                }
            }
        } else {
            ledVisualState.color = next
            isVisuallyLit = (next != .system)
            withAnimation(.easeIn(duration: MagSafeOptics.fadeInFromDark)) {
                ledVisualState.opacity = targetOpacity
            }
        }
    }

    func setAutoStart(_ enabled: Bool) {
        if driver.isRunningFromDiskImage {
            showToast(L10n.tr("请先将 AgentIris 拖入「应用程序」文件夹", "Move AgentIris to Applications first"))
            return
        }
        if #available(macOS 13.0, *) {
            do {
                if enabled {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
                autoStart = SMAppService.mainApp.status == .enabled
                showToast(autoStart
                    ? L10n.tr("已开启开机自启", "Launch at login enabled")
                    : L10n.tr("已关闭开机自启", "Launch at login disabled"))
            } catch {
                showToast(L10n.tr("请先将应用移至「应用程序」", "Please move the app to Applications"))
                autoStart = SMAppService.mainApp.status == .enabled
            }
        }
    }

    func showToast(_ msg: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            withAnimation(IrisMotion.toast) {
                self.toastMessage = msg
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { [weak self] in
                if self?.toastMessage == msg {
                    withAnimation(IrisMotion.toast) {
                        self?.toastMessage = nil
                    }
                }
            }
        }
    }

    func shutdown() {
        guard !didShutdown else { return }
        didShutdown = true
        patternEditor.close()
        shortcuts.stop()
        quiet.stop()
        edgeIris.stop()
        uiClockTimer?.invalidate()
        uiClockTimer = nil
        driver.shutdownSync()
        server.stop()
        workbuddyProbe.stop()
        UserDefaults.standard.set(true, forKey: "agentiris.cleanExit")
    }
}

// MARK: - Apple Liquid Glass Modifiers & Motion System

enum IrisMotion {
    /// Directional sub-page push/pop (Apple ease-out curve synchronized with popover bottom resize)
    static let page = Animation.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.24)
    /// Collapsible menus, nested rows & conditional option reveals (zero-overshoot cubic ease-out)
    static let disclosure = Animation.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.22)
    /// Hover glow, segmented pills, chevrons & state chips
    static let micro = Animation.easeOut(duration: 0.16)
    /// Floating toast entrance & exit
    static let toast = Animation.spring(response: 0.26, dampingFraction: 0.86)

    static func pageTransition(forward: Bool) -> AnyTransition {
        let enterOffset: CGFloat = forward ? 32 : -22
        let exitOffset: CGFloat = forward ? -22 : 32
        return .asymmetric(
            insertion: .modifier(
                active: IrisSlideModifier(offsetX: enterOffset, opacity: 0.0, scale: 0.985),
                identity: IrisSlideModifier(offsetX: 0, opacity: 1.0, scale: 1.0)
            ),
            removal: .modifier(
                active: IrisSlideModifier(offsetX: exitOffset, opacity: 0.0, scale: 0.985),
                identity: IrisSlideModifier(offsetX: 0, opacity: 1.0, scale: 1.0)
            )
        )
    }

    static let expandReveal: AnyTransition = .modifier(
        active: IrisRevealModifier(offsetY: -6, opacity: 0.0),
        identity: IrisRevealModifier(offsetY: 0, opacity: 1.0)
    )
}

struct IrisSlideModifier: ViewModifier {
    let offsetX: CGFloat
    let opacity: Double
    let scale: CGFloat

    func body(content: Content) -> some View {
        content
            .offset(x: offsetX)
            .scaleEffect(scale, anchor: .top)
            .opacity(opacity)
    }
}

struct IrisRevealModifier: ViewModifier {
    let offsetY: CGFloat
    let opacity: Double

    func body(content: Content) -> some View {
        content
            .offset(y: offsetY)
            .opacity(opacity)
    }
}

struct TactileButtonStyle: ButtonStyle {
    var pressScale: CGFloat = 0.972

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? pressScale : 1.0)
            .brightness(configuration.isPressed ? 0.035 : 0.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct LiquidGlassCardModifier: ViewModifier {
    var cornerRadius: CGFloat = 14

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
        } else {
            content
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.11), lineWidth: 1)
                )
        }
    }
}

struct LiquidGlassPillModifier: ViewModifier {
    var tint: Color?

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            if let tint = tint {
                content.glassEffect(.regular.tint(tint.opacity(0.28)).interactive(), in: .capsule)
            } else {
                content.glassEffect(.regular.interactive(), in: .capsule)
            }
        } else {
            content
                .background(
                    Capsule().fill((tint ?? Color.primary).opacity(tint == nil ? 0.08 : 0.22))
                )
        }
    }
}

struct LiquidGlassPanelShellModifier: ViewModifier {
    var cornerRadius: CGFloat = 22

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(macOS 26.0, *) {
            content
                .background(Color(red: 0.055, green: 0.060, blue: 0.075).opacity(0.60), in: shape)
                .glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
                .clipShape(shape)
                .overlay(shape.strokeBorder(Color.white.opacity(0.15), lineWidth: 1))
                .shadow(color: Color.black.opacity(0.30), radius: 14, x: 0, y: 8)
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .background(Color(red: 0.04, green: 0.045, blue: 0.06).opacity(0.55), in: shape)
                .clipShape(shape)
                .overlay(shape.strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
                .shadow(color: Color.black.opacity(0.34), radius: 14, x: 0, y: 8)
        }
    }
}

/// Soft vertical edge mask so overflowing ScrollViews melt gently into the rounded glass shell
/// instead of slicing cards sharply along a straight horizontal line.
struct SoftScrollFadeMask: View {
    var bottomFade: CGFloat = 18

    var body: some View {
        VStack(spacing: 0) {
            Color.black
            LinearGradient(
                colors: [Color.black, Color.clear],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: bottomFade)
        }
    }
}

/// Unified calibrated Apple MagSafe 3 LED colors shared across main popover and custom pattern editor.
extension MagSafeColor {
    var swiftUIColor: Color {
        switch self {
        case .green:
            return Color(red: 0.16, green: 0.89, blue: 0.36)
        case .orange:
            return Color(red: 1.00, green: 0.54, blue: 0.04)
        case .off:
            return Color(white: 0.13)
        case .system:
            return Color(white: 0.46)
        }
    }
}

/// Shared sub-page header with tactile Liquid Glass back button, centered title, and optional trailing action.
struct SubPageHeaderBar<Trailing: View>: View {
    let title: String
    let onBack: () -> Void
    @ViewBuilder let trailing: () -> Trailing

    init(
        title: String,
        onBack: @escaping () -> Void,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.title = title
        self.onBack = onBack
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onBack) {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left")
                        .font(.caption2.weight(.semibold))
                    Text(L10n.tr("返回", "Back"))
                        .font(.caption2.weight(.semibold))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
            }
            .buttonStyle(TactileButtonStyle(pressScale: 0.94))
            .liquidGlassPill(tint: nil)

            Spacer()

            Text(title)
                .font(.subheadline.weight(.semibold))

            Spacer()

            trailing()
        }
    }
}

extension SubPageHeaderBar where Trailing == AnyView {
    init(title: String, onBack: @escaping () -> Void) {
        self.init(title: title, onBack: onBack) {
            AnyView(Color.clear.frame(width: 56, height: 1))
        }
    }
}

extension View {
    func liquidGlassCard(cornerRadius: CGFloat = 14) -> some View {
        modifier(LiquidGlassCardModifier(cornerRadius: cornerRadius))
    }

    func liquidGlassPill(tint: Color? = nil) -> some View {
        modifier(LiquidGlassPillModifier(tint: tint))
    }

    func liquidGlassPanelShell(cornerRadius: CGFloat = 22) -> some View {
        modifier(LiquidGlassPanelShellModifier(cornerRadius: cornerRadius))
    }
}

// MARK: - Menu Bar Popover UI (Scoped Subscriptions — Zero Full-Panel Clock/Hover/LED Redraws)

struct PopoverContentView: View {
    @ObservedObject var app: AppController
    @ObservedObject var l10n: L10n = L10n.shared

    var body: some View {
        let _ = l10n.preference
        let pageTransition = IrisMotion.pageTransition(forward: app.isNavigatingForward)

        // Fixed-height transparent floating NSPanel canvas: the visible Liquid Glass card is
        // welded to the very top of this VStack so ALL expansions & sub-page transitions glide
        // purely downward at 120fps without ever resizing NSWindow or pushing the top UI upward!
        VStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                switch app.activePage {
                case .patternEditor:
                    PatternEditorView(
                        editor: app.patternEditor,
                        store: app.patternStore,
                        driver: app.driver,
                        onBack: { app.closePatternEditor() }
                    )
                    .padding(13)
                    .transition(pageTransition)
                    .id("page-patternEditor")
                case .appearance:
                    AppearanceSettingsView(
                        app: app,
                        driver: app.driver,
                        edgeIris: app.edgeIris,
                        onOpenPatternEditor: { app.openPatternEditor(returnTo: .appearance) },
                        onBack: { app.closeSubPage() }
                    )
                    .padding(13)
                    .transition(pageTransition)
                    .id("page-appearance")
                case .alerts:
                    PhonePushView(
                        notifier: app.phoneNotifier,
                        desktopAlerts: app.desktopAlerts,
                        quiet: app.quiet,
                        onBack: { app.closeSubPage() }
                    )
                    .padding(13)
                    .transition(pageTransition)
                    .id("page-alerts")
                case .behavior:
                    BehaviorAndShortcutsView(
                        app: app,
                        engine: app.engine,
                        driver: app.driver,
                        shortcuts: app.shortcuts,
                        relay: app.relay,
                        onOpenRelay: { app.openRelay(returnTo: .behavior) },
                        onBack: { app.closeSubPage() }
                    )
                    .padding(13)
                    .transition(pageTransition)
                    .id("page-behavior")
                case .relay:
                    RelaySettingsPage(
                        app: app,
                        relay: app.relay,
                        onBack: { app.closeRelay() }
                    )
                    .padding(13)
                    .transition(pageTransition)
                    .id("page-relay")
                case .relayTimeline:
                    RelayTimelineView(
                        app: app,
                        relay: app.relay,
                        onBack: { app.closeRelayTimeline() }
                    )
                    .padding(13)
                    .transition(pageTransition)
                    .id("page-relay-timeline")
                case .history:
                    ActivityHistoryView(
                        app: app,
                        history: app.history,
                        onBack: { app.closeSubPage() }
                    )
                    .padding(13)
                    .transition(pageTransition)
                    .id("page-history")
                case .main:
                    MainDashboardView(app: app)
                        .padding(13)
                        .transition(pageTransition)
                        .id("page-main")
                }
            }
            .frame(width: 380, alignment: .topLeading)
            .clipped()
            .background(
                PopoverAmbientBackdropView(
                    ledState: app.ledVisualState,
                    patternPreview: app.patternEditor.previewState,
                    isPatternEditor: app.activePage == .patternEditor
                )
            )
            .overlay(alignment: .topTrailing) {
                if let toast = app.toastMessage {
                    Text(toast)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .liquidGlassPill(tint: .green)
                        .padding(.top, 13)
                        .padding(.trailing, 13)
                        .transition(
                            .opacity
                                .combined(with: .move(edge: .top))
                                .combined(with: .scale(scale: 0.94, anchor: .topTrailing))
                        )
                }
            }
            .liquidGlassPanelShell(cornerRadius: 22)
            .scaleEffect(app.panelPresented ? 1.0 : 0.96, anchor: .top)
            .offset(y: app.panelPresented ? 0 : -6)
            .opacity(app.panelPresented ? 1.0 : 0.0)
            .padding(.top, 6)
            .padding(.horizontal, 56)

            Spacer(minLength: 0)
        }
        .frame(width: 492, alignment: .top)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color.clear)
        .modifier(ClearWindowBackgroundModifier())
        .preferredColorScheme(.dark)
    }
}

private struct ClearWindowBackgroundModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.containerBackground(.clear, for: .window)
        } else {
            content
        }
    }
}

private struct PopoverAmbientBackdropView: View {
    @ObservedObject var ledState: PopoverLedVisualState
    @ObservedObject var patternPreview: PatternEditorPreviewState
    let isPatternEditor: Bool

    var body: some View {
        let activeColor = isPatternEditor ? patternPreview.previewLedColor : ledState.color
        let activeOpacity = isPatternEditor ? patternPreview.previewLedOpacity : ledState.opacity

        RadialGradient(
            colors: [
                activeColor.swiftUIColor
                    .opacity(activeColor == .system ? 0.04 : 0.22 * activeOpacity),
                Color.clear
            ],
            center: UnitPoint(x: 0.16, y: 0.10),
            startRadius: 8,
            endRadius: 240
        )
        .ignoresSafeArea()
    }
}

private struct MainDashboardView: View {
    let app: AppController

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            WarningBannersSection(driver: app.driver)
            HeroCardSection(
                app: app,
                engine: app.engine,
                driver: app.driver,
                quiet: app.quiet,
                updateChecker: app.updateChecker
            )
            RelayStatusBannerView(
                app: app,
                relay: app.relay,
                clock: app.clockState
            )
            AgentsMonitorSection(
                app: app,
                engine: app.engine,
                integrations: app.integrations,
                history: app.history
            )
            GroupedSettingsGridSection(
                app: app,
                driver: app.driver,
                edgeIris: app.edgeIris,
                phoneNotifier: app.phoneNotifier,
                desktopAlerts: app.desktopAlerts,
                quiet: app.quiet,
                engine: app.engine,
                shortcuts: app.shortcuts,
                relay: app.relay,
                history: app.history
            )
            FooterBarSection(
                app: app,
                engine: app.engine,
                quiet: app.quiet
            )
        }
    }
}

private struct WarningBannersSection: View {
    @ObservedObject var driver: MagSafeDriver

    var body: some View {
        Group {
            if driver.isRunningFromDiskImage {
                banner(L10n.tr(
                    "请先将 AgentIris 拖入「应用程序」文件夹后再运行",
                    "Move AgentIris to Applications before running"
                ))
            }
            if let hwErr = driver.hardwareError {
                banner(hwErr)
            }
        }
    }

    private func banner(_ message: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .liquidGlassCard(cornerRadius: 12)
    }
}

private struct HeroLedOrbView: View {
    @ObservedObject var ledState: PopoverLedVisualState

    var body: some View {
        let primary = ledState.color.swiftUIColor
        let opacity = ledState.opacity

        ZStack {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color(white: 0.13), Color(white: 0.05)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .frame(width: 46, height: 46)
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                )

            Circle()
                .fill(Color(white: 0.13))
                .frame(width: 13, height: 13)

            Circle()
                .fill(primary)
                .frame(width: 30, height: 30)
                .blur(radius: 10)
                .opacity(0.62 * opacity)

            Circle()
                .fill(primary)
                .frame(width: 13, height: 13)
                .shadow(color: primary.opacity(0.85 * opacity), radius: 6)
                .opacity(opacity)
        }
    }
}

private struct HeroTimerPillView: View {
    let startedAt: Date
    @ObservedObject var clock: PopoverClockState

    var body: some View {
        let formatted = AgentRowModel.formatClockTimer(since: startedAt, now: clock.now)
        Text(formatted)
            .font(.system(size: 11.5, weight: .semibold, design: .rounded).monospacedDigit())
            .foregroundStyle(Color.white.opacity(0.95))
            .contentTransition(.numericText(countsDown: false))
            .animation(.snappy(duration: 0.28, extraBounce: 0.0), value: formatted)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2)
            .background(Color.white.opacity(0.12), in: Capsule())
    }
}

private struct HeroQuietBadgeView: View {
    let app: AppController
    @ObservedObject var quiet: QuietModeController
    @ObservedObject var clock: PopoverClockState

    var body: some View {
        if let qBadge = quiet.statusBadgeText(now: clock.now) {
            Button(action: {
                if quiet.isSnoozed {
                    quiet.cancelSnooze()
                    app.showToast(L10n.tr("已恢复灯效与手机推送", "LED & push alerts resumed"))
                } else {
                    app.openAlerts()
                }
            }) {
                Text(qBadge)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color(red: 0.68, green: 0.72, blue: 1.0))
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2)
                    .background(Color.indigo.opacity(0.28), in: Capsule())
            }
            .buttonStyle(.plain)
            .help(quiet.isSnoozed
                ? L10n.tr("点击立即恢复提醒", "Click to resume alerts now")
                : L10n.tr("当前处于勿扰时段，点击调整", "Quiet hours active — click to configure"))
        }
    }
}

private struct HeroCardSection: View {
    let app: AppController
    @ObservedObject var engine: AgentStateEngine
    @ObservedObject var driver: MagSafeDriver
    @ObservedObject var quiet: QuietModeController
    @ObservedObject var updateChecker: ReleaseUpdateChecker

    private var activeCount: Int {
        engine.activeSessionCount
    }

    var body: some View {
        HStack(spacing: 12) {
            HeroLedOrbView(ledState: app.ledVisualState)

            VStack(alignment: .leading, spacing: 3.5) {
                HStack(spacing: 5) {
                    Text("AgentIris")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.96))
                    HeroQuietBadgeView(app: app, quiet: quiet, clock: app.clockState)
                    if let newVer = updateChecker.availableVersion {
                        Button(action: {
                            updateChecker.openReleasePage()
                        }) {
                            Text("v\(newVer) ↗")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(.teal)
                                .padding(.horizontal, 6.5)
                                .padding(.vertical, 2)
                                .background(Color.teal.opacity(0.22), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help(L10n.tr("发现新版本 v\(newVer)，点击前往下载", "New release v\(newVer) available — click to download"))
                    }
                }
                HStack(spacing: 6) {
                    Text(heroSubtitle(activeCount: activeCount))
                        .font(.system(size: 12))
                        .foregroundStyle(Color.white.opacity(0.76))
                        .lineLimit(1)
                    if let started = engine.activeRunStartedAt {
                        HeroTimerPillView(startedAt: started, clock: app.clockState)
                    }
                }
            }

            Spacer(minLength: 4)

            Button(action: {
                if driver.hardwareActive {
                    driver.stop()
                    app.showToast(L10n.tr("已停止接管", "LED control paused"))
                } else if !driver.hasPrivilege {
                    let controller = app
                    driver.setupPrivilege { ok, msg in
                        if ok {
                            controller.driver.start()
                            controller.showToast(L10n.tr("授权成功，已开启接管", "Authorized and enabled"))
                        } else {
                            controller.showToast(msg)
                        }
                    }
                } else {
                    driver.start()
                    app.showToast(L10n.tr("已开启接管", "LED control enabled"))
                }
            }) {
                Label(
                    driver.hardwareActive ? L10n.tr("已开启", "Active") : L10n.tr("开启", "Enable"),
                    systemImage: "power"
                )
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.plain)
            .liquidGlassPill(tint: driver.hardwareActive ? .green : .secondary)
        }
        .padding(12)
        .liquidGlassCard(cornerRadius: 15)
    }

    private func heroSubtitle(activeCount: Int) -> String {
        guard driver.hardwareActive else { return L10n.tr("已暂停", "Paused") }
        guard driver.hasPrivilege else { return L10n.tr("未授权 · 指示灯不可用", "Unauthorized · LED unavailable") }
        if activeCount > 0 {
            return L10n.tr(
                "\(engine.effectiveState.displayName) · \(activeCount) 个活跃",
                "\(engine.effectiveState.displayName) · \(activeCount) active"
            )
        }
        return engine.effectiveState.displayName
    }
}

private struct AgentRowLiveTimerView: View {
    let row: AgentRowModel
    let color: Color
    let fontSize: CGFloat
    @ObservedObject var clock: PopoverClockState

    var body: some View {
        if let timerText = row.liveTimerText(now: clock.now) {
            Text("·")
                .font(.system(size: fontSize))
                .foregroundStyle(color.opacity(0.75))
            Text(timerText)
                .font(.system(size: fontSize, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(color)
                .contentTransition(.numericText(countsDown: false))
                .animation(.snappy(duration: 0.28, extraBounce: 0.0), value: timerText)
        }
    }
}

private struct AgentsMonitorSection: View {
    @ObservedObject var app: AppController
    @ObservedObject var engine: AgentStateEngine
    @ObservedObject var integrations: AgentIntegrationManager
    @ObservedObject var history: ActivityHistoryStore

    var body: some View {
        let rows = app.buildAgentRows().rows
        let hasDetectedHookAgents = integrations.items.contains { $0.detected }

        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Text(L10n.tr("已检测 Agent", "Detected Agents"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.76))
                Spacer()
                Button(action: {
                    app.refreshAllDetected(clearIcons: true)
                    app.showToast(L10n.tr("已重新检测本机 Agent", "Rescanned local agents"))
                }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.72))
                        .padding(5)
                }
                .buttonStyle(.plain)
                .help(L10n.tr("重新检测本机 Agent", "Rescan local agents"))

                if hasDetectedHookAgents {
                    Button(action: {
                        let errors = integrations.installAll()
                        app.showToast(errors.first ?? integrations.lastNotice ?? L10n.tr("已接入全部检测到的 Agent", "Connected all detected agents"))
                    }) {
                        Text(L10n.tr("一键接入", "Connect All"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.95))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(TactileButtonStyle(pressScale: 0.95))
                    .liquidGlassPill(tint: .accentColor)
                }
            }

            if rows.isEmpty {
                VStack(spacing: 5) {
                    Text(L10n.tr("未检测到已安装的 AI Agent", "No AI Agents Detected"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(L10n.tr(
                        "安装 Antigravity / Claude Code / Cursor 等工具后会自动识别，或通过本地 4789 端口上报",
                        "Install Antigravity, Claude Code, Cursor, etc., or report via localhost:4789"
                    ))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            } else if rows.count > 6 {
                // Only engage ScrollView when 7+ top-level agents exist; expanding WorkBuddy never swaps view types!
                ScrollView(.vertical, showsIndicators: false) {
                    agentRowsStack(rows)
                        .padding(.bottom, 10)
                }
                .frame(height: 310, alignment: .top)
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                .mask(SoftScrollFadeMask(bottomFade: 16))
            } else {
                agentRowsStack(rows)
            }

            if !engine.lastCompletion.isEmpty || history.todayCount > 0 {
                Divider().opacity(0.22)
                Button(action: {
                    app.openHistory()
                }) {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.circle")
                            .font(.system(size: 11))
                            .foregroundStyle(.teal)
                        Text(!engine.lastCompletion.isEmpty
                            ? L10n.tr("最近完成：\(engine.lastCompletion)", "Last: \(engine.lastCompletion)")
                            : history.todayCompactSummary)
                            .font(.system(size: 11))
                            .foregroundStyle(Color.white.opacity(0.74))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.50))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .liquidGlassCard(cornerRadius: 15)
    }

    private func agentRowsStack(_ rows: [AgentRowModel]) -> some View {
        VStack(spacing: 6) {
            ForEach(rows) { row in
                AgentRowView(
                    row: row,
                    app: app,
                    engine: engine,
                    integrations: integrations,
                    hoverState: app.hoverState
                )
            }
        }
    }
}

private struct AgentRowView: View {
    let row: AgentRowModel
    @ObservedObject var app: AppController
    let engine: AgentStateEngine
    let integrations: AgentIntegrationManager
    @ObservedObject var hoverState: PopoverHoverState

    var body: some View {
        let hasChildren = !row.children.isEmpty
        let isExpanded = hasChildren && app.workbuddyExpanded
        let launchable = AgentVisualCatalog.canLaunch(row.id)
        let hovered = hoverState.agentId == row.id && launchable

        // When collapsed, surface the most urgent active child state on the parent row so activity stays visible.
        let collapsedChild = (!isExpanded && !row.isActive) ? row.children.first(where: { $0.isActive }) : nil
        let shownRow = collapsedChild ?? row
        let shownActive = row.isActive || (collapsedChild != nil)
        let shownColor = collapsedChild?.statusColor ?? row.statusColor
        let shownLabel = collapsedChild?.statusLabelOnly ?? row.statusLabelOnly
        let cardAccent = row.groupHighlightColor

        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Button(action: {
                    app.launchAgent(row)
                }) {
                    HStack(spacing: 9) {
                        AgentBrandIconView(agentId: row.id, isActive: shownActive, statusColor: shownColor)

                        VStack(alignment: .leading, spacing: 2.5) {
                            HStack(spacing: 5) {
                                Text(row.name)
                                    .font(.system(size: 13.5, weight: .medium))
                                    .foregroundStyle(Color.white.opacity(0.95))
                                    .lineLimit(1)
                                if row.isActive && !row.project.isEmpty {
                                    Text(row.project)
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundStyle(Color.white.opacity(0.82))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background(Color.white.opacity(0.12), in: Capsule())
                                }
                                if row.sessionCount > 1 {
                                    Text("×\(row.sessionCount)")
                                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                        .foregroundStyle(Color.white.opacity(0.82))
                                        .padding(.horizontal, 5.5)
                                        .padding(.vertical, 1)
                                        .background(Color.white.opacity(0.12), in: Capsule())
                                }
                                if hovered {
                                    Image(systemName: "arrow.up.forward")
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundStyle(Color.white.opacity(0.72))
                                }
                            }

                            HStack(spacing: 4.5) {
                                Circle()
                                    .fill(shownColor)
                                    .frame(width: 6.5, height: 6.5)
                                    .shadow(color: shownActive ? shownColor.opacity(0.85) : .clear, radius: 3)
                                Text(shownLabel)
                                    .font(.system(size: 11.5, weight: shownActive ? .semibold : .regular))
                                    .foregroundStyle(shownActive ? shownColor : Color.white.opacity(0.68))
                                    .lineLimit(1)
                                AgentRowLiveTimerView(
                                    row: shownRow,
                                    color: shownColor,
                                    fontSize: 11.5,
                                    clock: app.clockState
                                )
                            }
                        }

                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(launchable ? L10n.tr("点击启动 \(row.name)", "Click to launch \(row.name)") : row.name)

                agentActionControl(row)

                if hasChildren {
                    Button(action: {
                        withAnimation(IrisMotion.disclosure) {
                            app.workbuddyExpanded.toggle()
                        }
                    }) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .animation(IrisMotion.disclosure, value: isExpanded)
                            .frame(width: 20, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(TactileButtonStyle(pressScale: 0.92))
                    .help(isExpanded ? L10n.tr("收起客户端", "Collapse client") : L10n.tr("展开客户端", "Expand client"))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(hovered ? Color.white.opacity(0.06) : Color.clear)
                    .animation(IrisMotion.micro, value: hovered)
            )
            .onHover { isOver in
                if isOver {
                    hoverState.agentId = row.id
                } else if hoverState.agentId == row.id {
                    hoverState.agentId = nil
                }
            }

            if isExpanded {
                VStack(spacing: 0) {
                    ForEach(row.children) { child in
                        Divider()
                            .opacity(0.14)
                            .padding(.leading, 40)
                            .padding(.trailing, 8)
                        NestedAgentSubRowView(
                            child: child,
                            app: app,
                            engine: engine,
                            integrations: integrations,
                            hoverState: hoverState
                        )
                    }
                }
                .transition(IrisMotion.expandReveal)
            }
        }
        .clipped()
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(row.anyActive ? cardAccent.opacity(0.08) : Color.primary.opacity(0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(
                    row.anyActive ? cardAccent.opacity(0.30) : Color.white.opacity(0.06),
                    lineWidth: 1
                )
        )
    }

    @ViewBuilder
    private func agentActionControl(_ target: AgentRowModel) -> some View {
        switch target.kind {
        case .hookIntegration(let installed, _):
            Button(action: {
                if installed {
                    integrations.uninstall(id: target.id)
                    app.showToast(integrations.lastNotice ?? L10n.tr("已移除 \(target.name)", "Disconnected \(target.name)"))
                } else {
                    let err = integrations.install(id: target.id)
                    app.showToast(err ?? integrations.lastNotice ?? L10n.tr("已接入 \(target.name)", "Connected \(target.name)"))
                }
            }) {
                Text(installed ? L10n.tr("已接入", "Connected") : L10n.tr("接入", "Connect"))
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3.5)
            }
            .buttonStyle(.plain)
            .liquidGlassPill(tint: installed ? .green : nil)

        case .workbuddyDesktop:
            Toggle("", isOn: $app.workbuddyProbeEnabled)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)

        case .dynamicExternal:
            Button(action: {
                engine.clearAgent(target.id)
            }) {
                Text(L10n.tr("清除", "Clear"))
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3.5)
            }
            .buttonStyle(.plain)
            .liquidGlassPill(tint: nil)
        }
    }
}

private struct NestedAgentSubRowView: View {
    let child: AgentRowModel
    @ObservedObject var app: AppController
    let engine: AgentStateEngine
    let integrations: AgentIntegrationManager
    @ObservedObject var hoverState: PopoverHoverState

    var body: some View {
        let launchable = AgentVisualCatalog.canLaunch(child.id)
        let hovered = hoverState.agentId == child.id && launchable

        HStack(spacing: 8) {
            Image(systemName: "arrow.turn.down.right")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.tertiary)
                .padding(.leading, 10)

            Button(action: {
                app.launchAgent(child)
            }) {
                HStack(spacing: 8) {
                    AgentBrandIconView(
                        agentId: child.id,
                        isActive: child.isActive,
                        statusColor: child.statusColor,
                        size: 24
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(child.name)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(Color.white.opacity(0.92))
                                .lineLimit(1)
                            if hovered {
                                Image(systemName: "arrow.up.forward")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(Color.white.opacity(0.72))
                            }
                        }

                        HStack(spacing: 4) {
                            Circle()
                                .fill(child.statusColor)
                                .frame(width: 6, height: 6)
                                .shadow(color: child.isActive ? child.statusColor.opacity(0.85) : .clear, radius: 2.5)
                            Text(child.statusLabelOnly)
                                .font(.system(size: 11, weight: child.isActive ? .semibold : .regular))
                                .foregroundStyle(child.isActive ? child.statusColor : Color.white.opacity(0.68))
                                .lineLimit(1)
                            AgentRowLiveTimerView(
                                row: child,
                                color: child.statusColor,
                                fontSize: 11,
                                clock: app.clockState
                            )
                        }
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(launchable ? L10n.tr("点击启动 \(child.name)", "Click to launch \(child.name)") : child.name)

            switch child.kind {
            case .workbuddyDesktop:
                Toggle("", isOn: $app.workbuddyProbeEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
            case .hookIntegration(let installed, _):
                Button(action: {
                    if installed {
                        integrations.uninstall(id: child.id)
                        app.showToast(integrations.lastNotice ?? L10n.tr("已移除 \(child.name)", "Disconnected \(child.name)"))
                    } else {
                        let err = integrations.install(id: child.id)
                        app.showToast(err ?? integrations.lastNotice ?? L10n.tr("已接入 \(child.name)", "Connected \(child.name)"))
                    }
                }) {
                    Text(installed ? L10n.tr("已接入", "Connected") : L10n.tr("接入", "Connect"))
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3.5)
                }
                .buttonStyle(.plain)
                .liquidGlassPill(tint: installed ? .green : nil)
            case .dynamicExternal:
                Button(action: { engine.clearAgent(child.id) }) {
                    Text(L10n.tr("清除", "Clear"))
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3.5)
                }
                .buttonStyle(.plain)
                .liquidGlassPill(tint: nil)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5.5)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(hovered ? Color.white.opacity(0.06) : Color.clear)
        )
        .onHover { isOver in
            if isOver {
                hoverState.agentId = child.id
            } else if hoverState.agentId == child.id {
                hoverState.agentId = nil
            }
        }
    }
}

// MARK: - Consolidated 2×2 Grouped Settings Grid ("同类设置合并")

private struct GroupedSettingsGridSection: View {
    @ObservedObject var app: AppController
    @ObservedObject var driver: MagSafeDriver
    @ObservedObject var edgeIris: EdgeIrisOverlayController
    @ObservedObject var phoneNotifier: NativePhoneNotifier
    @ObservedObject var desktopAlerts: DesktopAlertController
    @ObservedObject var quiet: QuietModeController
    @ObservedObject var engine: AgentStateEngine
    @ObservedObject var shortcuts: ShortcutsAndCLIController
    @ObservedObject var relay: AgentRelayController
    @ObservedObject var history: ActivityHistoryStore

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                GroupedSettingTileView(
                    id: "appearance",
                    icon: "sparkles",
                    iconColor: edgeIris.enabled ? Color(red: 0.16, green: 0.89, blue: 0.36) : .secondary,
                    title: L10n.tr("灯光与外观", "Lighting"),
                    subtitle: appearanceTileSubtitle,
                    staticBadge: (!driver.onACPower && driver.preventClamshellSleep)
                        ? L10n.tr("电池暂停", "Battery")
                        : nil,
                    badgeColor: .orange,
                    quietClockSource: nil,
                    hoverState: app.hoverState,
                    action: { app.openAppearance() }
                )

                GroupedSettingTileView(
                    id: "alerts",
                    icon: "bell.badge.fill",
                    iconColor: (phoneNotifier.anyChannelEnabled || desktopAlerts.bannerEnabled || desktopAlerts.soundEnabled) ? .teal : .secondary,
                    title: L10n.tr("通知与勿扰", "Alerts"),
                    subtitle: alertsTileSubtitle,
                    staticBadge: nil,
                    badgeColor: .indigo,
                    quietClockSource: (quiet, app.clockState),
                    hoverState: app.hoverState,
                    action: { app.openAlerts() }
                )
            }

            HStack(spacing: 8) {
                GroupedSettingTileView(
                    id: "behavior",
                    icon: "slider.horizontal.3",
                    iconColor: driver.hasPrivilege ? .accentColor : .orange,
                    title: L10n.tr("行为与联动", "Behavior"),
                    subtitle: behaviorTileSubtitle,
                    staticBadge: driver.hasPrivilege ? nil : L10n.tr("需授权", "Auth"),
                    badgeColor: .orange,
                    quietClockSource: nil,
                    hoverState: app.hoverState,
                    action: { app.openBehavior() }
                )

                GroupedSettingTileView(
                    id: "history",
                    icon: "clock.arrow.circlepath",
                    iconColor: history.todayCount > 0 ? .teal : .secondary,
                    title: L10n.tr("任务历史", "History"),
                    subtitle: history.todayCompactSummary,
                    staticBadge: nil,
                    badgeColor: .teal,
                    quietClockSource: nil,
                    hoverState: app.hoverState,
                    action: { app.openHistory() }
                )
            }
        }
    }

    private var appearanceTileSubtitle: String {
        let glowPart = edgeIris.enabled
            ? L10n.tr("柔光 \(edgeIris.intensityPercent)%", "Glow \(edgeIris.intensityPercent)%")
            : L10n.tr("柔光关闭", "Glow off")
        let barPart: String
        switch app.menuBarStyle {
        case .dotOnly: barPart = driver.lidOnly ? L10n.tr("仅合盖", "Lid-only") : L10n.tr("极简光点", "Dot")
        case .dotAndCount: barPart = L10n.tr("计数", "Count")
        case .dotAndTimer: barPart = L10n.tr("计时", "Timer")
        }
        return "\(glowPart) · \(barPart)"
    }

    private var alertsTileSubtitle: String {
        var parts: [String] = []
        if phoneNotifier.enabled { parts.append("iCloud") }
        if phoneNotifier.webhookEnabled && phoneNotifier.detectedWebhookProvider.isValid {
            parts.append(phoneNotifier.detectedWebhookProvider.label)
        }
        if desktopAlerts.bannerEnabled { parts.append(L10n.tr("横幅", "Banner")) }
        if desktopAlerts.soundEnabled { parts.append(L10n.tr("音效", "Sound")) }
        if parts.isEmpty {
            return quiet.quietHoursEnabled
                ? L10n.tr("勿扰 \(quiet.scheduleLabel)", "Quiet \(quiet.scheduleLabel)")
                : L10n.tr("未开启推送与音效", "Push & sound off")
        }
        return parts.prefix(2).joined(separator: " · ")
    }

    private var behaviorTileSubtitle: String {
        if relay.config.enabled {
            if relay.config.defaultMode == .auto {
                return L10n.tr(
                    "流转 · 智能自动",
                    "Relay · Auto"
                )
            }
            let target = relay.config.defaultTarget.shortName
            let mode = relay.config.defaultMode.displayName
            return L10n.tr("流转 \(target) · \(mode)", "Relay \(target) · \(mode)")
        }
        let stall = L10n.tr("卡顿 \(engine.stallThresholdShortLabel)", "Stall \(engine.stallThresholdShortLabel)")
        let hk = shortcuts.hotkeysEnabled ? L10n.tr("快捷键开", "Hotkeys") : L10n.tr("快捷键关", "No keys")
        return "\(stall) · \(hk)"
    }
}

private struct QuietTileTrailingBadgeView: View {
    @ObservedObject var quiet: QuietModeController
    @ObservedObject var clock: PopoverClockState
    let badgeColor: Color
    let hovered: Bool

    var body: some View {
        if let badge = quiet.statusBadgeText(now: clock.now) {
            Text(badge)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(badgeColor)
                .padding(.horizontal, 5.5)
                .padding(.vertical, 1.5)
                .background(badgeColor.opacity(0.20), in: Capsule())
        } else {
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color.white.opacity(hovered ? 0.80 : 0.48))
                .offset(x: hovered ? 2.0 : 0.0)
        }
    }
}

private struct GroupedSettingTileView: View {
    let id: String
    let icon: String
    let iconColor: Color
    let title: String
    let subtitle: String
    let staticBadge: String?
    let badgeColor: Color
    let quietClockSource: (QuietModeController, PopoverClockState)?
    @ObservedObject var hoverState: PopoverHoverState
    let action: () -> Void

    var body: some View {
        let hovered = hoverState.tileId == id
        Button(action: action) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5.5) {
                    Image(systemName: icon)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(iconColor)
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.95))
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    if let (q, clk) = quietClockSource {
                        QuietTileTrailingBadgeView(quiet: q, clock: clk, badgeColor: badgeColor, hovered: hovered)
                    } else if let badge = staticBadge {
                        Text(badge)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(badgeColor)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(badgeColor.opacity(0.20), in: Capsule())
                    } else {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(hovered ? 0.80 : 0.48))
                            .offset(x: hovered ? 2.0 : 0.0)
                    }
                }

                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.white.opacity(0.72))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 11.5)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(hovered ? Color.white.opacity(0.06) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(hovered ? Color.white.opacity(0.22) : Color.clear, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(TactileButtonStyle(pressScale: 0.972))
        .liquidGlassCard(cornerRadius: 14)
        .animation(IrisMotion.micro, value: hovered)
        .onHover { isOver in
            if isOver {
                hoverState.tileId = id
            } else if hoverState.tileId == id {
                hoverState.tileId = nil
            }
        }
    }
}

private struct FooterBarSection: View {
    let app: AppController
    @ObservedObject var engine: AgentStateEngine
    @ObservedObject var quiet: QuietModeController

    var body: some View {
        HStack(spacing: 6) {
            Button(action: {
                engine.clearAll()
                app.showToast(L10n.tr("指示灯已重置", "LED reset"))
            }) {
                Label(L10n.tr("重置灯效", "Reset"), systemImage: "arrow.counterclockwise")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(engine.sessions.isEmpty ? Color.white.opacity(0.36) : Color.white.opacity(0.78))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
            }
            .buttonStyle(.plain)
            .disabled(engine.sessions.isEmpty)

            Button(action: {
                app.toggleQuickSnooze()
            }) {
                Label(
                    quiet.isSnoozed ? L10n.tr("恢复提醒", "Resume") : L10n.tr("暂挂 30m", "Snooze"),
                    systemImage: quiet.isSnoozed ? "bell.fill" : "moon.zzz"
                )
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(quiet.isSnoozed ? Color(red: 0.68, green: 0.72, blue: 1.0) : Color.white.opacity(0.78))
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
            }
            .buttonStyle(.plain)
            .help(L10n.tr("快捷键 ⌥⌘S 切换暂挂 30 分钟", "Shortcut ⌥⌘S toggles 30m snooze"))

            Spacer(minLength: 4)

            Button(action: {
                app.onRequestQuit?()
            }) {
                Label(L10n.tr("退出", "Quit"), systemImage: "power")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.78))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 2)
    }
}

// MARK: - Keyable Floating Liquid Glass Menu Bar Panel (Zero-Jump Top-Pinned Canvas)

private final class FloatingGlassPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// MARK: - Native Menu Bar Panel Delegate

final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let reopenNotification = Notification.Name("com.agentiris.openPopover")

    private var controller: AppController?
    private var statusItem: NSStatusItem?
    private var panel: FloatingGlassPanel?
    private var hostingController: NSHostingController<PopoverContentView>?
    private var globalClickMonitor: Any?
    private var localKeyMonitor: Any?
    private var lastPopoverCloseAt: Date = .distantPast
    private var isPanelOpen: Bool = false
    private var closeGen: Int = 0
    private var reopenObserver: NSObjectProtocol?
    private var sigTermSource: DispatchSourceSignal?
    private var sigIntSource: DispatchSourceSignal?

    private var statusCancellables = Set<AnyCancellable>()
    private var menuBarOverlayPanel: NSPanel?
    private var menuBarCapsuleView: MenuBarCapsuleLayerView?
    private var menuBarObservers: [NSObjectProtocol] = []
    private var menuBarDistObservers: [NSObjectProtocol] = []
    private var menuBarWsObservers: [NSObjectProtocol] = []
    private var badgeCurrText: String = ""
    private var lastToolTip: String = ""
    private var statusTransitionGen: Int = 0
    private var statusLitColor: MagSafeColor = .system
    private var statusIsLit: Bool = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let bundleId = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
                .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            if let existing = others.first {
                DistributedNotificationCenter.default().post(name: Self.reopenNotification, object: nil)
                existing.activate()
                NSApp.terminate(nil)
                return
            }
        }

        NSApp.setActivationPolicy(.accessory)
        setupMainMenu()

        let ctrl = AppController()
        controller = ctrl
        ctrl.onStatusTooltipRefresh = { [weak self] in
            DispatchQueue.main.async {
                self?.refreshToolTip()
            }
        }
        ctrl.onMasterClockTick = { [weak self] tickNow in
            self?.updateMenuBarTitle(now: tickNow)
        }
        ctrl.onRequestTogglePopover = { [weak self] in
            guard let self else { return }
            if self.isPanelOpen {
                self.closePopover()
            } else {
                self.showPopover()
            }
        }
        ctrl.onRequestOpenPopover = { [weak self] in
            self?.showPopover()
        }
        ctrl.onRequestClosePopover = { [weak self] in
            self?.closePopover()
        }
        ctrl.onRequestQuit = { [weak self] in
            self?.quitApp()
        }

        installSignalHandlers()
        setupMenuBarAndPopover()

        reopenObserver = DistributedNotificationCenter.default().addObserver(
            forName: Self.reopenNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.showPopover()
        }

        let launchedHidden = CommandLine.arguments.contains("--hidden")
        if !launchedHidden {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.showPopover()
            }
            ctrl.driver.promptPrivilegeIfNeeded { _, msg in
                ctrl.showToast(msg)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            ctrl.desktopAlerts.requestAuthorizationOnLaunchIfNeeded()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        cleanupMonitors()
        controller?.shutdown()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPopover()
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            controller?.handleURLScheme(url)
        }
    }

    private func installSignalHandlers() {
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)

        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSrc.setEventHandler { [weak self] in
            self?.cleanupMonitors()
            self?.controller?.shutdown()
            exit(0)
        }
        termSrc.resume()
        sigTermSource = termSrc

        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSrc.setEventHandler { [weak self] in
            self?.cleanupMonitors()
            self?.controller?.shutdown()
            exit(0)
        }
        intSrc.resume()
        sigIntSource = intSrc
    }

    /// Enables native ⌘W (close popover) and ⌘Q (quit cleanly) shortcuts in accessory mode
    private func setupMainMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)

        let appMenu = NSMenu()
        let closeItem = NSMenuItem(title: L10n.tr("关闭面板", "Close Panel"), action: #selector(closePopover), keyEquivalent: "w")
        closeItem.target = self
        appMenu.addItem(closeItem)
        appMenu.addItem(.separator())

        let quitItem = NSMenuItem(title: L10n.tr("退出 AgentIris", "Quit AgentIris"), action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        appMenu.addItem(quitItem)

        appMenuItem.submenu = appMenu
        NSApp.mainMenu = mainMenu
    }

    private func setupMenuBarAndPopover() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem = item
        if let button = item.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.title = ""
            button.image = nil
            button.imagePosition = .noImage
        }
        setupMenuBarOverlayPanel()
        refreshToolTip()
        updateMenuBarTitle(now: Date())

        guard let controller = controller else { return }

        // Transparent borderless top-pinned NSPanel: NSWindow never resizes while open, letting
        // SwiftUI smoothly animate the rounded Liquid Glass card purely downward at 120fps!
        // Content hosting controller is attached lazily on open and detached after close so
        // hidden Liquid Glass layouts burn 0.0% background CPU and zero extra GPU memory.
        let p = FloatingGlassPanel(
            contentRect: NSRect(x: 0, y: 0, width: 492, height: 740),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false // SwiftUI draws the exact rounded elevation shadow on the visible glass card
        p.level = .statusBar
        p.appearance = NSAppearance(named: .darkAqua)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        panel = p

        // Status bar dot mirrors the exact two-phase MagSafe optical fade as the popover orb.
        controller.driver.liveLedColorPublisher
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] color in
                self?.fadeStatusBarIcon(to: color)
            }
            .store(in: &statusCancellables)

        L10n.shared.$preference
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.setupMainMenu()
                self?.refreshToolTip()
            }
            .store(in: &statusCancellables)
    }

    @objc private func togglePopover(_ sender: Any?) {
        if let event = NSApp.currentEvent,
           event.type == .rightMouseUp || (event.type == .leftMouseUp && event.modifierFlags.contains(.control)) {
            showQuickContextMenu()
            return
        }
        if isPanelOpen {
            closePopover()
        } else {
            if Date().timeIntervalSince(lastPopoverCloseAt) < 0.20 {
                return
            }
            showPopover()
        }
    }

    private func showQuickContextMenu() {
        guard let item = statusItem, let controller = controller else { return }
        closePopover()
        controller.quiet.recompute()

        let menu = NSMenu()

        let headerTitle = toolTipText()
        let headerItem = NSMenuItem(title: headerTitle, action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)
        menu.addItem(.separator())

        if controller.quiet.isSnoozed {
            let rem = controller.quiet.remainingSnoozeMinutes()
            let resumeItem = NSMenuItem(
                title: L10n.tr("立即恢复提醒（剩余 \(rem) 分钟）", "Resume Alerts Now (\(rem)m left)"),
                action: #selector(ctxCancelSnooze),
                keyEquivalent: ""
            )
            resumeItem.target = self
            menu.addItem(resumeItem)
        } else {
            let snoozeItem = NSMenuItem(
                title: L10n.tr("暂停灯效与推送 30 分钟", "Snooze LED & Push (30m)"),
                action: #selector(ctxSnooze30),
                keyEquivalent: ""
            )
            snoozeItem.target = self
            menu.addItem(snoozeItem)
        }

        let resetItem = NSMenuItem(
            title: L10n.tr("重置指示灯", "Reset LED"),
            action: #selector(ctxResetLed),
            keyEquivalent: ""
        )
        resetItem.target = self
        resetItem.isEnabled = !controller.engine.sessions.isEmpty
        menu.addItem(resetItem)

        menu.addItem(.separator())

        let edgeItem = NSMenuItem(
            title: L10n.tr("屏幕四周微光（\(controller.edgeIris.intensityPercent)%）", "Screen Edge Glow (\(controller.edgeIris.intensityPercent)%)"),
            action: #selector(ctxToggleEdgeIris),
            keyEquivalent: ""
        )
        edgeItem.target = self
        edgeItem.state = controller.edgeIris.enabled ? .on : .off
        menu.addItem(edgeItem)

        let pushItem = NSMenuItem(
            title: L10n.tr("原生手机推送（iCloud）", "Native Phone Push (iCloud)"),
            action: #selector(ctxTogglePhonePush),
            keyEquivalent: ""
        )
        pushItem.target = self
        pushItem.state = controller.phoneNotifier.enabled ? .on : .off
        menu.addItem(pushItem)

        let soundItem = NSMenuItem(
            title: L10n.tr("极简环境音效", "Subtle Ambient Sound"),
            action: #selector(ctxToggleSound),
            keyEquivalent: ""
        )
        soundItem.target = self
        soundItem.state = controller.desktopAlerts.soundEnabled ? .on : .off
        menu.addItem(soundItem)

        let quietItem = NSMenuItem(
            title: L10n.tr("夜间勿扰（\(controller.quiet.scheduleLabel)）", "Quiet Hours (\(controller.quiet.scheduleLabel))"),
            action: #selector(ctxToggleQuietHours),
            keyEquivalent: ""
        )
        quietItem.target = self
        quietItem.state = controller.quiet.quietHoursEnabled ? .on : .off
        menu.addItem(quietItem)

        menu.addItem(.separator())

        let openItem = NSMenuItem(
            title: L10n.tr("打开主面板", "Open Panel"),
            action: #selector(ctxOpenPopover),
            keyEquivalent: ""
        )
        openItem.target = self
        menu.addItem(openItem)

        let quitItem = NSMenuItem(
            title: L10n.tr("退出 AgentIris", "Quit AgentIris"),
            action: #selector(quitApp),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        item.button?.performClick(nil)
        item.menu = nil
    }

    @objc private func ctxSnooze30() {
        controller?.quiet.snooze(minutes: 30)
        controller?.showToast(L10n.tr("已暂停灯效与推送 30 分钟", "Snoozed LED & push for 30 minutes"))
    }

    @objc private func ctxCancelSnooze() {
        controller?.quiet.cancelSnooze()
        controller?.showToast(L10n.tr("已恢复灯效与推送", "LED & push alerts resumed"))
    }

    @objc private func ctxResetLed() {
        controller?.engine.clearAll()
    }

    @objc private func ctxToggleEdgeIris() {
        guard let ctrl = controller else { return }
        ctrl.edgeIris.enabled.toggle()
    }

    @objc private func ctxTogglePhonePush() {
        guard let ctrl = controller else { return }
        ctrl.phoneNotifier.setEnabledWithAuthorization(!ctrl.phoneNotifier.enabled)
    }

    @objc private func ctxToggleQuietHours() {
        guard let ctrl = controller else { return }
        ctrl.quiet.quietHoursEnabled.toggle()
    }

    @objc private func ctxToggleSound() {
        guard let ctrl = controller else { return }
        ctrl.desktopAlerts.soundEnabled.toggle()
    }

    @objc private func ctxOpenPopover() {
        showPopover()
    }

    private func positionPanelUnderStatusItem(_ p: NSPanel) {
        guard let button = statusItem?.button,
              let btnWindow = button.window else { return }
        let btnFrame = btnWindow.frame
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(btnFrame) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }

        let panelW: CGFloat = 492 // 380pt glass card + 56pt shadow bleed per side so Gaussian shadows never clip
        let cardInsetX: CGFloat = 56
        let panelH: CGFloat = min(760, max(540, visible.height - 6))

        // Center the 380pt card beneath the menu bar dot, keeping >= 8pt margin from screen edges
        var originX = btnFrame.midX - panelW / 2.0
        let minX = visible.minX - cardInsetX + 8
        let maxX = visible.maxX - panelW + cardInsetX - 8
        originX = max(minX, min(maxX, originX))

        // Pin the TOP of the transparent canvas directly below the menu bar button
        let topY = min(visible.maxY, btnFrame.minY) - 2
        let originY = topY - panelH
        p.setFrame(NSRect(x: round(originX), y: round(originY), width: panelW, height: panelH), display: false)
    }

    private func attachPopoverHostingIfNeeded(to p: NSPanel, controller: AppController) {
        if hostingController != nil, p.contentViewController === hostingController {
            return
        }
        let view = PopoverContentView(app: controller)
        let hosting = NSHostingController(rootView: view)
        hosting.safeAreaRegions = []
        hosting.sizingOptions = []
        hosting.view.wantsLayer = true
        hosting.view.layer?.isOpaque = false
        hosting.view.layer?.backgroundColor = CGColor.clear
        hostingController = hosting
        p.contentViewController = hosting
    }

    private func showPopover() {
        guard let p = panel, let controller = controller else { return }
        closeGen += 1
        isPanelOpen = true

        let openNow = Date()
        controller.refreshAllDetected(clearIcons: false)
        controller.setPopoverVisible(true, now: openNow)
        updateMenuBarTitle(now: openNow)
        syncMenuBarOverlayFrame()
        attachPopoverHostingIfNeeded(to: p, controller: controller)
        positionPanelUnderStatusItem(p)

        controller.panelPresented = false
        NSApp.activate(ignoringOtherApps: true)
        p.makeKeyAndOrderFront(nil)
        let gen = closeGen
        DispatchQueue.main.async { [weak self] in
            guard let self, self.closeGen == gen, self.isPanelOpen else { return }
            withAnimation(.spring(response: 0.24, dampingFraction: 0.88)) {
                controller.panelPresented = true
            }
        }
        installGlobalClickMonitor()
    }

    @objc private func closePopover() {
        guard isPanelOpen else { return }
        isPanelOpen = false
        lastPopoverCloseAt = Date()
        removeGlobalClickMonitor()

        closeGen += 1
        let gen = closeGen
        withAnimation(.easeOut(duration: 0.13)) {
            controller?.panelPresented = false
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
            guard let self, self.closeGen == gen, !self.isPanelOpen else { return }
            self.panel?.orderOut(nil)
            self.panel?.contentViewController = nil
            self.hostingController = nil
            self.controller?.setPopoverVisible(false)
        }
    }

    private func installGlobalClickMonitor() {
        removeGlobalClickMonitor()
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, self.isPanelOpen else { return }
            let clickLoc = NSEvent.mouseLocation
            if let btnFrame = self.statusItem?.button?.window?.frame, btnFrame.contains(clickLoc) {
                return
            }
            self.closePopover()
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53, self?.isPanelOpen == true { // Escape key
                self?.closePopover()
                return nil
            }
            return event
        }
    }

    private func removeGlobalClickMonitor() {
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalClickMonitor = nil
        }
        if let keyMon = localKeyMonitor {
            NSEvent.removeMonitor(keyMon)
            localKeyMonitor = nil
        }
    }

    private func cleanupMonitors() {
        removeGlobalClickMonitor()
        for obs in menuBarObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        menuBarObservers.removeAll()
        for obs in menuBarDistObservers {
            DistributedNotificationCenter.default().removeObserver(obs)
        }
        menuBarDistObservers.removeAll()
        for obs in menuBarWsObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        menuBarWsObservers.removeAll()
        menuBarOverlayPanel?.orderOut(nil)
        menuBarOverlayPanel?.close()
        menuBarOverlayPanel = nil
        menuBarCapsuleView = nil
        if let obs = reopenObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
            reopenObserver = nil
        }
    }

    // MARK: - Menu Bar Live Capsule (Zero-Leak Pure Core Animation GPU Overlay)

    private func setupMenuBarOverlayPanel() {
        let overlay = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 22, height: 22),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        overlay.isOpaque = false
        overlay.backgroundColor = .clear
        overlay.hasShadow = false
        overlay.ignoresMouseEvents = true
        overlay.hidesOnDeactivate = false
        overlay.isReleasedWhenClosed = false
        overlay.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        overlay.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]

        let capsule = MenuBarCapsuleLayerView(
            frame: NSRect(x: 0, y: 0, width: 22, height: 22),
            font: Self.menuBarMeasureFont
        )
        capsule.autoresizingMask = [.width, .height]
        overlay.contentView = capsule
        menuBarOverlayPanel = overlay
        menuBarCapsuleView = capsule

        let nc = NotificationCenter.default
        if let btnWin = statusItem?.button?.window {
            menuBarObservers.append(
                nc.addObserver(forName: NSWindow.didMoveNotification, object: btnWin, queue: .main) { [weak self] _ in
                    self?.syncMenuBarOverlayFrame()
                }
            )
            menuBarObservers.append(
                nc.addObserver(forName: NSWindow.didResizeNotification, object: btnWin, queue: .main) { [weak self] _ in
                    self?.syncMenuBarOverlayFrame()
                }
            )
        }
        menuBarObservers.append(
            nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                self?.syncMenuBarOverlayFrame()
            }
        )
        menuBarWsObservers.append(
            NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.syncMenuBarOverlayFrame()
            }
        )
        menuBarDistObservers.append(
            DistributedNotificationCenter.default().addObserver(forName: Notification.Name("AppleInterfaceThemeChangedNotification"), object: nil, queue: .main) { [weak self] _ in
                self?.syncMenuBarOverlayFrame()
            }
        )

        syncMenuBarOverlayFrame()
        DispatchQueue.main.async { [weak self] in
            self?.syncMenuBarOverlayFrame()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.syncMenuBarOverlayFrame()
        }
    }

    private func syncMenuBarOverlayFrame() {
        guard let overlay = menuBarOverlayPanel,
              let button = statusItem?.button,
              let btnWin = button.window else { return }

        // Attach window observers lazily if statusItem.button.window was nil during initial launch.
        if menuBarObservers.count <= 1 {
            let nc = NotificationCenter.default
            menuBarObservers.append(
                nc.addObserver(forName: NSWindow.didMoveNotification, object: btnWin, queue: .main) { [weak self] _ in
                    self?.syncMenuBarOverlayFrame()
                }
            )
            menuBarObservers.append(
                nc.addObserver(forName: NSWindow.didResizeNotification, object: btnWin, queue: .main) { [weak self] _ in
                    self?.syncMenuBarOverlayFrame()
                }
            )
        }

        let rectInWin = button.convert(button.bounds, to: nil)
        let screenRect = btnWin.convertToScreen(rectInWin)
        guard screenRect.width > 1, screenRect.height > 1 else { return }

        let targetFrame = NSRect(
            x: round(screenRect.origin.x),
            y: round(screenRect.origin.y),
            width: ceil(screenRect.width),
            height: ceil(screenRect.height)
        )
        if overlay.frame != targetFrame {
            overlay.setFrame(targetFrame, display: false)
        }
        if overlay.appearance?.name != button.effectiveAppearance.name {
            overlay.appearance = button.effectiveAppearance
        }

        let screen = NSScreen.screens.first(where: { $0.frame.intersects(targetFrame) }) ?? NSScreen.main
        let onBar = NSMenu.menuBarVisible() && btnWin.isVisible && (screen.map { targetFrame.minY < $0.frame.maxY - 2 } ?? true)
        if onBar {
            if overlay.alphaValue < 0.99 { overlay.alphaValue = 1.0 }
            if !overlay.isVisible { overlay.orderFrontRegardless() }
        } else {
            if overlay.alphaValue > 0.01 { overlay.alphaValue = 0.0 }
        }
    }

    private static let menuBarMeasureFont: NSFont = {
        let base = NSFont.monospacedDigitSystemFont(ofSize: 12.0, weight: .medium)
        if let desc = base.fontDescriptor.withDesign(.rounded),
           let rounded = NSFont(descriptor: desc, size: 12.0) {
            return rounded
        }
        return base
    }()

    private func updateMenuBarTitle(now: Date) {
        guard let item = statusItem, let controller else { return }
        let text: String
        switch controller.menuBarStyle {
        case .dotOnly:
            text = ""
        case .dotAndCount:
            let activeCount = controller.engine.activeSessionCount
            text = activeCount > 0 ? "\(activeCount)" : ""
        case .dotAndTimer:
            if let started = controller.engine.activeRunStartedAt {
                text = AgentRowModel.formatClockTimer(since: started, now: now)
            } else {
                text = ""
            }
        }

        guard text != badgeCurrText else { return }
        badgeCurrText = text

        if text.isEmpty {
            item.length = NSStatusItem.squareLength
            menuBarCapsuleView?.setText("")
            syncMenuBarOverlayFrame()
            DispatchQueue.main.async { [weak self] in
                self?.syncMenuBarOverlayFrame()
            }
            return
        }

        let textW = ceil((text as NSString).size(withAttributes: [.font: Self.menuBarMeasureFont]).width)
        let targetLen = max(36.0, ceil(10.0 + 5.0 + textW + 14.0))
        let lengthChanged = abs(item.length - targetLen) > 0.5
        if lengthChanged {
            item.length = targetLen
        }
        menuBarCapsuleView?.setText(text)
        syncMenuBarOverlayFrame()
        if lengthChanged {
            DispatchQueue.main.async { [weak self] in
                self?.syncMenuBarOverlayFrame()
            }
        }
    }

    private func fadeStatusBarIcon(to next: MagSafeColor) {
        controller?.edgeIris.transition(to: next)

        if next == .system && statusLitColor == .system && !statusIsLit {
            return
        }
        statusTransitionGen += 1
        let gen = statusTransitionGen

        if next == .off || next == .system {
            statusIsLit = false
            menuBarCapsuleView?.setLed(color: nil, opacity: 0.0, duration: MagSafeOptics.fadeOutToDark)
            if next == .system {
                DispatchQueue.main.asyncAfter(deadline: .now() + MagSafeOptics.fadeOutToDark) { [weak self] in
                    guard let self, gen == self.statusTransitionGen else { return }
                    self.statusLitColor = .system
                    self.menuBarCapsuleView?.setLed(color: .system, opacity: 0.0, duration: 0.0)
                }
            }
            return
        }

        let needsTwoPhase = statusIsLit && statusLitColor != next
        if needsTwoPhase {
            statusIsLit = false
            menuBarCapsuleView?.setLed(color: nil, opacity: 0.0, duration: MagSafeOptics.twoPhaseFadeOut)
            DispatchQueue.main.asyncAfter(deadline: .now() + MagSafeOptics.twoPhaseSwitchDelay) { [weak self] in
                guard let self, gen == self.statusTransitionGen else { return }
                self.statusLitColor = next
                self.statusIsLit = true
                self.menuBarCapsuleView?.setLed(color: next, opacity: 1.0, duration: MagSafeOptics.fadeInFromDark)
            }
        } else {
            statusLitColor = next
            statusIsLit = true
            menuBarCapsuleView?.setLed(color: next, opacity: 1.0, duration: MagSafeOptics.fadeInFromDark)
        }
    }

    private func refreshToolTip() {
        let next = toolTipText()
        guard next != lastToolTip else { return }
        lastToolTip = next
        statusItem?.button?.toolTip = next
    }

    private func toolTipText() -> String {
        guard let controller = controller else { return "AgentIris" }
        let st = controller.engine.effectiveState.displayName
        let n = controller.engine.activeSessionCount
        var base = n == 0
            ? "AgentIris · \(st)"
            : L10n.tr("AgentIris · \(st) · \(n) 个活跃会话", "AgentIris · \(st) · \(n) active")
        if let q = controller.quiet.statusBadgeText() {
            base += " · \(q)"
        }
        return base
    }

    @objc private func quitApp() {
        closePopover()
        cleanupMonitors()
        controller?.shutdown()
        NSApp.terminate(nil)
    }
}

/// Pure Core Animation menu bar capsule (10pt MagSafe LED + rolling monospaced-digit timer).
/// Uses a bounded pool of reusable `CATextLayer` digit slots with pure-GPU animations instead of
/// `NSHostingView` + `.contentTransition(.numericText)`, avoiding macOS 27 SwiftUICore nested
/// `DisplayList.ViewUpdater` accumulation (~35% CPU & +2 MB/s leak during active runs).
private final class MenuBarCapsuleLayerView: NSView {
    private struct DigitSlot {
        let clip: CALayer
        let current: CATextLayer
        let outgoing: CATextLayer
    }

    private let labelFont: NSFont
    private let dotSize: CGFloat = 10.0
    private let dotGap: CGFloat = 5.0
    private let baseDotLayer = CAShapeLayer()
    private let litDotLayer = CAShapeLayer()
    private let textContainer = CALayer()
    private var slots: [DigitSlot] = []
    private var currentChars: [Character] = []
    private var currentLitColor: MagSafeColor = .system
    private var currentLitOpacity: Float = 0.0

    override var isFlipped: Bool { true }

    init(frame frameRect: NSRect, font: NSFont) {
        self.labelFont = font
        super.init(frame: frameRect)
        wantsLayer = true
        guard let root = layer else { return }
        root.backgroundColor = CGColor.clear

        let dotPath = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: dotSize, height: dotSize), transform: nil)
        baseDotLayer.path = dotPath
        baseDotLayer.opacity = 0.42
        root.addSublayer(baseDotLayer)

        litDotLayer.path = dotPath
        litDotLayer.fillColor = CGColor.clear
        litDotLayer.opacity = 0.0
        root.addSublayer(litDotLayer)

        root.addSublayer(textContainer)
        applyAppearanceAndScale()
        layoutLayers()
    }

    required init?(coder: NSCoder) {
        self.labelFont = NSFont.monospacedDigitSystemFont(ofSize: 12.0, weight: .medium)
        super.init(coder: coder)
    }

    override func layout() {
        super.layout()
        layoutLayers()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearanceAndScale()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyAppearanceAndScale()
    }

    func setLed(color: MagSafeColor?, opacity: Double, duration: Double) {
        let targetLit = Float(max(0.0, min(1.0, opacity)))
        let targetBase = Float(0.42 * (1.0 - Double(targetLit) * 0.75))

        if let color {
            currentLitColor = color
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            litDotLayer.fillColor = Self.cgColor(for: color)
            CATransaction.commit()
        }

        let fromLit = litDotLayer.presentation()?.opacity ?? litDotLayer.opacity
        let fromBase = baseDotLayer.presentation()?.opacity ?? baseDotLayer.opacity
        litDotLayer.removeAnimation(forKey: "ledOpacity")
        baseDotLayer.removeAnimation(forKey: "baseOpacity")

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        litDotLayer.opacity = targetLit
        baseDotLayer.opacity = targetBase
        CATransaction.commit()
        currentLitOpacity = targetLit

        guard duration > 0.01 else { return }
        let timing = CAMediaTimingFunction(name: .easeInEaseOut)

        if abs(targetLit - fromLit) > 0.004 {
            let anim = CABasicAnimation(keyPath: "opacity")
            anim.fromValue = fromLit
            anim.toValue = targetLit
            anim.duration = duration
            anim.timingFunction = timing
            litDotLayer.add(anim, forKey: "ledOpacity")
        }
        if abs(targetBase - fromBase) > 0.004 {
            let anim = CABasicAnimation(keyPath: "opacity")
            anim.fromValue = fromBase
            anim.toValue = targetBase
            anim.duration = duration
            anim.timingFunction = timing
            baseDotLayer.add(anim, forKey: "baseOpacity")
        }
    }

    func setText(_ newText: String) {
        let nextChars = Array(newText)
        guard nextChars != currentChars else { return }
        let oldChars = currentChars
        let sameCount = (nextChars.count == oldChars.count) && !oldChars.isEmpty
        currentChars = nextChars

        let scale = currentBackingScale()
        let fg = resolvedLabelColor(alpha: 0.92)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        while slots.count > nextChars.count {
            let extra = slots.removeLast()
            extra.clip.removeFromSuperlayer()
        }
        while slots.count < nextChars.count {
            let slot = makeSlot(scale: scale, foreground: fg)
            textContainer.addSublayer(slot.clip)
            slots.append(slot)
        }

        layoutLayers()

        if !sameCount {
            for (idx, ch) in nextChars.enumerated() {
                let slot = slots[idx]
                slot.current.removeAllAnimations()
                slot.outgoing.removeAllAnimations()
                slot.current.string = String(ch)
                slot.current.opacity = 1.0
                slot.current.transform = CATransform3DIdentity
                slot.outgoing.string = ""
                slot.outgoing.opacity = 0.0
                slot.outgoing.transform = CATransform3DIdentity
            }
            CATransaction.commit()
            return
        }

        // Same character count: smoothly roll only the digits that actually changed.
        let timing = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        let rollDuration: CFTimeInterval = 0.24
        let rollOffset: CGFloat = 9.0

        for (idx, ch) in nextChars.enumerated() {
            let oldCh = oldChars[idx]
            let slot = slots[idx]
            guard ch != oldCh else { continue }

            slot.current.removeAllAnimations()
            slot.outgoing.removeAllAnimations()

            slot.outgoing.string = String(oldCh)
            slot.outgoing.opacity = 0.0
            slot.outgoing.transform = CATransform3DMakeTranslation(0, -rollOffset, 0)

            slot.current.string = String(ch)
            slot.current.opacity = 1.0
            slot.current.transform = CATransform3DIdentity

            let outPos = CABasicAnimation(keyPath: "transform.translation.y")
            outPos.fromValue = 0.0
            outPos.toValue = -rollOffset
            outPos.duration = rollDuration
            outPos.timingFunction = timing

            let outFade = CABasicAnimation(keyPath: "opacity")
            outFade.fromValue = 1.0
            outFade.toValue = 0.0
            outFade.duration = rollDuration * 0.85
            outFade.timingFunction = timing

            let inPos = CABasicAnimation(keyPath: "transform.translation.y")
            inPos.fromValue = rollOffset
            inPos.toValue = 0.0
            inPos.duration = rollDuration
            inPos.timingFunction = timing

            let inFade = CABasicAnimation(keyPath: "opacity")
            inFade.fromValue = 0.0
            inFade.toValue = 1.0
            inFade.duration = rollDuration
            inFade.timingFunction = timing

            slot.outgoing.add(outPos, forKey: "rollOutY")
            slot.outgoing.add(outFade, forKey: "rollOutAlpha")
            slot.current.add(inPos, forKey: "rollInY")
            slot.current.add(inFade, forKey: "rollInAlpha")
        }

        CATransaction.commit()
    }

    private func makeSlot(scale: CGFloat, foreground: CGColor) -> DigitSlot {
        let clip = CALayer()
        clip.masksToBounds = true
        clip.contentsScale = scale

        func configureText(_ layer: CATextLayer) {
            layer.font = labelFont
            layer.fontSize = labelFont.pointSize
            layer.foregroundColor = foreground
            layer.alignmentMode = .center
            layer.contentsScale = scale
            layer.isWrapped = false
        }

        let current = CATextLayer()
        configureText(current)
        let outgoing = CATextLayer()
        configureText(outgoing)
        outgoing.opacity = 0.0

        clip.addSublayer(outgoing)
        clip.addSublayer(current)
        return DigitSlot(clip: clip, current: current, outgoing: outgoing)
    }

    private func layoutLayers() {
        let w = bounds.width
        let h = bounds.height
        guard w > 1, h > 1 else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let lineHeight = ceil(labelFont.ascender - labelFont.descender) + 2.0
        var charWidths: [CGFloat] = []
        var totalTextW: CGFloat = 0
        for ch in currentChars {
            let cw = ceil((String(ch) as NSString).size(withAttributes: [.font: labelFont]).width)
            charWidths.append(cw)
            totalTextW += cw
        }

        let hasText = !currentChars.isEmpty
        let groupW = dotSize + (hasText ? (dotGap + totalTextW) : 0)
        let startX = round((w - groupW) * 0.5)
        let dotY = round((h - dotSize) * 0.5)
        let dotFrame = CGRect(x: startX, y: dotY, width: dotSize, height: dotSize)
        baseDotLayer.frame = dotFrame
        litDotLayer.frame = dotFrame

        textContainer.frame = bounds
        if hasText {
            var cursorX = startX + dotSize + dotGap
            let slotY = round((h - lineHeight) * 0.5)
            for (idx, slot) in slots.enumerated() where idx < charWidths.count {
                let cw = charWidths[idx]
                let slotFrame = CGRect(x: cursorX, y: slotY, width: cw, height: lineHeight)
                slot.clip.frame = slotFrame
                let inner = CGRect(x: 0, y: 0, width: cw, height: lineHeight)
                slot.current.frame = inner
                slot.outgoing.frame = inner
                cursorX += cw
            }
        }

        CATransaction.commit()
    }

    private func applyAppearanceAndScale() {
        let scale = currentBackingScale()
        let baseDotColor = resolvedLabelColor(alpha: 1.0)
        let textColor = resolvedLabelColor(alpha: 0.92)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        baseDotLayer.contentsScale = scale
        baseDotLayer.fillColor = baseDotColor
        litDotLayer.contentsScale = scale
        litDotLayer.fillColor = Self.cgColor(for: currentLitColor)
        for slot in slots {
            slot.clip.contentsScale = scale
            slot.current.contentsScale = scale
            slot.current.foregroundColor = textColor
            slot.outgoing.contentsScale = scale
            slot.outgoing.foregroundColor = textColor
        }
        CATransaction.commit()
    }

    private func currentBackingScale() -> CGFloat {
        max(1.0, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
    }

    private func resolvedLabelColor(alpha: CGFloat) -> CGColor {
        var cg = NSColor.labelColor.withAlphaComponent(alpha).cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            cg = NSColor.labelColor.withAlphaComponent(alpha).cgColor
        }
        return cg
    }

    private static func cgColor(for color: MagSafeColor) -> CGColor {
        switch color {
        case .green: return CGColor(red: 0.16, green: 0.89, blue: 0.36, alpha: 1.0)
        case .orange: return CGColor(red: 1.00, green: 0.54, blue: 0.04, alpha: 1.0)
        case .off, .system: return CGColor.clear
        }
    }
}

@main
enum AgentIrisEntry {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
