import Foundation

enum AgentLightState: String, CaseIterable, Codable {
    case idle
    case working
    case waiting
    case done
    case error
    case stalled

    var priority: Int {
        switch self {
        case .waiting: return 6   // needs the human — always wins the lamp
        case .error: return 5
        case .stalled: return 4
        case .working: return 3
        case .done: return 2
        case .idle: return 1
        }
    }

    var displayName: String {
        switch self {
        case .idle: return L10n.tr("空闲", "Idle")
        case .working: return L10n.tr("运行中", "Working")
        case .waiting: return L10n.tr("等待决策", "Needs Input")
        case .done: return L10n.tr("已完成", "Completed")
        case .error: return L10n.tr("异常", "Error")
        case .stalled: return L10n.tr("疑似卡住", "Stalled")
        }
    }
}

struct AgentSession: Identifiable, Equatable {
    let id: String
    let agent: String
    let state: AgentLightState
    let detail: String
    let project: String
    let startedAt: Date
    let updatedAt: Date
}

final class AgentStateEngine: ObservableObject {
    static let stallOptionsSeconds: [Int] = [0, 120, 300, 600]

    @Published private(set) var effectiveState: AgentLightState = .idle
    @Published private(set) var sessions: [AgentSession] = []
    @Published private(set) var lastCompletion: String = ""

    /// Configurable stall timeout in seconds (`0` disables automatic stalled detection).
    @Published var stallAfterSeconds: Int {
        didSet {
            let valid = Self.stallOptionsSeconds.contains(stallAfterSeconds) ? stallAfterSeconds : 120
            if valid != stallAfterSeconds { stallAfterSeconds = valid; return }
            UserDefaults.standard.set(valid, forKey: Self.stallAfterKey)
            recompute()
        }
    }

    var stallAfter: TimeInterval {
        TimeInterval(stallAfterSeconds)
    }

    var stallThresholdLabel: String {
        switch stallAfterSeconds {
        case 0: return L10n.tr("关闭", "Off")
        case 120: return L10n.tr("2 分钟", "2 min")
        case 300: return L10n.tr("5 分钟", "5 min")
        case 600: return L10n.tr("10 分钟", "10 min")
        default: return L10n.tr("\(max(1, stallAfterSeconds / 60)) 分钟", "\(max(1, stallAfterSeconds / 60)) min")
        }
    }

    var stallThresholdShortLabel: String {
        switch stallAfterSeconds {
        case 0: return L10n.tr("关", "Off")
        default: return "\(max(1, stallAfterSeconds / 60))m"
        }
    }

    var doneRetention: TimeInterval = 300
    var errorPulse: TimeInterval = 25
    var stalledRetention: TimeInterval = 3600
    static let maxSessions: Int = 64
    static let maxWorkingRetention: TimeInterval = 86_400

    private var sessionMap: [String: AgentSession] = [:]
    private var pulseUntil: [String: Date] = [:]
    private var housekeepingTimer: Timer?
    private var lastEmittedState: AgentLightState = .idle
    private var lastEmittedManual: Bool = false

    private struct StatusSnapshot {
        var sessions: [AgentSession] = []
        var pulseUntil: [String: Date] = [:]
        var lastCompletion: String = ""
        var stallAfter: TimeInterval = 120
        var doneRetention: TimeInterval = 300
        var stalledRetention: TimeInterval = 3600
    }

    private let stateLock = NSLock()
    private var snapshot = StatusSnapshot()

    var onStateChange: ((AgentLightState, Bool) -> Void)?
    /// Fires on every real (non-manual) per-session state transition (including working→stalled),
    /// allowing desktop banners & phone pushes to track parallel sessions independently.
    var onSessionEvent: ((AgentSession, AgentLightState?) -> Void)?
    /// Fires when a real session reaches a recordable terminal/error milestone:
    /// (sessionId, agent, project, state, detail, startedAt, finishedAt).
    var onSessionRecorded: ((String, String, String, AgentLightState, String, Date, Date) -> Void)?

    private static let completionKey = "agentiris.lastCompletion"
    private static let stallAfterKey = "agentiris.engine.stallAfterSeconds"

    init() {
        let d = UserDefaults.standard
        let stored = d.string(forKey: Self.completionKey) ?? ""
        let savedStall = d.object(forKey: Self.stallAfterKey) as? Int ?? 120
        let clampedStall = Self.stallOptionsSeconds.contains(savedStall) ? savedStall : 120
        self.lastCompletion = stored
        self.stallAfterSeconds = clampedStall
        self.snapshot.lastCompletion = stored
        self.snapshot.stallAfter = TimeInterval(clampedStall)
    }

    /// Returns the earliest `startedAt` across active (non-done) sessions for the live menu bar timer.
    var activeRunStartedAt: Date? {
        let active = sessions.filter { $0.state != .done && $0.state != .idle }
        return active.map(\.startedAt).min()
    }

    /// Unified count of real active sessions (excluding `.done`, `.idle`, and manual previews)
    /// used consistently by the Hero Card, Menu Bar badge, and Menu Bar tooltip.
    var activeSessionCount: Int {
        sessions.reduce(0) { count, s in
            count + ((s.state != .done && s.state != .idle && s.agent != "manual") ? 1 : 0)
        }
    }

    /// Computes live status JSON directly from a lock-protected snapshot without
    /// blocking on the main queue (immune to main-thread stalls or shutdown races).
    func statusJSONThreadSafe() -> String {
        stateLock.lock()
        let snap = snapshot
        stateLock.unlock()

        let now = Date()
        var liveSessions: [AgentSession] = []
        for s in snap.sessions {
            var state = s.state
            let updatedAt = s.updatedAt
            if let until = snap.pulseUntil[s.id], now >= until, state == .error {
                // Transient error pulse expired with no follow-up heartbeat: treat session as finished/idle.
                continue
            }
            let age = now.timeIntervalSince(updatedAt)
            if state == .done && age > snap.doneRetention { continue }
            if (state == .stalled || state == .waiting) && age > snap.stalledRetention { continue }
            if state == .working && s.agent != "manual" && age > Self.maxWorkingRetention { continue }
            if snap.stallAfter > 0 && state == .working && s.agent != "manual" && age > snap.stallAfter {
                state = .stalled
            }
            liveSessions.append(AgentSession(
                id: s.id,
                agent: s.agent,
                state: state,
                detail: s.detail,
                project: s.project,
                startedAt: s.startedAt,
                updatedAt: updatedAt
            ))
        }

        var best: AgentLightState = .idle
        for s in liveSessions where s.state.priority > best.priority {
            best = s.state
        }

        let rows: [[String: Any]] = liveSessions.map { s in
            [
                "id": s.id,
                "agent": s.agent,
                "state": s.state.rawValue,
                "detail": s.detail,
                "project": s.project,
                "elapsedSeconds": max(0, Int(now.timeIntervalSince(s.startedAt))),
                "ageSeconds": max(0, Int(now.timeIntervalSince(s.updatedAt)))
            ]
        }
        let payload: [String: Any] = [
            "ok": true,
            "effectiveState": best.rawValue,
            "sessions": rows,
            "lastCompletion": snap.lastCompletion,
            "stallAfter": Int(snap.stallAfter)
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return #"{"ok":true,"effectiveState":"idle","sessions":[]}"#
    }

    /// Triggers an asynchronous main-queue recompute so UI/driver stay fresh without
    /// ever blocking the HTTP network queue.
    func snapshotNow() {
        if Thread.isMainThread {
            recompute()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.recompute()
            }
        }
    }

    func report(agent: String, state: AgentLightState, sessionId: String = "default", detail: String = "", project: String = "") {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let trimmedAgent = agent.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanAgent = trimmedAgent.isEmpty ? "agent" : String(trimmedAgent.prefix(40))
            let trimmedSid = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
            let clean = trimmedSid.isEmpty ? "default" : String(trimmedSid.prefix(128))
            let cleanDetail = String(detail.trimmingCharacters(in: .whitespacesAndNewlines).prefix(128))
            let cleanProject = String(project.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))

            let key = "\(cleanAgent):\(clean)"
            let now = Date()
            let existing = self.sessionMap[key]
            let resolvedProject = cleanProject.isEmpty ? (existing?.project ?? "") : cleanProject

            // Enforce bounded session table so noisy callers cannot exhaust memory.
            if existing == nil && state != .idle && self.sessionMap.count >= Self.maxSessions {
                self.evictOldestSessionIfNeeded()
            }

            // Preserve original run start time while a run is ongoing; start fresh after `.done` or absent session.
            let runStartedAt: Date
            if let prev = existing, prev.state != .done {
                runStartedAt = prev.startedAt
            } else {
                runStartedAt = now
            }

            var sessionEventToEmit: (AgentSession, AgentLightState?)?

            switch state {
            case .idle:
                if let prev = existing, prev.agent != "manual", prev.state == .working,
                   now.timeIntervalSince(prev.startedAt) >= 3.0 {
                    self.onSessionRecorded?(prev.id, prev.agent, prev.project, .done, prev.detail, prev.startedAt, now)
                }
                self.sessionMap.removeValue(forKey: key)
                self.pulseUntil.removeValue(forKey: key)
                if cleanAgent != "manual", let prev = existing {
                    let idleSnapshot = AgentSession(
                        id: key,
                        agent: cleanAgent,
                        state: .idle,
                        detail: cleanDetail,
                        project: resolvedProject,
                        startedAt: runStartedAt,
                        updatedAt: now
                    )
                    sessionEventToEmit = (idleSnapshot, prev.state)
                }

            case .working:
                let next = AgentSession(
                    id: key,
                    agent: cleanAgent,
                    state: .working,
                    detail: cleanDetail,
                    project: resolvedProject,
                    startedAt: runStartedAt,
                    updatedAt: now
                )
                self.sessionMap[key] = next
                self.pulseUntil.removeValue(forKey: key)
                if cleanAgent != "manual" && existing?.state != .working {
                    sessionEventToEmit = (next, existing?.state)
                }

            case .waiting:
                let next = AgentSession(
                    id: key,
                    agent: cleanAgent,
                    state: .waiting,
                    detail: cleanDetail,
                    project: resolvedProject,
                    startedAt: runStartedAt,
                    updatedAt: now
                )
                self.sessionMap[key] = next
                self.pulseUntil.removeValue(forKey: key)
                if cleanAgent != "manual" && existing?.state != .waiting {
                    sessionEventToEmit = (next, existing?.state)
                }

            case .error:
                let next = AgentSession(
                    id: key,
                    agent: cleanAgent,
                    state: .error,
                    detail: cleanDetail,
                    project: resolvedProject,
                    startedAt: runStartedAt,
                    updatedAt: now
                )
                self.sessionMap[key] = next
                self.pulseUntil[key] = now.addingTimeInterval(self.errorPulse)
                if cleanAgent != "manual" && existing?.state != .error {
                    self.onSessionRecorded?(key, cleanAgent, resolvedProject, .error, cleanDetail, runStartedAt, now)
                    sessionEventToEmit = (next, existing?.state)
                }

            case .done:
                let next = AgentSession(
                    id: key,
                    agent: cleanAgent,
                    state: .done,
                    detail: cleanDetail,
                    project: resolvedProject,
                    startedAt: runStartedAt,
                    updatedAt: now
                )
                self.sessionMap[key] = next
                self.pulseUntil.removeValue(forKey: key)
                let label = resolvedProject.isEmpty ? clean : resolvedProject
                let summary = "\(cleanAgent) · \(label) · \(Self.stamp(now))"
                self.lastCompletion = summary
                UserDefaults.standard.set(summary, forKey: Self.completionKey)
                if cleanAgent != "manual" && existing?.state != .done {
                    self.onSessionRecorded?(key, cleanAgent, resolvedProject, .done, cleanDetail, runStartedAt, now)
                    sessionEventToEmit = (next, existing?.state)
                }

            case .stalled:
                let next = AgentSession(
                    id: key,
                    agent: cleanAgent,
                    state: .stalled,
                    detail: cleanDetail,
                    project: resolvedProject,
                    startedAt: runStartedAt,
                    updatedAt: now
                )
                self.sessionMap[key] = next
                self.pulseUntil.removeValue(forKey: key)
                if cleanAgent != "manual" && existing?.state != .stalled {
                    sessionEventToEmit = (next, existing?.state)
                }
            }

            self.recompute()
            self.updateHousekeepingTimer()
            if let (sess, prev) = sessionEventToEmit {
                self.onSessionEvent?(sess, prev)
            }
        }
    }

    private func evictOldestSessionIfNeeded() {
        while sessionMap.count >= Self.maxSessions {
            let candidate =
                sessionMap.values.filter { $0.state == .done }.min(by: { $0.updatedAt < $1.updatedAt })
                ?? sessionMap.values.filter { $0.state == .stalled }.min(by: { $0.updatedAt < $1.updatedAt })
                ?? sessionMap.values.min(by: { $0.updatedAt < $1.updatedAt })
            guard let victim = candidate else { break }
            sessionMap.removeValue(forKey: victim.id)
            pulseUntil.removeValue(forKey: victim.id)
        }
    }

    func clearAll() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.sessionMap.removeAll()
            self.pulseUntil.removeAll()
            self.recompute()
            self.updateHousekeepingTimer()
        }
    }

    func clearAgent(_ agent: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let keys = self.sessionMap.filter { $0.value.agent == agent }.map { $0.key }
            guard !keys.isEmpty else { return }
            for k in keys {
                self.sessionMap.removeValue(forKey: k)
                self.pulseUntil.removeValue(forKey: k)
            }
            self.recompute()
            self.updateHousekeepingTimer()
        }
    }

    func clearDoneSessions() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let before = self.sessionMap.count
            self.sessionMap = self.sessionMap.filter { $0.value.state != .done }
            if self.sessionMap.count != before {
                self.recompute()
                self.updateHousekeepingTimer()
            }
        }
    }

    private func updateHousekeepingTimer() {
        if sessionMap.isEmpty {
            housekeepingTimer?.invalidate()
            housekeepingTimer = nil
            return
        }
        guard housekeepingTimer == nil else { return }
        let t = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.recompute()
            if self.sessionMap.isEmpty {
                self.housekeepingTimer?.invalidate()
                self.housekeepingTimer = nil
            }
        }
        t.tolerance = 1.0
        housekeepingTimer = t
    }

    private func recompute() {
        let now = Date()
        var newlyStalled: [AgentSession] = []

        // 1. Expire transient error pulses cleanly back to idle if no subsequent working heartbeat
        //    arrived — prevents stopped errored runs from becoming phantom working/stalled sessions.
        for (k, until) in pulseUntil where now >= until {
            pulseUntil.removeValue(forKey: k)
            if let s = sessionMap[k], s.state == .error {
                sessionMap.removeValue(forKey: k)
            }
        }

        // 2. Retention and liveness. Silent working sessions become .stalled when stallAfter > 0.
        for (k, s) in sessionMap {
            let age = now.timeIntervalSince(s.updatedAt)
            if s.state == .done && age > doneRetention {
                sessionMap.removeValue(forKey: k)
                pulseUntil.removeValue(forKey: k)
            } else if (s.state == .stalled || s.state == .waiting) && age > stalledRetention {
                sessionMap.removeValue(forKey: k)
                pulseUntil.removeValue(forKey: k)
            } else if s.state == .working && s.agent != "manual" && age > Self.maxWorkingRetention {
                sessionMap.removeValue(forKey: k)
                pulseUntil.removeValue(forKey: k)
            } else if stallAfter > 0 && s.state == .working && s.agent != "manual" && age > stallAfter {
                let stalled = AgentSession(
                    id: s.id,
                    agent: s.agent,
                    state: .stalled,
                    detail: s.detail,
                    project: s.project,
                    startedAt: s.startedAt,
                    updatedAt: s.updatedAt
                )
                sessionMap[k] = stalled
                newlyStalled.append(stalled)
            }
        }

        let sorted = sessionMap.values.sorted { $0.updatedAt > $1.updatedAt }
        if self.sessions != sorted {
            self.sessions = sorted
        }

        var best: AgentLightState = .idle
        for s in sorted where s.state.priority > best.priority {
            best = s.state
        }

        let hasManual = sorted.contains { $0.agent == "manual" }
        if self.effectiveState != best {
            self.effectiveState = best
        }

        stateLock.lock()
        snapshot = StatusSnapshot(
            sessions: sorted,
            pulseUntil: pulseUntil,
            lastCompletion: lastCompletion,
            stallAfter: stallAfter,
            doneRetention: doneRetention,
            stalledRetention: stalledRetention
        )
        stateLock.unlock()

        if best != lastEmittedState || hasManual != lastEmittedManual {
            lastEmittedState = best
            lastEmittedManual = hasManual
            onStateChange?(best, hasManual)
        }

        for stalled in newlyStalled {
            onSessionEvent?(stalled, .working)
        }
    }

    private static let stampLock = NSLock()
    private static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    private static func stamp(_ date: Date) -> String {
        stampLock.lock()
        defer { stampLock.unlock() }
        return stampFormatter.string(from: date)
    }
}
