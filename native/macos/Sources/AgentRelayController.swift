import AppKit
import Foundation

// MARK: - Cross-Agent Relay Models

enum RelayTarget: String, CaseIterable, Codable, Identifiable {
    case codex
    case claude
    case gemini

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .codex: return "Codex CLI"
        case .claude: return "Claude Code"
        case .gemini: return "Gemini CLI"
        }
    }

    var shortName: String {
        switch self {
        case .codex: return "Codex"
        case .claude: return "Claude"
        case .gemini: return "Gemini"
        }
    }

    var installCommand: String {
        switch self {
        case .codex: return "npm install -g @openai/codex"
        case .claude: return "npm install -g @anthropic-ai/claude-code"
        case .gemini: return "npm install -g @google/gemini-cli"
        }
    }
}

enum RelayMode: String, CaseIterable, Codable, Identifiable {
    case review
    case diagnose
    case plan
    case implement

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .review: return L10n.tr("交叉审计", "Review")
        case .diagnose: return L10n.tr("故障会诊", "Diagnose")
        case .plan: return L10n.tr("方案评审", "Plan")
        case .implement: return L10n.tr("分工实现", "Implement")
        }
    }

    var iconName: String {
        switch self {
        case .review: return "checkmark.shield"
        case .diagnose: return "stethoscope"
        case .plan: return "map"
        case .implement: return "hammer"
        }
    }
}

enum RelayEffort: String, CaseIterable, Codable, Identifiable {
    case auto
    case medium
    case high
    case ultra

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return L10n.tr("默认", "Auto")
        case .medium: return "Medium"
        case .high: return "High"
        case .ultra: return "Ultra"
        }
    }
}

enum RelayPhase: String, Codable {
    case running
    case completed
    case waiting
    case error
}

enum RelayVerdict: String, Codable {
    case approve
    case changesRequested = "changes_requested"
    case needsUserDecision = "needs_user_decision"
    case blocked
    case unknown

    var badgeText: String {
        switch self {
        case .approve: return L10n.tr("通过", "Approved")
        case .changesRequested: return L10n.tr("建议修改", "Changes")
        case .needsUserDecision: return L10n.tr("需你拍板", "Decision")
        case .blocked: return L10n.tr("受阻", "Blocked")
        case .unknown: return L10n.tr("已返回", "Done")
        }
    }
}

struct AgentRelayConfig: Codable, Equatable {
    var enabled: Bool = true
    var defaultTarget: RelayTarget = .codex
    var defaultMode: RelayMode = .review
    var allowWrite: Bool = false
    var useWorktree: Bool = false
    var maxRounds: Int = 2
    var effort: RelayEffort = .high
    var showStatusBanner: Bool = true

    enum CodingKeys: String, CodingKey {
        case enabled
        case defaultTarget = "default_target"
        case defaultMode = "default_mode"
        case allowWrite = "allow_write"
        case useWorktree = "use_worktree"
        case maxRounds = "max_rounds"
        case effort
        case showStatusBanner = "show_status_banner"
    }
}

struct RelayTargetProbe: Identifiable, Equatable {
    let target: RelayTarget
    let installed: Bool
    let binaryPath: String?
    let authReady: Bool
    let authLabel: String

    var id: String { target.rawValue }
}

struct RelaySnapshot: Identifiable, Equatable {
    let relayId: String
    var phase: RelayPhase
    var fromAgent: String
    var toAgent: String
    var mode: RelayMode
    var round: Int
    var maxRounds: Int
    var allowWrite: Bool
    var useWorktree: Bool
    var project: String
    var cwd: String
    var startedAt: Date
    var updatedAt: Date
    var elapsedSeconds: Double?
    var verdict: RelayVerdict
    var summary: String
    var p0Count: Int
    var p1Count: Int
    var p2Count: Int
    var decisionsCount: Int
    var reportPath: String

    var id: String { "\(relayId)-r\(round)" }

    var fromDisplayName: String {
        AgentRelayController.prettyAgentName(fromAgent)
    }

    var toDisplayName: String {
        AgentRelayController.prettyAgentName(toAgent)
    }

    var permissionLabel: String {
        if allowWrite {
            return useWorktree ? "Worktree" : L10n.tr("可写", "Write")
        }
        return L10n.tr("只读", "Read-only")
    }

    func formattedElapsed(now: Date) -> String {
        let secs: Int
        if phase == .running {
            secs = max(0, Int(now.timeIntervalSince(startedAt)))
        } else if let reported = elapsedSeconds {
            secs = max(0, Int(reported.rounded()))
        } else {
            secs = max(0, Int(updatedAt.timeIntervalSince(startedAt)))
        }
        let m = secs / 60
        let s = secs % 60
        return String(format: "%02d:%02d", m, s)
    }
}

// MARK: - Cross-Agent Relay Controller

final class AgentRelayController: ObservableObject {
    @Published var config: AgentRelayConfig {
        didSet {
            if config != oldValue {
                saveConfig()
            }
        }
    }
    @Published private(set) var activeRelay: RelaySnapshot?
    @Published private(set) var recentRelays: [RelaySnapshot] = []
    @Published private(set) var detectedTargets: [RelayTargetProbe] = []
    @Published private(set) var relayCliInstalled: Bool = false
    @Published private(set) var relayPluginInstalled: Bool = false

    private let ioQueue = DispatchQueue(label: "com.agentiris.relay.io", qos: .utility)
    private let stateLock = NSLock()
    private var threadSafeActive: RelaySnapshot?
    private var threadSafeConfig: AgentRelayConfig

    private static let configURL: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".agentiris", isDirectory: true)
            .appendingPathComponent("relay-config.json")
    }()

    private static let relaysRootURL: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".agentiris", isDirectory: true)
            .appendingPathComponent("relays", isDirectory: true)
    }()

    private static let isoLock = NSLock()
    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    init() {
        let loaded = Self.loadConfigFromDisk()
        self.config = loaded
        self.threadSafeConfig = loaded
        if !FileManager.default.fileExists(atPath: Self.configURL.path) {
            saveConfig()
        }
        refreshEnvironmentAndHistory()
    }

    static func prettyAgentName(_ raw: String) -> String {
        switch raw.lowercased() {
        case "antigravity", "agy": return "Antigravity"
        case "codex", "chatgpt": return "Codex"
        case "claude", "claude-code": return "Claude"
        case "gemini", "gemini-cli": return "Gemini"
        case "cursor": return "Cursor"
        case "windsurf": return "Windsurf"
        default: return raw.isEmpty ? "Agent" : raw
        }
    }

    // MARK: - Persistence (~/.agentiris/relay-config.json)

    private static func loadConfigFromDisk() -> AgentRelayConfig {
        guard let data = try? Data(contentsOf: configURL),
              let decoded = try? JSONDecoder().decode(AgentRelayConfig.self, from: data) else {
            return AgentRelayConfig()
        }
        var clamped = decoded
        clamped.maxRounds = max(1, min(5, clamped.maxRounds))
        return clamped
    }

    private func saveConfig() {
        let snapshot = config
        stateLock.lock()
        threadSafeConfig = snapshot
        stateLock.unlock()

        ioQueue.async {
            let dir = Self.configURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(snapshot) {
                try? data.write(to: Self.configURL, options: .atomic)
            }
        }
    }

    // MARK: - Live Relay Events (POST /relay)

    func handleRelayEvent(_ obj: [String: Any]) {
        let rawPhase = ((obj["phase"] as? String) ?? "running").lowercased()
        if rawPhase == "clear" || rawPhase == "idle" {
            dismissActiveRelay()
            return
        }

        let relayId = (obj["relayId"] as? String) ?? (obj["relay_id"] as? String) ?? UUID().uuidString
        let phase = RelayPhase(rawValue: rawPhase) ?? .running
        let fromAgent = (obj["from"] as? String) ?? (obj["from_agent"] as? String) ?? "antigravity"
        let toAgent = (obj["to"] as? String) ?? (obj["to_agent"] as? String) ?? "codex"
        let mode = RelayMode(rawValue: ((obj["mode"] as? String) ?? "review").lowercased()) ?? .review
        let round = max(1, (obj["round"] as? Int) ?? 1)
        let maxRounds = max(1, (obj["maxRounds"] as? Int) ?? (obj["max_rounds"] as? Int) ?? config.maxRounds)
        let allowWrite = (obj["allowWrite"] as? Bool) ?? (obj["allow_write"] as? Bool) ?? (mode == .implement)
        let useWorktree = (obj["useWorktree"] as? Bool) ?? (obj["use_worktree"] as? Bool) ?? false
        let project = (obj["project"] as? String) ?? ""
        let cwd = (obj["cwd"] as? String) ?? ""
        let verdict = RelayVerdict(rawValue: ((obj["verdict"] as? String) ?? "unknown").lowercased()) ?? .unknown
        let summary = (obj["summary"] as? String) ?? ""
        let p0 = max(0, (obj["p0"] as? Int) ?? 0)
        let p1 = max(0, (obj["p1"] as? Int) ?? 0)
        let p2 = max(0, (obj["p2"] as? Int) ?? 0)
        let decisions = max(0, (obj["decisions"] as? Int) ?? 0)
        let elapsedSeconds = obj["elapsedSeconds"] as? Double ?? (obj["elapsed_seconds"] as? Double)
        let reportPath = (obj["reportPath"] as? String) ?? (obj["report_path"] as? String) ?? ""

        let now = Date()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let existingStart: Date
            if let cur = self.activeRelay, cur.relayId == relayId, cur.round == round {
                existingStart = cur.startedAt
            } else {
                existingStart = now
            }

            let next = RelaySnapshot(
                relayId: relayId,
                phase: phase,
                fromAgent: fromAgent,
                toAgent: toAgent,
                mode: mode,
                round: round,
                maxRounds: maxRounds,
                allowWrite: allowWrite,
                useWorktree: useWorktree,
                project: project,
                cwd: cwd,
                startedAt: existingStart,
                updatedAt: now,
                elapsedSeconds: elapsedSeconds,
                verdict: verdict,
                summary: summary,
                p0Count: p0,
                p1Count: p1,
                p2Count: p2,
                decisionsCount: decisions,
                reportPath: reportPath
            )
            self.activeRelay = next
            self.stateLock.lock()
            self.threadSafeActive = next
            self.stateLock.unlock()

            if phase != .running {
                self.reloadRecentHistory()
            }
        }
    }

    func dismissActiveRelay() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.activeRelay = nil
            self.stateLock.lock()
            self.threadSafeActive = nil
            self.stateLock.unlock()
        }
    }

    /// Clears stale running/completed banners automatically when the popover opens.
    func pruneStaleRelayIfNeeded(now: Date = Date()) {
        guard let cur = activeRelay else { return }
        let age = now.timeIntervalSince(cur.updatedAt)
        if cur.phase == .running && age > 180 {
            dismissActiveRelay()
        } else if cur.phase != .running && age > 900 {
            dismissActiveRelay()
        }
    }

    func openReport(_ snapshot: RelaySnapshot) {
        if !snapshot.reportPath.isEmpty, FileManager.default.fileExists(atPath: snapshot.reportPath) {
            NSWorkspace.shared.open(URL(fileURLWithPath: snapshot.reportPath))
            return
        }
        let relaysDir = Self.relaysRootURL
        if FileManager.default.fileExists(atPath: relaysDir.path) {
            NSWorkspace.shared.open(relaysDir)
        }
    }

    func statusJSONThreadSafe() -> String {
        stateLock.lock()
        let active = threadSafeActive
        let cfg = threadSafeConfig
        stateLock.unlock()

        var dict: [String: Any] = [
            "ok": true,
            "config": [
                "enabled": cfg.enabled,
                "default_target": cfg.defaultTarget.rawValue,
                "default_mode": cfg.defaultMode.rawValue,
                "allow_write": cfg.allowWrite,
                "use_worktree": cfg.useWorktree,
                "max_rounds": cfg.maxRounds,
                "effort": cfg.effort.rawValue,
                "show_status_banner": cfg.showStatusBanner
            ]
        ]
        if let active {
            dict["active"] = [
                "relayId": active.relayId,
                "phase": active.phase.rawValue,
                "from": active.fromAgent,
                "to": active.toAgent,
                "mode": active.mode.rawValue,
                "round": active.round,
                "maxRounds": active.maxRounds,
                "allowWrite": active.allowWrite,
                "project": active.project,
                "verdict": active.verdict.rawValue,
                "summary": active.summary,
                "p0": active.p0Count,
                "p1": active.p1Count,
                "p2": active.p2Count,
                "decisions": active.decisionsCount
            ]
        }
        if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return #"{"ok":true}"#
    }

    // MARK: - Environment Probe & History Reload (Utility Queue)

    func refreshEnvironmentAndHistory() {
        ioQueue.async { [weak self] in
            guard let self else { return }
            let home = FileManager.default.homeDirectoryForCurrentUser
            let fm = FileManager.default

            let cliPath = home.appendingPathComponent(".local/bin/agent-relay").path
            let cliOK = fm.isExecutableFile(atPath: cliPath)
            let pluginPath = home.appendingPathComponent(".gemini/config/plugins/agent-relay/plugin.json").path
            let pluginOK = fm.fileExists(atPath: pluginPath)

            let probes = RelayTarget.allCases.map { Self.probeTarget($0, home: home, fm: fm) }
            let history = Self.loadRecentHistoryFromDisk(fm: fm, limit: 10)

            DispatchQueue.main.async {
                self.relayCliInstalled = cliOK
                self.relayPluginInstalled = pluginOK
                self.detectedTargets = probes
                self.recentRelays = history
                self.pruneStaleRelayIfNeeded()
            }
        }
    }

    func reloadRecentHistory() {
        ioQueue.async { [weak self] in
            guard let self else { return }
            let history = Self.loadRecentHistoryFromDisk(fm: FileManager.default, limit: 10)
            DispatchQueue.main.async {
                self.recentRelays = history
            }
        }
    }

    private static func probeTarget(_ target: RelayTarget, home: URL, fm: FileManager) -> RelayTargetProbe {
        var searchDirs: [String] = [
            home.appendingPathComponent(".local/bin").path,
            home.appendingPathComponent("Library/pnpm").path,
            home.appendingPathComponent(".npm-global/bin").path,
            home.appendingPathComponent(".bun/bin").path,
            "/opt/homebrew/bin",
            "/usr/local/bin"
        ]

        // Include fnm & nvm Node version bin directories (newest first)
        for rootRel in [".local/share/fnm/node-versions", ".nvm/versions/node"] {
            let rootURL = home.appendingPathComponent(rootRel)
            if let entries = try? fm.contentsOfDirectory(atPath: rootURL.path) {
                for name in entries.sorted().reversed() {
                    if rootRel.contains("fnm") {
                        searchDirs.append(rootURL.appendingPathComponent("\(name)/installation/bin").path)
                    } else {
                        searchDirs.append(rootURL.appendingPathComponent("\(name)/bin").path)
                    }
                }
            }
        }

        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            searchDirs.insert(contentsOf: envPath.split(separator: ":").map(String.init), at: 0)
        }

        var foundPath: String?
        for dir in searchDirs {
            let candidate = (dir as NSString).appendingPathComponent(target.rawValue)
            if fm.isExecutableFile(atPath: candidate) {
                foundPath = candidate
                break
            }
        }

        if foundPath == nil && target == .claude {
            let sdkRoot = home.appendingPathComponent("Library/Application Support/CherryStudio/Toolchain/claude-agent-sdk")
            if let versions = try? fm.contentsOfDirectory(atPath: sdkRoot.path) {
                for ver in versions.sorted().reversed() {
                    let cand = sdkRoot.appendingPathComponent("\(ver)/darwin-arm64/claude").path
                    if fm.isExecutableFile(atPath: cand) {
                        foundPath = cand
                        break
                    }
                }
            }
        }

        let (authReady, authLabel) = probeAuth(target: target, home: home, fm: fm)
        return RelayTargetProbe(
            target: target,
            installed: foundPath != nil,
            binaryPath: foundPath,
            authReady: authReady,
            authLabel: authLabel
        )
    }

    private static func probeAuth(target: RelayTarget, home: URL, fm: FileManager) -> (Bool, String) {
        let env = ProcessInfo.processInfo.environment
        switch target {
        case .codex:
            if let key = env["OPENAI_API_KEY"], !key.isEmpty {
                return (true, "API Key")
            }
            let authFile = home.appendingPathComponent(".codex/auth.json")
            if let data = try? Data(contentsOf: authFile),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let mode = (obj["auth_mode"] as? String) ?? "chatgpt"
                return (true, mode == "chatgpt" ? "ChatGPT" : mode)
            }
            return (false, L10n.tr("未登录", "Sign in needed"))
        case .claude:
            if let key = env["ANTHROPIC_API_KEY"], !key.isEmpty {
                return (true, "API Key")
            }
            if fm.fileExists(atPath: home.appendingPathComponent(".claude.json").path)
                || fm.fileExists(atPath: home.appendingPathComponent(".claude/.credentials.json").path) {
                return (true, "Claude")
            }
            return (false, L10n.tr("需检查登录", "Check auth"))
        case .gemini:
            if (env["GEMINI_API_KEY"]?.isEmpty == false) || (env["GOOGLE_API_KEY"]?.isEmpty == false) {
                return (true, "API Key")
            }
            if fm.fileExists(atPath: home.appendingPathComponent(".gemini/oauth_creds.json").path) {
                return (true, "Google")
            }
            return (false, L10n.tr("未登录", "Sign in needed"))
        }
    }

    private static func loadRecentHistoryFromDisk(fm: FileManager, limit: Int) -> [RelaySnapshot] {
        guard fm.fileExists(atPath: relaysRootURL.path),
              let projects = try? fm.contentsOfDirectory(at: relaysRootURL, includingPropertiesForKeys: nil) else {
            return []
        }

        var resultFiles: [(URL, Date)] = []
        for projDir in projects {
            guard let relayDirs = try? fm.contentsOfDirectory(at: projDir, includingPropertiesForKeys: nil) else { continue }
            for rDir in relayDirs {
                guard let files = try? fm.contentsOfDirectory(at: rDir, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
                for f in files where f.lastPathComponent.hasPrefix("round-") && f.lastPathComponent.hasSuffix("-result.json") {
                    let mod = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    resultFiles.append((f, mod))
                }
            }
        }

        resultFiles.sort { $0.1 > $1.1 }
        var snapshots: [RelaySnapshot] = []
        for (url, modDate) in resultFiles.prefix(limit) {
            guard let data = try? Data(contentsOf: url),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let relayId = (obj["relay_id"] as? String) ?? url.deletingLastPathComponent().lastPathComponent
            let fromAgent = (obj["from_agent"] as? String) ?? "antigravity"
            let toAgent = (obj["to_agent"] as? String) ?? "codex"
            let mode = RelayMode(rawValue: ((obj["mode"] as? String) ?? "review").lowercased()) ?? .review
            let round = max(1, (obj["round"] as? Int) ?? 1)
            let maxRounds = max(1, (obj["max_rounds"] as? Int) ?? 2)
            let allowWrite = (obj["allow_write"] as? Bool) ?? false
            let project = (obj["project"] as? String) ?? ""
            let cwd = (obj["cwd"] as? String) ?? ""
            let elapsed = obj["elapsed_seconds"] as? Double
            let ok = (obj["ok"] as? Bool) ?? false

            let st = obj["structured"] as? [String: Any] ?? [:]
            let verdict = RelayVerdict(rawValue: ((st["verdict"] as? String) ?? "unknown").lowercased()) ?? .unknown
            let summary = (st["summary"] as? String) ?? ""
            let findings = st["findings"] as? [[String: Any]] ?? []
            var p0 = 0, p1 = 0, p2 = 0
            for item in findings {
                switch ((item["severity"] as? String) ?? "").uppercased() {
                case "P0": p0 += 1
                case "P1": p1 += 1
                case "P2": p2 += 1
                default: break
                }
            }
            let decisions = (st["decisions_needed"] as? [[String: Any]])?.count ?? 0
            let phase: RelayPhase = !ok ? .error : ((verdict == .needsUserDecision || decisions > 0) ? .waiting : .completed)

            var ts = modDate
            if let rawTs = obj["timestamp"] as? String {
                isoLock.lock()
                if let parsed = isoFormatter.date(from: rawTs) { ts = parsed }
                isoLock.unlock()
            }

            snapshots.append(RelaySnapshot(
                relayId: relayId,
                phase: phase,
                fromAgent: fromAgent,
                toAgent: toAgent,
                mode: mode,
                round: round,
                maxRounds: maxRounds,
                allowWrite: allowWrite,
                useWorktree: false,
                project: project,
                cwd: cwd,
                startedAt: ts.addingTimeInterval(-(elapsed ?? 0)),
                updatedAt: ts,
                elapsedSeconds: elapsed,
                verdict: verdict,
                summary: summary,
                p0Count: p0,
                p1Count: p1,
                p2Count: p2,
                decisionsCount: decisions,
                reportPath: url.path
            ))
        }
        return snapshots
    }
}
