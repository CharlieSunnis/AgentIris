import AppKit
import CoreGraphics
import EventKit
import Foundation

enum RemindersAuthState: Equatable {
    case notDetermined
    case authorized
    case denied
}

enum WebhookProvider: Equatable {
    case empty
    case invalid
    case bark
    case feishu
    case wecom
    case dingtalk
    case ntfy
    case discord
    case slack
    case generic

    var label: String {
        switch self {
        case .empty: return ""
        case .invalid: return L10n.tr("URL 无效", "Invalid URL")
        case .bark: return "Bark"
        case .feishu: return L10n.tr("飞书", "Feishu")
        case .wecom: return L10n.tr("企业微信", "WeCom")
        case .dingtalk: return L10n.tr("钉钉", "DingTalk")
        case .ntfy: return "ntfy"
        case .discord: return "Discord"
        case .slack: return "Slack"
        case .generic: return "Webhook"
        }
    }

    var isValid: Bool {
        self != .empty && self != .invalid
    }

    static func detect(from raw: String) -> WebhookProvider {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = url.host?.lowercased(), !host.isEmpty else {
            return .invalid
        }
        let full = trimmed.lowercased()
        if host.contains("api.day.app") || full.contains("/bark/") { return .bark }
        if host.contains("open.feishu.cn") || host.contains("open.larksuite.com") { return .feishu }
        if host.contains("qyapi.weixin.qq.com") { return .wecom }
        if host.contains("oapi.dingtalk.com") { return .dingtalk }
        if host.contains("ntfy.sh") || host.hasPrefix("ntfy.") { return .ntfy }
        if host.contains("discord.com") || host.contains("discordapp.com") { return .discord }
        if host.contains("hooks.slack.com") { return .slack }
        return .generic
    }
}

/// Native phone & watch push controller:
/// 1) Primary (zero extra app): Apple EventKit Reminders synced via user's own iCloud ("AgentIris" list).
/// 2) Optional Advanced channel: single-URL auto-detected Webhook (Bark / Feishu / WeCom / DingTalk / ntfy / Discord / Slack / JSON).
/// Respects Away/Lid-Closed gating, Grace Delay (auto-cancels on lid open / resume), Quiet Hours, and Snooze.
final class NativePhoneNotifier: ObservableObject {
    static let listTitle = "AgentIris"
    static let graceOptions: [Int] = [10, 15, 30]

    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "agentiris.phonePush.enabled")
            if !enabled {
                clearAllManagedReminders()
            }
        }
    }

    @Published var onlyWhenAway: Bool {
        didSet { UserDefaults.standard.set(onlyWhenAway, forKey: "agentiris.phonePush.onlyWhenAway") }
    }

    @Published var graceSeconds: Int {
        didSet {
            let clamped = Self.graceOptions.contains(graceSeconds) ? graceSeconds : 15
            if clamped != graceSeconds { graceSeconds = clamped; return }
            UserDefaults.standard.set(graceSeconds, forKey: "agentiris.phonePush.graceSeconds")
        }
    }

    @Published var notifyWaiting: Bool {
        didSet { UserDefaults.standard.set(notifyWaiting, forKey: "agentiris.phonePush.waiting") }
    }
    @Published var notifyError: Bool {
        didSet { UserDefaults.standard.set(notifyError, forKey: "agentiris.phonePush.error") }
    }
    @Published var notifyStalled: Bool {
        didSet { UserDefaults.standard.set(notifyStalled, forKey: "agentiris.phonePush.stalled") }
    }
    @Published var notifyDone: Bool {
        didSet { UserDefaults.standard.set(notifyDone, forKey: "agentiris.phonePush.done") }
    }

    // Optional collapsible Webhook / Bark channel
    @Published var webhookEnabled: Bool {
        didSet {
            UserDefaults.standard.set(webhookEnabled, forKey: "agentiris.phonePush.webhookEnabled")
            if !webhookEnabled { cancelAllPendingWebhooks() }
        }
    }
    @Published var webhookURL: String {
        didSet {
            UserDefaults.standard.set(webhookURL, forKey: "agentiris.phonePush.webhookURL")
            if webhookURL != oldValue {
                cancelAllPendingWebhooks()
            }
        }
    }
    @Published var showWebhookSection: Bool = false
    @Published var showQuietHoursSection: Bool = false

    @Published private(set) var authState: RemindersAuthState = .notDetermined
    @Published private(set) var isICloudBacked: Bool = false
    @Published private(set) var syncSourceName: String = ""
    @Published private(set) var lastPushStatus: String?
    @Published private(set) var lastWebhookStatus: String?
    @Published private(set) var isBusy: Bool = false
    @Published private(set) var isWebhookBusy: Bool = false

    var detectedWebhookProvider: WebhookProvider {
        WebhookProvider.detect(from: webhookURL)
    }

    var anyChannelEnabled: Bool {
        enabled || (webhookEnabled && detectedWebhookProvider.isValid)
    }

    private struct QueuedEventKitOp {
        let run: (@escaping () -> Void) -> Void
        let onDropped: (() -> Void)?
    }

    private let store = EKEventStore()
    private let queue = DispatchQueue(label: "com.agentiris.phonepush", qos: .utility)
    private var ekOpQueue: [QueuedEventKitOp] = []
    private var ekOpRunning: Bool = false
    private var lastSentBySession: [String: (state: AgentLightState, at: Date)] = [:]
    private var testCleanupWork: DispatchWorkItem?
    private var pendingWebhookWorks: [String: DispatchWorkItem] = [:]
    private var pendingReminderCancelWorks: [String: DispatchWorkItem] = [:]
    private let cooldownSeconds: TimeInterval = 50
    private let awayIdleThresholdSeconds: TimeInterval = 45

    var onToast: ((String) -> Void)?
    /// Optional live lid-state provider used to re-verify away gating when a grace delay expires.
    var isLidClosedProvider: (() -> Bool)?

    init() {
        let d = UserDefaults.standard
        self.enabled = d.bool(forKey: "agentiris.phonePush.enabled")
        self.onlyWhenAway = d.object(forKey: "agentiris.phonePush.onlyWhenAway") as? Bool ?? true
        let savedGrace = d.object(forKey: "agentiris.phonePush.graceSeconds") as? Int ?? 15
        self.graceSeconds = Self.graceOptions.contains(savedGrace) ? savedGrace : 15
        self.notifyWaiting = d.object(forKey: "agentiris.phonePush.waiting") as? Bool ?? true
        self.notifyError = d.object(forKey: "agentiris.phonePush.error") as? Bool ?? true
        self.notifyStalled = d.object(forKey: "agentiris.phonePush.stalled") as? Bool ?? true
        self.notifyDone = d.object(forKey: "agentiris.phonePush.done") as? Bool ?? true
        self.webhookEnabled = d.bool(forKey: "agentiris.phonePush.webhookEnabled")
        self.webhookURL = d.string(forKey: "agentiris.phonePush.webhookURL") ?? ""
        refreshAuthStatus()
    }

    func refreshAuthStatus() {
        let status = EKEventStore.authorizationStatus(for: .reminder)
        let mapped: RemindersAuthState
        if #available(macOS 14.0, *) {
            switch status {
            case .fullAccess: mapped = .authorized
            case .notDetermined: mapped = .notDetermined
            case .denied, .restricted, .writeOnly: mapped = .denied
            @unknown default: mapped = .denied
            }
        } else {
            switch status {
            case .authorized: mapped = .authorized
            case .notDetermined: mapped = .notDetermined
            default: mapped = .denied
            }
        }

        if DispatchQueue.isMain {
            authState = mapped
        } else {
            DispatchQueue.main.async { [weak self] in self?.authState = mapped }
        }
        if mapped == .authorized {
            inspectICloudSource()
        }
    }

    func setEnabledWithAuthorization(_ next: Bool) {
        if !next {
            enabled = false
            onToast?(L10n.tr("已关闭原生手机推送", "Native phone push disabled"))
            return
        }

        refreshAuthStatus()
        switch authState {
        case .authorized:
            enabled = true
            ensureListExists()
            onToast?(L10n.tr("已开启 iCloud 原生手机推送", "iCloud native phone push enabled"))
        case .notDetermined:
            requestAuthorization { [weak self] granted in
                guard let self else { return }
                if granted {
                    self.enabled = true
                    self.ensureListExists()
                    self.onToast?(L10n.tr("提醒事项已授权，手机推送已开启", "Reminders authorized, phone push enabled"))
                } else {
                    self.enabled = false
                    self.onToast?(L10n.tr("未授予提醒事项权限", "Reminders permission not granted"))
                }
            }
        case .denied:
            enabled = false
            onToast?(L10n.tr("请在「系统设置 → 隐私与安全性 → 提醒事项」中允许 AgentIris", "Allow AgentIris in System Settings → Privacy & Security → Reminders"))
        }
    }

    func requestAuthorization(completion: ((Bool) -> Void)? = nil) {
        isBusy = true
        if #available(macOS 14.0, *) {
            store.requestFullAccessToReminders { [weak self] granted, _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.isBusy = false
                    self.refreshAuthStatus()
                    completion?(granted)
                }
            }
        } else {
            store.requestAccess(to: .reminder) { [weak self] granted, _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.isBusy = false
                    self.refreshAuthStatus()
                    completion?(granted)
                }
            }
        }
    }

    func openRemindersPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Live Agent State Integration (Per-Session)

    /// Tracks each Agent session independently: Session B resuming work only clears Session B's
    /// pending webhook and iCloud reminder without ever erasing Session A's unread alerts.
    func handleSessionEvent(
        session: AgentSession,
        previousState: AgentLightState?,
        lidClosed: Bool,
        suppressedByQuiet: Bool,
        stallLabel: String = L10n.tr("2 分钟", "2 min")
    ) {
        guard session.agent != "manual" else { return }

        if session.state == .working || session.state == .idle {
            lastSentBySession.removeValue(forKey: session.id)
            cancelPendingWebhook(forSession: session.id)
            cancelPendingReminderCheck(forSession: session.id)
            if authState == .authorized {
                clearManagedReminders(forSession: session.id)
            }
            return
        }

        if suppressedByQuiet {
            cancelPendingWebhook(forSession: session.id)
            cancelPendingReminderCheck(forSession: session.id)
            return
        }

        let wantICloud = enabled && authState == .authorized
        let wantWebhook = webhookEnabled && detectedWebhookProvider.isValid
        guard wantICloud || wantWebhook else { return }
        guard shouldNotify(for: session.state) else { return }

        if onlyWhenAway && !isUserAway(lidClosed: lidClosed) {
            return
        }

        let now = Date()
        if let prev = lastSentBySession[session.id],
           prev.state == session.state,
           now.timeIntervalSince(prev.at) < cooldownSeconds {
            return
        }
        if lastSentBySession.count > 128 {
            lastSentBySession = lastSentBySession.filter { now.timeIntervalSince($0.value.at) < cooldownSeconds * 4 }
        }
        lastSentBySession[session.id] = (session.state, now)

        let agentName = AgentVisualCatalog.displayName(for: session.agent)
        let (title, notes, priority) = buildReminderPayload(
            agentName: agentName,
            project: session.project,
            state: session.state,
            detail: session.detail,
            stallLabel: stallLabel,
            now: now
        )
        let lead = TimeInterval(max(10, graceSeconds))

        if wantICloud {
            let sessionKey = session.id
            scheduleReminder(sessionId: sessionKey, title: title, notes: notes, priority: priority, delaySeconds: lead) { [weak self] ok, statusText in
                DispatchQueue.main.async {
                    self?.lastPushStatus = statusText
                    if !ok { NSLog("[AgentIris] Phone push failed: \(statusText)") }
                }
            }
            // If `onlyWhenAway` is enabled, re-check shortly before the iCloud reminder alarm fires;
            // if the user returned to their Mac during the grace period, auto-cancel it silently.
            cancelPendingReminderCheck(forSession: sessionKey)
            if onlyWhenAway {
                let recheckDelay = max(1.0, lead - 2.0)
                let checkWork = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.pendingReminderCancelWorks.removeValue(forKey: sessionKey)
                    guard self.enabled, self.onlyWhenAway, self.authState == .authorized else { return }
                    let liveLidClosed = self.isLidClosedProvider?() ?? lidClosed
                    if !self.isUserAway(lidClosed: liveLidClosed) {
                        self.clearManagedReminders(forSession: sessionKey)
                    }
                }
                pendingReminderCancelWorks[sessionKey] = checkWork
                DispatchQueue.main.asyncAfter(deadline: .now() + recheckDelay, execute: checkWork)
            }
        }

        if wantWebhook {
            let capturedURL = webhookURL.trimmingCharacters(in: .whitespacesAndNewlines)
            let provider = WebhookProvider.detect(from: capturedURL)
            pendingWebhookWorks[session.id]?.cancel()
            let sessionKey = session.id
            let capturedAgent = session.agent
            let capturedProject = session.project
            let capturedState = session.state
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingWebhookWorks.removeValue(forKey: sessionKey)
                // Re-verify live webhook settings & user-away status right before firing.
                let liveURL = self.webhookURL.trimmingCharacters(in: .whitespacesAndNewlines)
                guard self.webhookEnabled, liveURL == capturedURL else { return }
                let liveLidClosed = self.isLidClosedProvider?() ?? lidClosed
                if self.onlyWhenAway && !self.isUserAway(lidClosed: liveLidClosed) {
                    return
                }
                self.sendWebhookRequest(
                    urlString: capturedURL,
                    provider: provider,
                    title: title,
                    body: notes,
                    agent: capturedAgent,
                    project: capturedProject,
                    state: capturedState
                ) { ok, msg in
                    DispatchQueue.main.async {
                        self.lastWebhookStatus = msg
                        if !ok { NSLog("[AgentIris] Webhook push failed: \(msg)") }
                    }
                }
            }
            pendingWebhookWorks[sessionKey] = work
            DispatchQueue.main.asyncAfter(deadline: .now() + lead, execute: work)
        }
    }

    func handleGlobalReset() {
        lastSentBySession.removeAll()
        cancelAllPendingWebhooks()
        cancelAllPendingReminderChecks()
        if authState == .authorized {
            clearAllManagedReminders()
        }
    }

    func handleLidOpened() {
        lastSentBySession.removeAll()
        cancelAllPendingWebhooks()
        cancelAllPendingReminderChecks()
        guard authState == .authorized else { return }
        clearAllManagedReminders()
    }

    func handleSuppressionActivated() {
        cancelAllPendingWebhooks()
        cancelAllPendingReminderChecks()
        if authState == .authorized {
            clearAllManagedReminders()
        }
    }

    private func cancelPendingReminderCheck(forSession sessionId: String) {
        pendingReminderCancelWorks.removeValue(forKey: sessionId)?.cancel()
    }

    private func cancelAllPendingReminderChecks() {
        for work in pendingReminderCancelWorks.values {
            work.cancel()
        }
        pendingReminderCancelWorks.removeAll()
    }

    private func cancelPendingWebhook(forSession sessionId: String) {
        pendingWebhookWorks.removeValue(forKey: sessionId)?.cancel()
    }

    private func cancelAllPendingWebhooks() {
        for work in pendingWebhookWorks.values {
            work.cancel()
        }
        pendingWebhookWorks.removeAll()
    }

    func sendTestPush() {
        refreshAuthStatus()
        switch authState {
        case .denied:
            onToast?(L10n.tr("请先在系统设置中允许访问「提醒事项」", "Enable Reminders access in System Settings first"))
            openRemindersPrivacySettings()
            return
        case .notDetermined:
            requestAuthorization { [weak self] granted in
                if granted {
                    self?.dispatchTestReminder()
                } else {
                    self?.onToast?(L10n.tr("未授予提醒事项权限", "Reminders permission not granted"))
                }
            }
            return
        case .authorized:
            dispatchTestReminder()
        }
    }

    func sendTestWebhook() {
        let trimmed = webhookURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let provider = WebhookProvider.detect(from: trimmed)
        guard provider.isValid else {
            onToast?(L10n.tr("请先输入有效的 https:// Webhook 或 Bark 地址", "Enter a valid https:// Webhook or Bark URL first"))
            return
        }
        isWebhookBusy = true
        let stamp = Self.timeStamp(Date())
        let title = L10n.tr("✨ AgentIris Webhook 测试", "✨ AgentIris Webhook Test")
        let body = L10n.tr("通道已连通（\(provider.label)）· \(stamp)", "Connected via \(provider.label) · \(stamp)")
        sendWebhookRequest(
            urlString: trimmed,
            provider: provider,
            title: title,
            body: body,
            agent: "agentiris",
            project: "AgentIris",
            state: .waiting
        ) { [weak self] ok, msg in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isWebhookBusy = false
                self.lastWebhookStatus = msg
                self.onToast?(ok
                    ? L10n.tr("\(provider.label) 测试推送已发送", "\(provider.label) test push sent")
                    : msg)
            }
        }
    }

    private func dispatchTestReminder() {
        isBusy = true
        let stamp = Self.timeStamp(Date())
        let title = L10n.tr("✨ AgentIris 手机推送测试", "✨ AgentIris Push Test")
        let notes = L10n.tr(
            "零第三方 App · 由 Mac 通过 iCloud 提醒事项原生推送（\(stamp)），45 秒后自动清理",
            "Zero extra apps · Native push via iCloud Reminders (\(stamp)), auto-cleaned in 45s"
        )
        scheduleReminder(sessionId: "__test__", title: title, notes: notes, priority: 1, delaySeconds: 10) { [weak self] ok, statusText in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isBusy = false
                self.lastPushStatus = statusText
                if ok {
                    self.onToast?(L10n.tr("已写入 iCloud 提醒，约 10 秒后手机/手表将震动提醒", "Scheduled via iCloud — check iPhone/Watch in ~10s"))
                    self.testCleanupWork?.cancel()
                    let cleanup = DispatchWorkItem { [weak self] in
                        self?.clearManagedReminders(forSession: "__test__")
                    }
                    self.testCleanupWork = cleanup
                    DispatchQueue.main.asyncAfter(deadline: .now() + 55.0, execute: cleanup)
                } else {
                    self.onToast?(statusText)
                }
            }
        }
    }

    // MARK: - Serial Async EventKit Pipeline (Zero Semaphore / Zero Array Data Race)

    private func enqueueEventKitOp(
        onDropped: (() -> Void)? = nil,
        _ op: @escaping (@escaping () -> Void) -> Void
    ) {
        queue.async { [weak self] in
            guard let self else {
                onDropped?()
                return
            }
            if self.ekOpQueue.count >= 64 {
                NSLog("[AgentIris] EventKit operation queue saturated (64 pending); rejecting overflow op cleanly")
                onDropped?()
                return
            }
            self.ekOpQueue.append(QueuedEventKitOp(run: op, onDropped: onDropped))
            if !self.ekOpRunning {
                self.drainNextEventKitOpOnQueue()
            }
        }
    }

    private func drainNextEventKitOpOnQueue() {
        guard !ekOpQueue.isEmpty else {
            ekOpRunning = false
            return
        }
        ekOpRunning = true
        let nextOp = ekOpQueue.removeFirst()
        var done = false
        let finish: () -> Void = { [weak self] in
            guard let self else { return }
            self.queue.async { [weak self] in
                guard let self, !done else { return }
                done = true
                self.drainNextEventKitOpOnQueue()
            }
        }
        nextOp.run(finish)
    }

    private func fetchRemindersOnQueue(
        predicate: NSPredicate,
        timeout: TimeInterval,
        completion: @escaping ([EKReminder]?) -> Void
    ) {
        var settled = false
        let timeoutWork = DispatchWorkItem { [weak self] in
            guard self != nil, !settled else { return }
            settled = true
            completion(nil)
        }
        queue.asyncAfter(deadline: .now() + timeout, execute: timeoutWork)

        store.fetchReminders(matching: predicate) { [weak self] fetched in
            guard let self else { return }
            self.queue.async { [weak self] in
                guard self != nil, !settled else { return }
                settled = true
                timeoutWork.cancel()
                completion(fetched ?? [])
            }
        }
    }

    private func clearManagedReminders(forSession sessionId: String) {
        guard authState == .authorized else { return }
        let targetURL = Self.sessionURL(for: sessionId)?.absoluteString
        enqueueEventKitOp { [weak self] finish in
            guard let self else { finish(); return }
            self.store.reset()
            guard let cal = self.findAgentIrisCalendarOnQueue() else {
                finish()
                return
            }
            let pred = self.store.predicateForReminders(in: [cal])
            self.fetchRemindersOnQueue(predicate: pred, timeout: 3.0) { [weak self] fetched in
                guard let self else { finish(); return }
                if let items = fetched {
                    var removed = 0
                    for r in items where r.url?.absoluteString == targetURL {
                        if (try? self.store.remove(r, commit: false)) != nil {
                            removed += 1
                        }
                    }
                    if removed > 0 {
                        try? self.store.commit()
                    }
                }
                finish()
            }
        }
    }

    func clearAllManagedReminders(showFeedback: Bool = false) {
        guard authState == .authorized else { return }
        enqueueEventKitOp(onDropped: { [weak self] in
            guard showFeedback else { return }
            DispatchQueue.main.async {
                self?.onToast?(L10n.tr("提醒事项队列繁忙，请稍后重试", "Reminders queue busy, please retry"))
            }
        }) { [weak self] finish in
            guard let self else { finish(); return }
            self.store.reset()
            guard let cal = self.findAgentIrisCalendarOnQueue() else {
                if showFeedback {
                    DispatchQueue.main.async {
                        self.onToast?(L10n.tr("AgentIris 提醒列表已清空", "AgentIris reminders cleared"))
                    }
                }
                finish()
                return
            }
            let pred = self.store.predicateForReminders(in: [cal])
            self.fetchRemindersOnQueue(predicate: pred, timeout: 3.5) { [weak self] fetched in
                guard let self else { finish(); return }
                var removed = 0
                if let items = fetched {
                    for r in items {
                        do {
                            try self.store.remove(r, commit: false)
                            removed += 1
                        } catch {
                            NSLog("[AgentIris] Failed removing reminder: \(error)")
                        }
                    }
                    if removed > 0 {
                        try? self.store.commit()
                    }
                }
                if showFeedback {
                    DispatchQueue.main.async {
                        self.onToast?(L10n.tr("已清理 \(removed) 条提醒记录", "Cleared \(removed) reminder(s)"))
                    }
                }
                finish()
            }
        }
    }

    // MARK: - Webhook Transport (Zero Dependencies, Pure URLSession)

    private func sendWebhookRequest(
        urlString: String,
        provider: WebhookProvider,
        title: String,
        body: String,
        agent: String,
        project: String,
        state: AgentLightState,
        completion: @escaping (Bool, String) -> Void
    ) {
        guard let url = URL(string: urlString) else {
            completion(false, L10n.tr("Webhook URL 格式无效", "Invalid webhook URL"))
            return
        }

        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8.0)
        req.httpMethod = "POST"
        req.setValue("AgentIris", forHTTPHeaderField: "User-Agent")

        let urgent = (state == .waiting || state == .error)

        switch provider {
        case .bark:
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            var payload: [String: Any] = [
                "title": title,
                "body": body,
                "group": "AgentIris"
            ]
            if urgent {
                payload["level"] = "timeSensitive"
            }
            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        case .feishu:
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            let payload: [String: Any] = [
                "msg_type": "text",
                "content": ["text": "\(title)\n\(body)"]
            ]
            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        case .wecom:
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            let payload: [String: Any] = [
                "msgtype": "markdown",
                "markdown": ["content": "**\(title)**\n> \(body)"]
            ]
            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        case .dingtalk:
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            let payload: [String: Any] = [
                "msgtype": "text",
                "text": ["content": "\(title)\n\(body)"]
            ]
            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        case .ntfy:
            req.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
            // Encode UTF-8/Chinese titles with RFC 2047 so ntfy preserves full Unicode titles on every topic URL.
            let encodedTitle = Self.encodeRFC2047Header(title)
            req.setValue(encodedTitle, forHTTPHeaderField: "Title")
            req.setValue(urgent ? "4" : "3", forHTTPHeaderField: "Priority")
            req.httpBody = body.data(using: .utf8)

        case .discord:
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            let payload: [String: Any] = ["content": "**\(title)**\n\(body)"]
            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        case .slack:
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            let payload: [String: Any] = ["text": "*\(title)*\n\(body)"]
            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        case .generic, .empty, .invalid:
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            let payload: [String: Any] = [
                "app": "AgentIris",
                "agent": agent,
                "project": project,
                "state": state.rawValue,
                "title": title,
                "body": body,
                "timestamp": Self.isoTimestamp(Date())
            ]
            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        }

        URLSession.shared.dataTask(with: req) { _, response, error in
            if let error {
                completion(false, L10n.tr("Webhook 发送失败：\(error.localizedDescription)", "Webhook failed: \(error.localizedDescription)"))
                return
            }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200...299).contains(code) {
                let stamp = Self.timeStamp(Date())
                completion(true, L10n.tr("\(provider.label) 已送达 · \(stamp)", "\(provider.label) delivered · \(stamp)"))
            } else {
                completion(false, L10n.tr("\(provider.label) 返回 HTTP \(code)", "\(provider.label) returned HTTP \(code)"))
            }
        }.resume()
    }

    // MARK: - Private EventKit Implementation

    func shouldNotify(for state: AgentLightState) -> Bool {
        switch state {
        case .waiting: return notifyWaiting
        case .error: return notifyError
        case .stalled: return notifyStalled
        case .done: return notifyDone
        case .working, .idle: return false
        }
    }

    private func isUserAway(lidClosed: Bool) -> Bool {
        if lidClosed { return true }
        if let anyInput = CGEventType(rawValue: UInt32.max) {
            let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
            if idle >= awayIdleThresholdSeconds {
                return true
            }
        }
        return false
    }

    private func buildReminderPayload(
        agentName: String,
        project: String,
        state: AgentLightState,
        detail: String,
        stallLabel: String,
        now: Date
    ) -> (String, String, Int) {
        let stamp = Self.timeStamp(now)
        let cleanProj = project.trimmingCharacters(in: .whitespacesAndNewlines)
        let subject = cleanProj.isEmpty ? agentName : "\(agentName) · \(cleanProj)"
        let cleanDetail = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = cleanDetail.isEmpty ? "" : " (\(cleanDetail))"

        switch state {
        case .waiting:
            return (
                L10n.tr("⚡ \(subject) 等待决策", "⚡ \(subject) Needs Input"),
                L10n.tr("需要你回到 Mac 确认权限或选择方案\(suffix) · \(stamp)", "Waiting for your approval or decision\(suffix) · \(stamp)"),
                1
            )
        case .error:
            return (
                L10n.tr("⚠️ \(subject) 执行异常", "⚠️ \(subject) Error"),
                L10n.tr("工具调用或任务执行出错\(suffix) · \(stamp)", "Tool execution or run failed\(suffix) · \(stamp)"),
                1
            )
        case .stalled:
            return (
                L10n.tr("⏸ \(subject) 疑似卡住", "⏸ \(subject) Stalled"),
                L10n.tr("会话已超过 \(stallLabel) 无新心跳 · \(stamp)", "No heartbeat for over \(stallLabel) · \(stamp)"),
                5
            )
        case .done:
            return (
                L10n.tr("✅ \(subject) 任务完成", "✅ \(subject) Completed"),
                L10n.tr("后台任务已结束，随时可以验收 · \(stamp)", "Background task finished · \(stamp)"),
                0
            )
        case .working, .idle:
            return ("AgentIris", stamp, 0)
        }
    }

    private func inspectICloudSource() {
        enqueueEventKitOp { [weak self] finish in
            guard let self else { finish(); return }
            self.store.reset()
            let (source, isCloud) = self.preferredSourceOnQueue()
            let label = source?.title ?? L10n.tr("本机", "Local")
            DispatchQueue.main.async {
                self.isICloudBacked = isCloud
                self.syncSourceName = label
            }
            finish()
        }
    }

    private func ensureListExists() {
        enqueueEventKitOp { [weak self] finish in
            guard let self else { finish(); return }
            self.store.reset()
            _ = self.findOrCreateAgentIrisCalendarOnQueue()
            let (source, isCloud) = self.preferredSourceOnQueue()
            let label = source?.title ?? L10n.tr("本机", "Local")
            DispatchQueue.main.async {
                self.isICloudBacked = isCloud
                self.syncSourceName = label
            }
            finish()
        }
    }

    private func scheduleReminder(
        sessionId: String,
        title: String,
        notes: String,
        priority: Int,
        delaySeconds: TimeInterval,
        completion: @escaping (Bool, String) -> Void
    ) {
        let sessionURL = Self.sessionURL(for: sessionId)
        let sessionURLStr = sessionURL?.absoluteString
        enqueueEventKitOp(onDropped: {
            completion(false, L10n.tr("提醒事项队列繁忙，已跳过重复同步", "Reminders queue saturated; skipped overflow sync"))
        }) { [weak self] finish in
            guard let self else { finish(); return }
            self.store.reset()
            guard let cal = self.findOrCreateAgentIrisCalendarOnQueue() else {
                completion(false, L10n.tr("未能创建提醒事项列表，请检查系统设置中的 iCloud 提醒事项", "Could not create Reminders list. Check iCloud Reminders settings."))
                finish()
                return
            }

            let pred = self.store.predicateForReminders(in: [cal])
            self.fetchRemindersOnQueue(predicate: pred, timeout: 3.0) { [weak self] fetched in
                guard let self else { finish(); return }
                if let existing = fetched {
                    // Only replace reminders belonging to the SAME session (or completed / >24h stale ones),
                    // so concurrent Agents or projects never wipe each other's unread alerts.
                    let staleCutoff = Date().addingTimeInterval(-86_400)
                    for old in existing {
                        let sameSession = (sessionURLStr != nil && old.url?.absoluteString == sessionURLStr)
                        let isStale = (old.creationDate ?? .distantPast) < staleCutoff
                        if sameSession || old.isCompleted || isStale {
                            try? self.store.remove(old, commit: false)
                        }
                    }
                }

                let fireDate = Date().addingTimeInterval(delaySeconds)
                let reminder = EKReminder(eventStore: self.store)
                reminder.calendar = cal
                reminder.title = title
                reminder.notes = notes
                reminder.url = sessionURL
                reminder.priority = priority
                reminder.isCompleted = false

                var comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: fireDate)
                comps.timeZone = TimeZone.current
                reminder.dueDateComponents = comps
                reminder.addAlarm(EKAlarm(absoluteDate: fireDate))

                do {
                    try self.store.save(reminder, commit: true)
                    let srcName = cal.source?.title ?? "iCloud"
                    let isCloud = cal.source?.sourceType == .calDAV
                    DispatchQueue.main.async {
                        self.isICloudBacked = isCloud
                        self.syncSourceName = srcName
                    }
                    let fireStr = Self.timeStamp(fireDate)
                    completion(true, L10n.tr("已同步至 \(srcName) · 预计 \(fireStr) 提醒", "Synced to \(srcName) · Alert at \(fireStr)"))
                } catch {
                    completion(false, L10n.tr("写入提醒失败：\(error.localizedDescription)", "Failed saving reminder: \(error.localizedDescription)"))
                }
                finish()
            }
        }
    }

    private func preferredSourceOnQueue() -> (EKSource?, Bool) {
        if let icloud = store.sources.first(where: {
            $0.sourceType == .calDAV && $0.title.localizedCaseInsensitiveContains("icloud")
        }) {
            return (icloud, true)
        }
        if let defSrc = store.defaultCalendarForNewReminders()?.source,
           defSrc.sourceType == .calDAV || defSrc.sourceType == .exchange {
            return (defSrc, true)
        }
        if let anyCloud = store.sources.first(where: { $0.sourceType == .calDAV || $0.sourceType == .exchange }) {
            return (anyCloud, true)
        }
        let fallback = store.defaultCalendarForNewReminders()?.source
            ?? store.sources.first(where: { $0.sourceType == .local })
            ?? store.sources.first
        return (fallback, false)
    }

    private func findAgentIrisCalendarOnQueue() -> EKCalendar? {
        let all = store.calendars(for: .reminder).filter { $0.title == Self.listTitle }
        if let cloud = all.first(where: { $0.source?.sourceType == .calDAV || $0.source?.sourceType == .exchange }) {
            return cloud
        }
        return all.first
    }

    private func findOrCreateAgentIrisCalendarOnQueue() -> EKCalendar? {
        if let existing = findAgentIrisCalendarOnQueue() {
            return existing
        }
        let (source, _) = preferredSourceOnQueue()
        guard let targetSource = source else {
            return store.defaultCalendarForNewReminders()
        }
        let cal = EKCalendar(for: .reminder, eventStore: store)
        cal.title = Self.listTitle
        cal.source = targetSource
        cal.cgColor = CGColor(red: 0.16, green: 0.89, blue: 0.36, alpha: 1.0)
        do {
            try store.saveCalendar(cal, commit: true)
            return cal
        } catch {
            NSLog("[AgentIris] Failed creating AgentIris calendar in \(targetSource.title): \(error)")
            return store.defaultCalendarForNewReminders()
        }
    }

    private static let formatterLock = NSLock()
    private static let timeStampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
    private static let isoFormatter = ISO8601DateFormatter()

    private static func timeStamp(_ date: Date) -> String {
        formatterLock.lock()
        defer { formatterLock.unlock() }
        return timeStampFormatter.string(from: date)
    }

    private static func isoTimestamp(_ date: Date) -> String {
        formatterLock.lock()
        defer { formatterLock.unlock() }
        return isoFormatter.string(from: date)
    }

    private static func sessionURL(for sessionId: String) -> URL? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.~"))
        let encoded = sessionId.addingPercentEncoding(withAllowedCharacters: allowed) ?? "default"
        return URL(string: "agentiris://session/\(encoded)")
    }

    private static func encodeRFC2047Header(_ text: String) -> String {
        let clean = text.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty else { return "AgentIris Alert" }
        if clean.unicodeScalars.allSatisfy({ $0.isASCII && $0.value >= 32 && $0.value < 127 }) {
            return clean
        }
        return "=?UTF-8?B?\(Data(clean.utf8).base64EncodedString())?="
    }
}

private extension DispatchQueue {
    static var isMain: Bool { Thread.isMainThread }
}
