import Darwin
import Foundation

struct AgentIntegrationInfo: Identifiable, Equatable {
    let id: String
    let name: String
    let configPath: String
    let detected: Bool
    let installed: Bool
}

private enum FileSnapshot: Equatable {
    case missing
    case present(inode: UInt64, size: Int64, mtimeSec: Int, mtimeNsec: Int, mode: mode_t)
}

private enum SafeWriteResult {
    case ok
    case conflict
    case failed
}

private enum ConfigError: LocalizedError {
    case unreadable(String)
    case invalidJSON(String)
    case notObject(String)

    var errorDescription: String? {
        switch self {
        case .unreadable(let p):
            return L10n.tr("无法读取 \(p)", "Cannot read \(p)")
        case .invalidJSON(let p):
            return L10n.tr("\(p) 不是合法 JSON（可能已损坏或含注释）", "\(p) is not valid JSON")
        case .notObject(let p):
            return L10n.tr("\(p) 顶层不是 JSON 对象", "\(p) top-level value is not a JSON object")
        }
    }
}

final class AgentIntegrationManager: ObservableObject {
    @Published private(set) var items: [AgentIntegrationInfo] = []
    @Published private(set) var lastNotice: String?

    private let home = NSHomeDirectory()
    /// Top-level hook group namespace used exclusively in Antigravity's `hooks.json`.
    private let antigravityGroupKey = "agentiris"
    /// Exact signatures identifying hooks managed by AgentIris (never matching arbitrary user hooks containing "agentiris").
    private static let managedHookSignatures: [String] = [
        "/.agentiris/hook_reporter",
        "/.agentiris/report.py",
        "AgentIris.app/Contents/Resources/hook_reporter",
        "# >>> agentiris-begin >>>",
        "127.0.0.1:4789/hook",
        "127.0.0.1:4789/state/"
    ]
    private static let isoLock = NSLock()
    private static let isoFormatter = ISO8601DateFormatter()
    private let fm = FileManager.default
    private let ioQueue = DispatchQueue(label: "com.agentiris.integrations", qos: .utility)

    private var nativeReporterPath: String { "\(home)/.agentiris/hook_reporter" }
    private var legacyPythonReporterPath: String { "\(home)/.agentiris/report.py" }
    private var activeReporterIsNative: Bool { fm.isExecutableFile(atPath: nativeReporterPath) }
    private var backupDir: String { "\(home)/.agentiris/backups" }
    private var antigravityPath: String { "\(home)/.gemini/config/hooks.json" }
    private var claudePath: String { "\(home)/.claude/settings.json" }
    private var cursorPath: String { "\(home)/.cursor/hooks.json" }
    private var geminiPath: String { "\(home)/.gemini/settings.json" }
    private var codexPath: String { "\(home)/.codex/config.toml" }
    private var windsurfPath: String { "\(home)/.codeium/windsurf/hooks.json" }
    private var codebuddyPath: String { "\(home)/.codebuddy/settings.json" }
    private var dshHarnessDir: String { "\(home)/.dsh-harness" }
    private var dshHooksPath: String { "\(home)/.dsh/agentiris-hooks.json" }
    private var dshPatchFragmentPath: String { "\(home)/.dsh/agentiris-patch.yml" }
    private var dshProfilePatchPath: String { "\(home)/.dsh/profiles/web/cordis.patch.yml" }
    private var dshEnableScriptPath: String { "\(home)/.agentiris/enable-dsh.sh" }

    init() {
        refresh()
        if items.contains(where: { $0.installed })
            || fm.fileExists(atPath: nativeReporterPath)
            || fm.fileExists(atPath: legacyPythonReporterPath) {
            ensureReporter()
        }
        upgradeInstalledHooksIfNeeded()
    }

    func refresh() {
        let next = computeItems(using: fm)
        if next != items {
            items = next
        }
    }

    /// Runs filesystem & JSON integration probes off the main thread so opening the
    /// menu bar panel never blocks first-frame rendering.
    func refreshAsync() {
        ioQueue.async { [weak self] in
            guard let self else { return }
            let localFM = FileManager()
            let next = self.computeItems(using: localFM)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if next != self.items {
                    self.items = next
                }
            }
        }
    }

    private func computeItems(using fileManager: FileManager) -> [AgentIntegrationInfo] {
        return [
            AgentIntegrationInfo(
                id: "antigravity", name: "Antigravity", configPath: antigravityPath,
                detected: genuineDir("\(home)/.gemini/antigravity", fm: fileManager)
                    || genuineDir("\(home)/.gemini/antigravity-ide", fm: fileManager)
                    || jsonHasNonManagedContent(antigravityPath, fm: fileManager)
                    || appInstalled("Antigravity.app", fm: fileManager)
                    || appInstalled("Google Antigravity.app", fm: fileManager)
                    || cliInstalled("agy", fm: fileManager),
                installed: fileContainsMarker(antigravityPath)
            ),
            AgentIntegrationInfo(
                id: "claude-code", name: "Claude Code", configPath: claudePath,
                detected: genuineDir("\(home)/.claude", excluding: "settings.json", fm: fileManager)
                    || fileManager.fileExists(atPath: "\(home)/.claude.json")
                    || jsonHasNonManagedContent(claudePath, fm: fileManager)
                    || cliInstalled("claude", fm: fileManager),
                installed: fileContainsMarker(claudePath)
            ),
            AgentIntegrationInfo(
                id: "cursor", name: "Cursor", configPath: cursorPath,
                detected: genuineDir("\(home)/.cursor", excluding: "hooks.json", fm: fileManager)
                    || jsonHasNonManagedContent(cursorPath, ignoreVersionOnly: true, fm: fileManager)
                    || appInstalled("Cursor.app", fm: fileManager),
                installed: fileContainsMarker(cursorPath)
            ),
            AgentIntegrationInfo(
                id: "gemini-cli", name: "Gemini CLI", configPath: geminiPath,
                detected: fileManager.fileExists(atPath: "\(home)/.gemini/oauth_creds.json")
                    || fileManager.fileExists(atPath: "\(home)/.gemini/google_accounts.json")
                    || jsonHasNonManagedContent(geminiPath, fm: fileManager)
                    || cliInstalled("gemini", fm: fileManager),
                installed: fileContainsMarker(geminiPath)
            ),
            AgentIntegrationInfo(
                id: "codex", name: "Codex CLI", configPath: codexPath,
                detected: fileManager.fileExists(atPath: "\(home)/.codex/auth.json")
                    || genuineDir("\(home)/.codex/sessions", fm: fileManager)
                    || appInstalled("Codex.app", fm: fileManager)
                    || appInstalled("OpenAI Codex.app", fm: fileManager)
                    || cliInstalled("codex", fm: fileManager),
                installed: fileContainsMarker(codexPath)
            ),
            AgentIntegrationInfo(
                id: "windsurf", name: "Windsurf", configPath: windsurfPath,
                detected: genuineDir("\(home)/.codeium/windsurf", excluding: "hooks.json", fm: fileManager)
                    || jsonHasNonManagedContent(windsurfPath, fm: fileManager)
                    || appInstalled("Windsurf.app", fm: fileManager)
                    || appInstalled("Windsurf - Next.app", fm: fileManager),
                installed: fileContainsMarker(windsurfPath)
            ),
            AgentIntegrationInfo(
                id: "workbuddy-code", name: "WorkBuddy Code", configPath: codebuddyPath,
                detected: genuineDir("\(home)/.codebuddy", excluding: "settings.json", fm: fileManager)
                    || jsonHasNonManagedContent(codebuddyPath, fm: fileManager)
                    || appInstalled("CodeBuddy.app", fm: fileManager)
                    || appInstalled("WorkBuddy Code.app", fm: fileManager)
                    || cliInstalled("codebuddy", fm: fileManager),
                installed: fileContainsMarker(codebuddyPath)
            ),
            AgentIntegrationInfo(
                id: "deepseek-harness", name: "DeepSeek Harness", configPath: dshHooksPath,
                detected: fileManager.fileExists(atPath: "\(dshHarnessDir)/start.sh")
                    || appInstalled("DeepSeek Harness.app", fm: fileManager)
                    || appInstalled("DeepSeek.app", fm: fileManager),
                installed: fileContainsMarker(dshHooksPath)
            )
        ]
    }

    /// Only install agents that are actually present. Returns user-facing error messages.
    @discardableResult
    func installAll() -> [String] {
        ensureReporter()
        var errors: [String] = []
        let targets = items.filter { $0.detected }
        for item in targets {
            if let err = install(id: item.id) {
                errors.append("\(item.name)：\(err)")
            }
        }
        refresh()
        return errors
    }

    /// Returns nil on success, otherwise an error message. Never overwrites an unreadable config.
    @discardableResult
    func install(id: String) -> String? {
        ensureReporter()
        lastNotice = nil
        let result: String?
        switch id {
        case "antigravity":
            var json: [String: Any] = [:]
            var snap: FileSnapshot = .missing
            if let err = loadJson(antigravityPath, into: &json, snapshot: &snap) { return err }
            var group: [String: Any] = (json[antigravityGroupKey] as? [String: Any]) ?? [:]
            let decisionMatcher = "ask_question|ask_user_question|notify_user|request_user_input"
            group["enabled"] = true
            group["PreInvocation"] = [["type": "command", "command": cmd("antigravity", "working", "empty"), "timeout": 5]]
            group["PostInvocation"] = [["type": "command", "command": cmd("antigravity", "working", "empty"), "timeout": 5]]
            group["PreToolUse"] = [[
                "matcher": decisionMatcher,
                "hooks": [["type": "command", "command": cmd("antigravity", "waiting", "gemini"), "timeout": 5]]
            ]]
            group["PostToolUse"] = [[
                "matcher": decisionMatcher,
                "hooks": [["type": "command", "command": cmd("antigravity", "working", "empty"), "timeout": 5]]
            ]]
            group["Stop"] = [["type": "command", "command": cmd("antigravity", "done", "empty"), "timeout": 5]]
            json[antigravityGroupKey] = group
            result = errorForWrite(writeJson(antigravityPath, json, expectedSnapshot: snap), path: antigravityPath)

        case "claude-code":
            var json: [String: Any] = [:]
            var snap: FileSnapshot = .missing
            if let err = loadJson(claudePath, into: &json, snapshot: &snap) { return err }
            var hooks = (json["hooks"] as? [String: Any]) ?? [:]
            // working reports double as liveness heartbeats. UserPromptSubmit/Stop do not support matchers.
            let events: [(String, String, String?)] = [
                ("UserPromptSubmit", "working", nil),
                ("PreToolUse", "working", ""),
                ("PostToolUse", "working", ""),
                ("PermissionRequest", "waiting", ""),
                ("Notification", "waiting", "permission_prompt|agent_needs_input"),
                ("PostToolUseFailure", "error", ""),
                ("Stop", "done", nil)
            ]
            for (ev, st, matcher) in events {
                var arr = cleanedArray(hooks[ev])
                var entry: [String: Any] = ["hooks": [["type": "command", "command": cmd("claude-code", st, "empty")]]]
                if let matcher { entry["matcher"] = matcher }
                arr.append(entry)
                hooks[ev] = arr
            }
            json["hooks"] = hooks
            result = errorForWrite(writeJson(claudePath, json, expectedSnapshot: snap), path: claudePath)

        case "cursor":
            var json: [String: Any] = [:]
            var snap: FileSnapshot = .missing
            if let err = loadJson(cursorPath, into: &json, snapshot: &snap) { return err }
            if json["version"] == nil { json["version"] = 1 }
            var hooks = (json["hooks"] as? [String: Any]) ?? [:]
            // afterAgentResponse is observational: {} is safe and gives us a per-turn heartbeat.
            let events: [(String, String, String)] = [
                ("beforeSubmitPrompt", "working", "cursor"),
                ("afterAgentResponse", "working", "empty"),
                ("postToolUseFailure", "error", "empty"),
                ("stop", "done", "empty")
            ]
            for (ev, st, fmt) in events {
                var arr = cleanedArray(hooks[ev])
                arr.append(["command": cmd("cursor", st, fmt)])
                hooks[ev] = arr
            }
            json["hooks"] = hooks
            result = errorForWrite(writeJson(cursorPath, json, expectedSnapshot: snap), path: cursorPath)

        case "gemini-cli":
            var json: [String: Any] = [:]
            var snap: FileSnapshot = .missing
            if let err = loadJson(geminiPath, into: &json, snapshot: &snap) { return err }
            var hooks = (json["hooks"] as? [String: Any]) ?? [:]
            let events: [(String, String, String, String)] = [
                ("BeforeAgent", "working", "gemini", ""),
                ("AfterTool", "working", "empty", ""),
                ("Notification", "waiting", "empty", "ToolPermission"),
                ("AfterAgent", "done", "gemini", "")
            ]
            for (ev, st, fmt, matcher) in events {
                var arr = cleanedArray(hooks[ev])
                arr.append([
                    "matcher": matcher,
                    "hooks": [["name": "agentiris-\(ev.lowercased())", "type": "command", "command": cmd("gemini-cli", st, fmt), "timeout": 3000]]
                ])
                hooks[ev] = arr
            }
            json["hooks"] = hooks
            result = errorForWrite(writeJson(geminiPath, json, expectedSnapshot: snap), path: geminiPath)

        case "codex":
            result = installCodex()

        case "windsurf":
            var json: [String: Any] = [:]
            var snap: FileSnapshot = .missing
            if let err = loadJson(windsurfPath, into: &json, snapshot: &snap) { return err }
            var hooks = (json["hooks"] as? [String: Any]) ?? [:]
            for (ev, st) in [("pre_user_prompt", "working"), ("post_cascade_response", "done")] {
                var arr = cleanedArray(hooks[ev])
                arr.append(["command": cmd("windsurf", st, "empty")])
                hooks[ev] = arr
            }
            json["hooks"] = hooks
            result = errorForWrite(writeJson(windsurfPath, json, expectedSnapshot: snap), path: windsurfPath)

        case "workbuddy-code":
            result = installCodeBuddy()

        case "deepseek-harness":
            result = installDSH()

        default:
            return nil
        }
        refresh()
        return result
    }

    /// WorkBuddy Code / CodeBuddy Code CLI uses the Claude Code hooks schema.
    /// An empty JSON object with exit code 0 is the documented non-blocking output.
    private func installCodeBuddy() -> String? {
        var json: [String: Any] = [:]
        var snap: FileSnapshot = .missing
        if let err = loadJson(codebuddyPath, into: &json, snapshot: &snap) { return err }
        var hooks = (json["hooks"] as? [String: Any]) ?? [:]
        let events: [(String, String, String?)] = [
            ("UserPromptSubmit", "working", nil),
            ("PreToolUse", "working", ""),
            ("PostToolUse", "working", ""),
            ("Notification", "waiting", "permission_prompt"),
            ("PostToolUseFailure", "error", ""),
            ("Stop", "done", nil)
        ]
        for (ev, st, matcher) in events {
            var arr = cleanedArray(hooks[ev])
            var entry: [String: Any] = ["hooks": [["type": "command", "command": cmd("workbuddy-code", st, "empty")]]]
            if let matcher { entry["matcher"] = matcher }
            arr.append(entry)
            hooks[ev] = arr
        }
        json["hooks"] = hooks
        return errorForWrite(writeJson(codebuddyPath, json, expectedSnapshot: snap), path: codebuddyPath)
    }

    /// DeepSeek Harness reuses Claude Code command hooks through
    /// @deepseek-ai/dsh-hooks-claude-code. Only the five events that bridge
    /// actually supports are registered (no Notification/PostToolUseFailure).
    /// We never edit the user's cordis.patch.yml automatically: the bridge
    /// package is not installed in their profile yet and a bad patch would
    /// break DSH startup. Instead we generate an opt-in enable script.
    private func installDSH() -> String? {
        let working = cmd("deepseek-harness", "working", "empty")
        let done = cmd("deepseek-harness", "done", "empty")
        let hooks: [String: Any] = [
            "hooks": [
                "SessionStart": [["matcher": "", "hooks": [["type": "command", "command": working]]]],
                "UserPromptSubmit": [["hooks": [["type": "command", "command": working]]]],
                "PreToolUse": [["matcher": "", "hooks": [["type": "command", "command": working]]]],
                "PostToolUse": [["matcher": "", "hooks": [["type": "command", "command": working]]]],
                "Stop": [["hooks": [["type": "command", "command": done]]]]
            ]
        ]
        guard writeJson(dshHooksPath, hooks) == .ok else { return writeFailMsg(dshHooksPath) }

        let fragment = """
# >>> agentiris-begin >>>
- id: agentiris-hooks
  name: "@deepseek-ai/dsh-hooks-claude-code"
  config:
    configPath: \(dshHooksPath)
# <<< agentiris-end <<<
"""
        guard writeText(dshPatchFragmentPath, fragment, backupExisting: false) == .ok else {
            return writeFailMsg(dshPatchFragmentPath)
        }

        let script = """
#!/bin/zsh
set -euo pipefail
PATCH="\(dshProfilePatchPath)"
FRAGMENT="\(dshPatchFragmentPath)"
BRIDGE="@deepseek-ai/dsh-hooks-claude-code"

if grep -q "agentiris-begin" "$PATCH" 2>/dev/null; then
  echo "AgentIris hooks 已在 profile 中启用。"
  exit 0
fi

echo "1) 安装 DSH hooks 桥接插件..."
cd "\(dshHarnessDir)"
./node_modules/.bin/dsh plugin --profile web add "$BRIDGE"

echo "2) 备份 cordis.patch.yml..."
cp "$PATCH" "$PATCH.agentiris.bak.$(date +%Y%m%d%H%M%S)"

echo "3) 合并 AgentIris patch 片段..."
/usr/bin/python3 - "$PATCH" "$FRAGMENT" <<'PY'
import pathlib, sys
p, f = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
s = p.read_text() if p.exists() else ""
frag = f.read_text().strip() + "\\n"
if "agentiris-begin" in s:
    print("already merged")
else:
    body = [l for l in s.splitlines() if l.strip() and not l.strip().startswith("#")]
    if not body or body == ["[]"]:
        comments = [l for l in s.splitlines() if l.strip().startswith("#")]
        head = ("\\n".join(comments) + "\\n") if comments else ""
        p.write_text(head + frag)
        print("replaced empty patch")
    else:
        p.write_text(s.rstrip() + "\\n" + frag)
        print("appended patch entries")
PY
echo "完成。重启 DeepSeek Harness 后状态灯即可生效。"
"""
        guard writeText(dshEnableScriptPath, script, backupExisting: false, explicitPermissions: 0o755) == .ok else {
            return writeFailMsg(dshEnableScriptPath)
        }
        lastNotice = L10n.tr(
            "DeepSeek Harness 配置已生成，请运行 ~/.agentiris/enable-dsh.sh 完成启用",
            "DeepSeek Harness hooks generated. Run ~/.agentiris/enable-dsh.sh to finish enabling."
        )
        return nil
    }

    /// Moves generated files to the backup folder instead of deleting them.
    private func uninstallDSH() {
        try? fm.createDirectory(atPath: backupDir, withIntermediateDirectories: true)
        let stamp = Self.isoBackupStamp()
        for path in [dshHooksPath, dshPatchFragmentPath, dshEnableScriptPath] where fm.fileExists(atPath: path) {
            let dest = "\(backupDir)/\((path as NSString).lastPathComponent).\(stamp).disabled"
            try? fm.moveItem(atPath: path, toPath: dest)
        }
        lastNotice = L10n.tr(
            "已移除生成的 DSH 配置；若曾运行启用脚本，请手动删除 cordis.patch.yml 中的 agentiris 片段",
            "Removed generated DSH hooks. If you ran the enable script, remove the agentiris block in cordis.patch.yml manually."
        )
    }

    /// Inserts the notify block in the TOP-LEVEL region (before the first [table]).
    /// Refuses to touch the file when a top-level notify already exists, because a
    /// duplicate TOML key makes the whole config unparseable, and aborts if an
    /// existing config.toml cannot be read as UTF-8.
    private func installCodex() -> String? {
        let begin = "# >>> agentiris-begin >>>"
        let end = "# <<< agentiris-end <<<"
        let snap = snapshot(of: codexPath)
        let content: String
        if snap != .missing || fm.fileExists(atPath: codexPath) {
            do {
                content = try String(contentsOfFile: codexPath, encoding: .utf8)
            } catch {
                return L10n.tr(
                    "读取 \(codexPath) 失败（已中止，原文件未改动）：\(error.localizedDescription)",
                    "Failed to read \(codexPath) (aborted, file unchanged): \(error.localizedDescription)"
                )
            }
        } else {
            content = ""
        }
        let cleaned = removeBlock(content, begin: begin, end: end)
        let escapedNative = Self.escapeTomlString(nativeReporterPath)
        let escapedPy = Self.escapeTomlString(legacyPythonReporterPath)
        let notifyLine = activeReporterIsNative
            ? "notify = [\"\(escapedNative)\", \"codex\", \"done\", \"empty\"]"
            : "notify = [\"/usr/bin/python3\", \"\(escapedPy)\", \"codex\", \"done\", \"empty\"]"
        let block = "\(begin)\n\(notifyLine)\n\(end)"

        var lines = cleaned.isEmpty ? [String]() : cleaned.components(separatedBy: "\n")
        var insertAt = lines.count
        var topLevelNotify = false
        for (i, line) in lines.enumerated() {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("[") { insertAt = i; break }
            if t.hasPrefix("notify") && t.contains("=") { topLevelNotify = true }
        }
        if topLevelNotify {
            return L10n.tr(
                "config.toml 顶层已存在 notify；为避免 TOML 重复键，未修改。请手动合并或先移除原有 notify。",
                "Top-level notify already exists in config.toml. Left unchanged to avoid duplicate TOML keys."
            )
        }
        lines.insert(contentsOf: block.components(separatedBy: "\n"), at: insertAt)
        let next = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
        return errorForWrite(writeText(codexPath, next, expectedSnapshot: snap), path: codexPath)
    }

    func uninstall(id: String) {
        lastNotice = nil
        switch id {
        case "antigravity":
            guard fm.fileExists(atPath: antigravityPath) else { break }
            var json: [String: Any] = [:]
            var snap: FileSnapshot = .missing
            guard loadJson(antigravityPath, into: &json, snapshot: &snap) == nil else { break }
            json.removeValue(forKey: antigravityGroupKey)
            _ = writeJson(antigravityPath, json, expectedSnapshot: snap)
        case "claude-code": stripJsonHooks(claudePath)
        case "cursor": stripJsonHooks(cursorPath)
        case "gemini-cli": stripJsonHooks(geminiPath)
        case "windsurf": stripJsonHooks(windsurfPath)
        case "codex":
            let snap = snapshot(of: codexPath)
            if snap != .missing, let content = try? String(contentsOfFile: codexPath, encoding: .utf8) {
                let cleaned = removeBlock(content, begin: "# >>> agentiris-begin >>>", end: "# <<< agentiris-end <<<")
                _ = writeText(codexPath, cleaned.isEmpty ? "" : cleaned + "\n", expectedSnapshot: snap)
            }
        case "workbuddy-code": stripJsonHooks(codebuddyPath)
        case "deepseek-harness": uninstallDSH()
        default: break
        }
        refresh()
    }

    /// Seamlessly upgrades installed hooks to the native C `hook_reporter` (< 2ms, zero Python cold start)
    /// and ensures Antigravity hooks include PreToolUse/PostToolUse decision-prompt rules.
    private func upgradeInstalledHooksIfNeeded() {
        var didUpgrade = false
        if fm.fileExists(atPath: antigravityPath) {
            var json: [String: Any] = [:]
            var snap: FileSnapshot = .missing
            if loadJson(antigravityPath, into: &json, snapshot: &snap) == nil,
               let group = json[antigravityGroupKey] as? [String: Any] {
                let rawText = (try? String(contentsOfFile: antigravityPath, encoding: .utf8)) ?? ""
                let needsNative = activeReporterIsNative && rawText.contains("/.agentiris/report.py")
                if group["PreToolUse"] == nil || group["PostToolUse"] == nil || needsNative {
                    _ = install(id: "antigravity")
                    didUpgrade = true
                }
            }
        }
        if activeReporterIsNative {
            for item in items where item.installed && item.id != "antigravity" {
                if let raw = try? String(contentsOfFile: item.configPath, encoding: .utf8),
                   raw.contains("/.agentiris/report.py") {
                    _ = install(id: item.id)
                    didUpgrade = true
                }
            }
        }
        if didUpgrade {
            refresh()
        }
    }

    private func cmd(_ agent: String, _ state: String, _ fmt: String) -> String {
        if activeReporterIsNative {
            let quoted = nativeReporterPath.contains(" ") ? "\"\(nativeReporterPath)\"" : nativeReporterPath
            return "\(quoted) \(agent) \(state) \(fmt)"
        }
        let quoted = legacyPythonReporterPath.contains(" ") ? "\"\(legacyPythonReporterPath)\"" : legacyPythonReporterPath
        return "/usr/bin/python3 \(quoted) \(agent) \(state) \(fmt)"
    }

    private func ensureReporter() {
        let dir = (nativeReporterPath as NSString).deletingLastPathComponent
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)

        // 1) Install bundled pure-C ARM64 `hook_reporter` (~1.5ms cold start, zero Python startup overhead)
        //    via single atomic POSIX rename so concurrent hook executions never see ENOENT.
        if let resPath = Bundle.main.resourcePath {
            let bundled = (resPath as NSString).appendingPathComponent("hook_reporter")
            if fm.isExecutableFile(atPath: bundled) {
                let bundledData = fm.contents(atPath: bundled)
                let existingData = fm.contents(atPath: nativeReporterPath)
                if let bundledData, bundledData != existingData {
                    _ = writeDataAtomically(
                        bundledData,
                        to: nativeReporterPath,
                        permissions: 0o755,
                        expectedSnapshot: nil
                    )
                } else if fm.fileExists(atPath: nativeReporterPath) {
                    _ = try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: nativeReporterPath)
                }
            }
        }

        // 2) Keep lightweight fallback `report.py` synced (delegates immediately to native binary if present,
        //    with a tight 15ms stdin poll instead of 80ms if ever invoked directly).
        let script = """
#!/usr/bin/env python3
import json, os, select, sys, time, urllib.request

native_bin = os.path.expanduser("~/.agentiris/hook_reporter")
if os.path.isfile(native_bin) and os.access(native_bin, os.X_OK):
    try:
        os.execv(native_bin, [native_bin] + sys.argv[1:])
    except Exception:
        pass

agent = sys.argv[1] if len(sys.argv) > 1 else "agent"
state = sys.argv[2] if len(sys.argv) > 2 else "working"
fmt = sys.argv[3] if len(sys.argv) > 3 else "empty"

chunks = []
try:
    fd = sys.stdin.fileno()
    if not os.isatty(fd):
        os.set_blocking(fd, False)
        deadline = time.monotonic() + 0.015
        while time.monotonic() < deadline:
            rem = max(0.0, deadline - time.monotonic())
            ready, _, _ = select.select([fd], [], [], min(0.01, rem))
            if not ready:
                break
            data = os.read(fd, 65536)
            if not data:
                break
            chunks.append(data)
            if len(b"".join(chunks)) > 131072:
                break
except Exception:
    pass

raw = b"".join(chunks).decode("utf-8", errors="replace")

def parse_obj(text):
    try:
        value = json.loads(text)
        return value if isinstance(value, dict) else {}
    except Exception:
        return {}

data = parse_obj(raw)
if not data:
    for extra in sys.argv[4:]:
        candidate = parse_obj(extra)
        if candidate:
            data = candidate
            break

session = str(
    data.get("conversationId")
    or data.get("session_id")
    or data.get("conversation_id")
    or data.get("cwd")
    or "default"
)
raw_cwd = str(data.get("cwd") or "")
if not raw_cwd:
    ws_paths = data.get("workspacePaths")
    if isinstance(ws_paths, list) and ws_paths:
        raw_cwd = str(ws_paths[0] or "")
project = ""
if raw_cwd:
    cleaned_cwd = raw_cwd.rstrip("/\\\\")
    base = os.path.basename(cleaned_cwd)
    if base and base not in (".", ".."):
        project = base[:40]
ntype = str(data.get("notification_type") or data.get("type") or "")
ev_name = str(data.get("hookEventName") or data.get("hook_event_name") or "")
tool_call = data.get("toolCall") if isinstance(data.get("toolCall"), dict) else {}
tool_name = str(tool_call.get("name") or data.get("tool_name") or "")
detail = str(tool_name or ev_name or ntype or "")
skip_send = False

if ntype in ("idle_prompt", "auth_success"):
    skip_send = True
elif state == "done" and data.get("fullyIdle") is False:
    skip_send = True
elif state == "done" and str(data.get("terminationReason") or "").upper() == "ERROR":
    state = "error"
elif state == "working" and ev_name == "PreToolUse" and tool_name in ("AskUserQuestion", "ask_question", "ask_user_question", "notify_user", "request_user_input"):
    state = "waiting"
elif state == "waiting" and ntype and ntype not in ("permission_prompt", "agent_needs_input", "ToolPermission"):
    skip_send = True

if not skip_send:
    try:
        payload = json.dumps({
            "agent": agent,
            "state": state,
            "session": session,
            "detail": detail,
            "project": project,
        }).encode("utf-8")
        req = urllib.request.Request(
            "http://127.0.0.1:4789/hook",
            data=payload,
            headers={"Content-Type": "application/json", "X-AgentIris": "1"},
            method="POST",
        )
        urllib.request.urlopen(req, timeout=0.25).read()
    except Exception:
        pass

if fmt == "cursor":
    sys.stdout.write('{"continue":true}\\n')
elif fmt == "gemini":
    sys.stdout.write('{"decision":"allow"}\\n')
else:
    sys.stdout.write('{}\\n')
sys.stdout.flush()
sys.exit(0)
"""
        if let existing = try? String(contentsOfFile: legacyPythonReporterPath, encoding: .utf8), existing == script {
            _ = try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: legacyPythonReporterPath)
            return
        }
        _ = writeText(legacyPythonReporterPath, script, backupExisting: false, explicitPermissions: 0o755)
    }

    // MARK: - Safe config IO

    private static func escapeTomlString(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private func snapshot(of path: String) -> FileSnapshot {
        var st = stat()
        guard stat(path, &st) == 0 else { return .missing }
        return .present(
            inode: UInt64(st.st_ino),
            size: Int64(st.st_size),
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            mode: st.st_mode
        )
    }

    private func readJson(_ path: String, snapshot outSnapshot: inout FileSnapshot) -> Result<[String: Any], Error> {
        outSnapshot = snapshot(of: path)
        guard outSnapshot != .missing || fm.fileExists(atPath: path) else { return .success([:]) }
        guard let data = fm.contents(atPath: path) else { return .failure(ConfigError.unreadable(path)) }
        guard let obj = try? JSONSerialization.jsonObject(with: data) else { return .failure(ConfigError.invalidJSON(path)) }
        guard let dict = obj as? [String: Any] else { return .failure(ConfigError.notObject(path)) }
        return .success(dict)
    }

    private func writeFailMsg(_ path: String) -> String {
        L10n.tr("写入 \(path) 失败", "Failed to write \(path)")
    }

    private func errorForWrite(_ outcome: SafeWriteResult, path: String) -> String? {
        switch outcome {
        case .ok:
            return nil
        case .conflict:
            return L10n.tr(
                "\(path) 在保存前已被其他进程修改（已中止覆盖，请重试）",
                "\(path) was modified externally before saving (aborted to avoid clobbering changes; please retry)"
            )
        case .failed:
            return writeFailMsg(path)
        }
    }

    private func loadJson(_ path: String, into json: inout [String: Any], snapshot outSnapshot: inout FileSnapshot) -> String? {
        switch readJson(path, snapshot: &outSnapshot) {
        case .success(let value):
            json = value
            return nil
        case .failure(let error):
            return L10n.tr(
                "读取 \(path) 失败（已中止，原文件未改动）：\(error.localizedDescription)",
                "Failed to read \(path) (aborted, file unchanged): \(error.localizedDescription)"
            )
        }
    }

    @discardableResult
    private func writeJson(_ path: String, _ obj: [String: Any], expectedSnapshot: FileSnapshot? = nil) -> SafeWriteResult {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let str = String(data: data, encoding: .utf8) else { return .failed }
        return writeText(path, str + "\n", expectedSnapshot: expectedSnapshot)
    }

    @discardableResult
    private func writeText(
        _ path: String,
        _ content: String,
        backupExisting: Bool = true,
        expectedSnapshot: FileSnapshot? = nil,
        explicitPermissions: mode_t? = nil
    ) -> SafeWriteResult {
        guard let data = content.data(using: .utf8) else { return .failed }
        let dir = (path as NSString).deletingLastPathComponent
        do {
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        } catch {
            NSLog("[AgentIris] createDirectory failed for \(dir): \(error)")
            return .failed
        }

        if let expected = expectedSnapshot, snapshot(of: path) != expected {
            NSLog("[AgentIris] aborted write to \(path): file modified concurrently")
            return .conflict
        }

        if backupExisting && fm.fileExists(atPath: path) {
            backup(path)
        }

        let targetPermissions: mode_t
        if let explicitPermissions {
            targetPermissions = explicitPermissions
        } else if case .present(_, _, _, _, let origMode)? = expectedSnapshot {
            targetPermissions = origMode & 0o777
        } else if case .present(_, _, _, _, let curMode) = snapshot(of: path) {
            targetPermissions = curMode & 0o777
        } else {
            // Default to owner-only 0600 for newly created agent config files (may hold tokens/MCP secrets).
            targetPermissions = 0o600
        }

        return writeDataAtomically(data, to: path, permissions: targetPermissions, expectedSnapshot: expectedSnapshot)
    }

    @discardableResult
    private func writeDataAtomically(
        _ data: Data,
        to path: String,
        permissions: mode_t,
        expectedSnapshot: FileSnapshot?
    ) -> SafeWriteResult {
        let dir = (path as NSString).deletingLastPathComponent
        let base = (path as NSString).lastPathComponent
        let tmpPath = "\(dir)/.\(base).agentiris.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString.prefix(8)).tmp"

        let fd = Darwin.open(tmpPath, O_WRONLY | O_CREAT | O_EXCL, permissions)
        guard fd >= 0 else {
            NSLog("[AgentIris] open temp failed for \(path): errno=\(errno)")
            return .failed
        }

        var cleanupTmp = true
        defer {
            if cleanupTmp {
                _ = Darwin.unlink(tmpPath)
            }
        }

        // Explicitly apply desired mode (unaffected by process umask).
        _ = Darwin.fchmod(fd, permissions)

        let wroteAll: Bool = data.withUnsafeBytes { rawBuf in
            guard let basePtr = rawBuf.baseAddress else { return true }
            var total = 0
            while total < rawBuf.count {
                let n = Darwin.write(fd, basePtr.advanced(by: total), rawBuf.count - total)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                total += n
            }
            return true
        }
        guard wroteAll else {
            _ = Darwin.close(fd)
            return .failed
        }

        _ = Darwin.fsync(fd)
        guard Darwin.close(fd) == 0 else {
            return .failed
        }

        if let expected = expectedSnapshot, snapshot(of: path) != expected {
            NSLog("[AgentIris] aborted atomic rename for \(path): file modified concurrently")
            return .conflict
        }

        if Darwin.rename(tmpPath, path) == 0 {
            cleanupTmp = false
            return .ok
        }

        NSLog("[AgentIris] rename failed for \(path): errno=\(errno)")
        return .failed
    }

    private static func isoBackupStamp() -> String {
        isoLock.lock()
        defer { isoLock.unlock() }
        return isoFormatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")
    }

    private func backup(_ path: String) {
        try? fm.createDirectory(atPath: backupDir, withIntermediateDirectories: true)
        _ = Darwin.chmod(backupDir, 0o700)
        let name = (path as NSString).lastPathComponent
        let stamp = Self.isoBackupStamp()
        let pid = ProcessInfo.processInfo.processIdentifier
        let dest = "\(backupDir)/\(name).\(stamp).\(pid).bak"
        try? fm.copyItem(atPath: path, toPath: dest)
        _ = Darwin.chmod(dest, 0o600)
    }

    private func genuineDir(_ path: String, excluding: String? = nil, fm fileManager: FileManager = FileManager.default) -> Bool {
        guard let entries = try? fileManager.contentsOfDirectory(atPath: path) else { return false }
        return entries.contains { $0 != ".DS_Store" && $0 != excluding }
    }

    /// Returns true only if a JSON config contains real user/tool settings beyond
    /// hooks written by AgentIris itself.
    private func jsonHasNonManagedContent(_ path: String, ignoreVersionOnly: Bool = false, fm fileManager: FileManager = FileManager.default) -> Bool {
        guard fileManager.fileExists(atPath: path),
              let data = fileManager.contents(atPath: path),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        var copy = raw
        if path == antigravityPath {
            copy.removeValue(forKey: antigravityGroupKey)
        }
        if var hooks = copy["hooks"] as? [String: Any] {
            for k in Array(hooks.keys) {
                if let arr = hooks[k] as? [Any] {
                    let cleaned = cleanedArray(arr)
                    if cleaned.isEmpty { hooks.removeValue(forKey: k) } else { hooks[k] = cleaned }
                }
            }
            if hooks.isEmpty { copy.removeValue(forKey: "hooks") } else { copy["hooks"] = hooks }
        }
        if ignoreVersionOnly {
            copy.removeValue(forKey: "version")
        }
        return !copy.isEmpty
    }

    private func appInstalled(_ appName: String, fm fileManager: FileManager = FileManager.default) -> Bool {
        fileManager.fileExists(atPath: "/Applications/\(appName)")
            || fileManager.fileExists(atPath: "\(home)/Applications/\(appName)")
    }

    private func cliInstalled(_ binary: String, fm fileManager: FileManager = FileManager.default) -> Bool {
        var dirs = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.local/bin",
            "\(home)/.npm-global/bin",
            "\(home)/.volta/bin",
            "\(home)/.cargo/bin",
            "\(home)/.fnm/current/bin",
            "\(home)/Library/Application Support/fnm/aliases/default/bin"
        ]
        // Scan common nvm & fnm node-version bin directories if present.
        for root in [
            "\(home)/.nvm/versions/node",
            "\(home)/.fnm/node-versions",
            "\(home)/Library/Application Support/fnm/node-versions"
        ] {
            if let versions = try? fileManager.contentsOfDirectory(atPath: root) {
                for v in versions where !v.hasPrefix(".") {
                    dirs.append("\(root)/\(v)/bin")
                    dirs.append("\(root)/\(v)/installation/bin")
                }
            }
        }
        return dirs.contains { fileManager.isExecutableFile(atPath: "\($0)/\(binary)") }
    }

    private func isManagedHookText(_ text: String) -> Bool {
        Self.managedHookSignatures.contains { text.contains($0) }
    }

    private func fileContainsMarker(_ path: String) -> Bool {
        guard let s = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
        if path == antigravityPath,
           let data = s.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           obj[antigravityGroupKey] != nil {
            return true
        }
        return isManagedHookText(s)
    }

    private func cleanedArray(_ value: Any?) -> [Any] {
        guard let arr = value as? [Any] else { return [] }
        return arr.filter { item in
            guard let data = try? JSONSerialization.data(withJSONObject: item, options: [.withoutEscapingSlashes]),
                  let str = String(data: data, encoding: .utf8) else { return true }
            return !isManagedHookText(str)
        }
    }

    private func stripJsonHooks(_ path: String) {
        guard fm.fileExists(atPath: path) else { return }
        var json: [String: Any] = [:]
        var snap: FileSnapshot = .missing
        guard loadJson(path, into: &json, snapshot: &snap) == nil else { return }
        if var hooks = json["hooks"] as? [String: Any] {
            for k in Array(hooks.keys) {
                guard let arr = hooks[k] as? [Any] else { continue }
                let cleaned = cleanedArray(arr)
                if cleaned.isEmpty { hooks.removeValue(forKey: k) } else { hooks[k] = cleaned }
            }
            json["hooks"] = hooks
        }
        _ = writeJson(path, json, expectedSnapshot: snap)
    }

    private func removeBlock(_ content: String, begin: String, end: String) -> String {
        guard let r1 = content.range(of: begin), let r2 = content.range(of: end), r1.lowerBound <= r2.upperBound else {
            return content
        }
        var copy = content
        copy.removeSubrange(r1.lowerBound..<r2.upperBound)
        return copy.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
