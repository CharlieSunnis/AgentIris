import AppKit
import ApplicationServices
import SwiftUI

/// Provides native macOS .app icon lookup + pixel-matched custom Retina vector
/// brand icons for every supported AI Coding Agent (CLI & Desktop).
enum AgentVisualCatalog {
    private static var appIconCache: [String: NSImage] = [:]
    private static var checkedAppIcons: Set<String> = []
    private static var launchableCache: [String: Bool] = [:]
    private static let axQueue = DispatchQueue(label: "com.agentiris.ax", qos: .userInitiated)

    static func invalidateCache() {
        appIconCache.removeAll()
        checkedAppIcons.removeAll()
        launchableCache.removeAll()
    }

    static func displayName(for id: String) -> String {
        switch id {
        case "antigravity": return "Antigravity"
        case "claude-code": return "Claude Code"
        case "cursor": return "Cursor"
        case "gemini-cli": return "Gemini CLI"
        case "codex": return "Codex CLI"
        case "windsurf": return "Windsurf"
        case "workbuddy-code": return "WorkBuddy Code"
        case "workbuddy-desktop": return L10n.tr("WorkBuddy 客户端", "WorkBuddy Desktop")
        case "deepseek-harness": return "DeepSeek Harness"
        case "manual": return L10n.tr("手动预览", "Manual Preview")
        case "http": return L10n.tr("本地 Webhook", "Local Webhook")
        default: return id
        }
    }

    /// Resolves the installed macOS .app bundle URL for an Agent, if any.
    static func appBundleURL(for id: String, includeSharedFallback: Bool = true) -> URL? {
        let appNames: [String]
        switch id {
        case "antigravity":
            appNames = ["Antigravity.app", "Google Antigravity.app"]
        case "cursor":
            appNames = ["Cursor.app"]
        case "windsurf":
            appNames = ["Windsurf.app", "Windsurf - Next.app"]
        case "workbuddy-desktop":
            appNames = ["WorkBuddy.app"]
        case "workbuddy-code":
            appNames = includeSharedFallback
                ? ["CodeBuddy.app", "WorkBuddy Code.app", "WorkBuddy.app"]
                : ["CodeBuddy.app", "WorkBuddy Code.app"]
        case "deepseek-harness":
            appNames = ["DeepSeek Harness.app", "DeepSeek.app"]
        case "codex":
            appNames = ["Codex.app", "OpenAI Codex.app"]
        case "claude-code":
            appNames = ["Claude.app"]
        default:
            appNames = []
        }

        let fm = FileManager.default
        let home = NSHomeDirectory()
        for appName in appNames {
            for path in ["/Applications/\(appName)", "\(home)/Applications/\(appName)"] {
                if fm.fileExists(atPath: path) {
                    return URL(fileURLWithPath: path)
                }
            }
        }
        return nil
    }

    /// Resolves an installed CLI executable path for terminal-based Agents.
    static func cliExecutablePath(for id: String) -> String? {
        let fm = FileManager.default
        let home = NSHomeDirectory()

        if id == "deepseek-harness" {
            let startScript = "\(home)/.dsh-harness/start.sh"
            return fm.fileExists(atPath: startScript) ? startScript : nil
        }

        let binName: String?
        switch id {
        case "antigravity": binName = "agy"
        case "claude-code": binName = "claude"
        case "gemini-cli": binName = "gemini"
        case "codex": binName = "codex"
        case "workbuddy-code": binName = "codebuddy"
        default: binName = nil
        }
        guard let binName else { return nil }

        var searchDirs = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.local/bin",
            "\(home)/.npm-global/bin",
            "\(home)/.volta/bin",
            "\(home)/.cargo/bin",
            "\(home)/.bun/bin",
            "\(home)/Library/pnpm",
            "\(home)/.fnm/current/bin",
            "\(home)/Library/Application Support/fnm/aliases/default/bin"
        ]
        for root in [
            "\(home)/.nvm/versions/node",
            "\(home)/.fnm/node-versions",
            "\(home)/.local/share/fnm/node-versions",
            "\(home)/Library/Application Support/fnm/node-versions"
        ] {
            if let versions = try? fm.contentsOfDirectory(atPath: root) {
                for ver in versions.sorted().reversed() where !ver.hasPrefix(".") {
                    searchDirs.append("\(root)/\(ver)/bin")
                    searchDirs.append("\(root)/\(ver)/installation/bin")
                }
            }
        }
        for dir in searchDirs {
            let candidate = "\(dir)/\(binName)"
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    static func canLaunch(_ id: String) -> Bool {
        if let cached = launchableCache[id] { return cached }
        let ok = appBundleURL(for: id) != nil || cliExecutablePath(for: id) != nil || id == "cli"
        launchableCache[id] = ok
        return ok
    }

    private static let terminalAppNames: [String] = [
        "Ghostty", "Warp", "iTerm2", "iTerm", "Terminal", "WezTerm", "Alacritty", "kitty"
    ]

    private static let ideFallbackNames: [String] = [
        "Antigravity", "Google Antigravity", "Cursor", "Visual Studio Code", "Code", "Windsurf", "CodeBuddy", "WorkBuddy"
    ]

    private static func candidateProcessNames(for agentId: String) -> [String] {
        switch agentId {
        case "antigravity": return ["Antigravity", "Google Antigravity"]
        case "cursor": return ["Cursor"]
        case "windsurf": return ["Windsurf", "Windsurf - Next"]
        case "workbuddy-desktop": return ["WorkBuddy"]
        case "workbuddy-code": return ["CodeBuddy", "WorkBuddy Code", "WorkBuddy"] + terminalAppNames
        case "deepseek-harness": return ["DeepSeek Harness", "DeepSeek"] + terminalAppNames
        case "codex": return ["Codex", "OpenAI Codex"] + terminalAppNames
        case "claude-code": return terminalAppNames + ["Claude"] + ideFallbackNames
        case "gemini-cli", "cli": return terminalAppNames + ideFallbackNames
        default: return terminalAppNames + ideFallbackNames
        }
    }

    /// Returns true if the frontmost macOS app matches this Agent (used to suppress redundant background alerts).
    static func isAgentFrontmost(_ agentId: String) -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        let name = front.localizedName ?? ""
        let bundleName = front.bundleURL?.deletingPathExtension().lastPathComponent ?? ""
        let candidates = candidateProcessNames(for: agentId)
        for c in candidates {
            if name.localizedCaseInsensitiveCompare(c) == .orderedSame
                || bundleName.localizedCaseInsensitiveCompare(c) == .orderedSame {
                return true
            }
        }
        return false
    }

    /// Smart focus-or-launch:
    /// - When `preferFocusRunning` is true (active session, notification click, or history click),
    ///   activates the running Agent / Terminal app and raises the window matching `project` (best-effort via AX).
    /// - Otherwise launches the Agent's app or CLI normally.
    static func focusOrLaunch(
        agentId: String,
        project: String = "",
        preferFocusRunning: Bool = false,
        completion: @escaping (Bool, String?) -> Void
    ) {
        let cleanProj = project.trimmingCharacters(in: .whitespacesAndNewlines)

        if preferFocusRunning {
            let running = NSWorkspace.shared.runningApplications.filter { !$0.isTerminated }
            let candidates = candidateProcessNames(for: agentId)
            var matchedApps: [NSRunningApplication] = []
            var seenPids = Set<pid_t>()
            for cand in candidates {
                if let app = running.first(where: { matchesApp($0, candidateName: cand) }),
                   seenPids.insert(app.processIdentifier).inserted {
                    matchedApps.append(app)
                }
            }

            if !matchedApps.isEmpty {
                if !cleanProj.isEmpty && AXIsProcessTrusted() {
                    // Run cross-process Accessibility queries off the main thread with a strict 300ms timeout
                    // so a hung IDE/Electron window can never freeze AgentIris's UI.
                    let pids = matchedApps.map(\.processIdentifier)
                    axQueue.async {
                        var winnerPid: pid_t?
                        for pid in pids {
                            if raiseMatchingAXWindow(pid: pid, project: cleanProj) {
                                winnerPid = pid
                                break
                            }
                        }
                        DispatchQueue.main.async {
                            let target = matchedApps.first(where: { $0.processIdentifier == winnerPid }) ?? matchedApps[0]
                            target.activate(options: [.activateAllWindows])
                            completion(true, nil)
                        }
                    }
                    return
                }

                matchedApps[0].activate(options: [.activateAllWindows])
                completion(true, nil)
                return
            }
        }

        launch(agentId: agentId, completion: completion)
    }

    private static func matchesApp(_ app: NSRunningApplication, candidateName: String) -> Bool {
        if let n = app.localizedName, n.localizedCaseInsensitiveCompare(candidateName) == .orderedSame {
            return true
        }
        if let bn = app.bundleURL?.deletingPathExtension().lastPathComponent,
           bn.localizedCaseInsensitiveCompare(candidateName) == .orderedSame {
            return true
        }
        return false
    }

    /// Raises the first window of `pid` whose AX title contains `project`. Never prompts for permissions.
    private static func raiseMatchingAXWindow(pid: pid_t, project: String) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let appElem = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElem, 0.3)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement] else {
            return false
        }
        for win in windows {
            AXUIElementSetMessagingTimeout(win, 0.3)
            var titleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleRef) == .success,
               let title = titleRef as? String,
               title.localizedCaseInsensitiveContains(project) {
                AXUIElementPerformAction(win, kAXRaiseAction as CFString)
                AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
                return true
            }
        }
        return false
    }

    /// Launches or activates the Agent's desktop .app (or opens its CLI in Terminal).
    static func launch(agentId: String, completion: @escaping (Bool, String?) -> Void) {
        // 1. Prefer dedicated desktop .app bundle (for CLI tools, check dedicated app -> CLI -> shared app)
        if let dedicatedApp = appBundleURL(for: agentId, includeSharedFallback: false),
           agentId != "claude-code" {
            openAppBundle(at: dedicatedApp, name: displayName(for: agentId), completion: completion)
            return
        }

        // 2. For CLI-first agents, launch CLI in Terminal if installed
        if let cliPath = cliExecutablePath(for: agentId) {
            openCliInTerminal(path: cliPath, completion: completion)
            return
        }

        // 3. Fallback to shared desktop .app (e.g. WorkBuddy.app / Claude.app)
        if let fallbackApp = appBundleURL(for: agentId, includeSharedFallback: true) {
            openAppBundle(at: fallbackApp, name: displayName(for: agentId), completion: completion)
            return
        }

        completion(false, L10n.tr(
            "未找到 \(displayName(for: agentId)) 的可启动应用",
            "No launchable app found for \(displayName(for: agentId))"
        ))
    }

    private static func openAppBundle(at url: URL, name: String, completion: @escaping (Bool, String?) -> Void) {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, error in
            DispatchQueue.main.async {
                if let error {
                    completion(false, L10n.tr(
                        "启动 \(name) 失败：\(error.localizedDescription)",
                        "Failed to launch \(name): \(error.localizedDescription)"
                    ))
                } else {
                    completion(true, nil)
                }
            }
        }
    }

    private static func openCliInTerminal(path: String, completion: @escaping (Bool, String?) -> Void) {
        // POSIX single-quote the executable path so shell metacharacters ($, `, !, spaces)
        // are never evaluated by the interactive shell, then escape for AppleScript string literal.
        let shellQuoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let appleScriptEscaped = shellQuoted
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = """
        tell application "Terminal"
            do script "\(appleScriptEscaped)"
            activate
        end tell
        """
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", script]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do {
                try p.run()
                p.waitUntilExit()
                let ok = p.terminationStatus == 0
                DispatchQueue.main.async {
                    completion(ok, ok ? nil : L10n.tr("无法打开终端启动 CLI", "Unable to open Terminal for CLI"))
                }
            } catch {
                DispatchQueue.main.async {
                    completion(false, L10n.tr("无法打开终端启动 CLI", "Unable to open Terminal for CLI"))
                }
            }
        }
    }

    /// Returns a real installed macOS .app icon if present, along with whether a
    /// subtle CLI indicator should distinguish a CLI tool sharing a desktop app's icon.
    static func resolvedAppIcon(for id: String) -> (image: NSImage, showCliTag: Bool)? {
        let candidates: [(appName: String, showCliTag: Bool)]
        switch id {
        case "antigravity":
            candidates = [("Antigravity.app", false), ("Google Antigravity.app", false)]
        case "cursor":
            candidates = [("Cursor.app", false)]
        case "windsurf":
            candidates = [("Windsurf.app", false), ("Windsurf - Next.app", false)]
        case "workbuddy-desktop":
            candidates = [("WorkBuddy.app", false)]
        case "workbuddy-code":
            candidates = [("CodeBuddy.app", false), ("WorkBuddy Code.app", false), ("WorkBuddy.app", true)]
        case "deepseek-harness":
            candidates = [("DeepSeek Harness.app", false), ("DeepSeek.app", false)]
        case "codex":
            candidates = [("Codex.app", false), ("OpenAI Codex.app", false)]
        default:
            candidates = []
        }

        guard !candidates.isEmpty else { return nil }

        let fm = FileManager.default
        let home = NSHomeDirectory()
        for entry in candidates {
            let cacheKey = "\(id):\(entry.appName)"
            if checkedAppIcons.contains(cacheKey) {
                if let cached = appIconCache[cacheKey] {
                    return (cached, entry.showCliTag)
                }
                continue
            }
            checkedAppIcons.insert(cacheKey)
            let paths = [
                "/Applications/\(entry.appName)",
                "\(home)/Applications/\(entry.appName)"
            ]
            for path in paths where fm.fileExists(atPath: path) {
                let icon = NSWorkspace.shared.icon(forFile: path)
                icon.size = NSSize(width: 64, height: 64)
                appIconCache[cacheKey] = icon
                return (icon, entry.showCliTag)
            }
        }
        return nil
    }
}

/// Renders a unified 32x32 Apple-proportioned Agent icon:
/// - Installed desktop apps display their authentic macOS .app icon (full 32x32 including Apple squircle padding).
/// - CLI / uninstalled agents display a pixel-matched 26x26 vector brand squircle centered inside 32x32.
struct AgentBrandIconView: View {
    let agentId: String
    let isActive: Bool
    let statusColor: Color
    var size: CGFloat = 32

    var body: some View {
        let vectorSize = size * 0.8125
        let dotSize = size >= 28 ? 8.5 : 7.0

        ZStack(alignment: .bottomTrailing) {
            ZStack(alignment: .topTrailing) {
                if let resolved = AgentVisualCatalog.resolvedAppIcon(for: agentId) {
                    Image(nsImage: resolved.image)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: size, height: size)
                        .overlay(alignment: .bottomLeading) {
                            if resolved.showCliTag && size >= 28 {
                                cliMiniTag
                                    .offset(x: 1, y: -1)
                            }
                        }
                } else {
                    customVectorBadge
                        .frame(width: vectorSize, height: vectorSize)
                        .shadow(color: Color.black.opacity(0.35), radius: 2, y: 1)
                        .frame(width: size, height: size)
                }
            }

            if isActive {
                Circle()
                    .fill(statusColor)
                    .frame(width: dotSize, height: dotSize)
                    .overlay(
                        Circle()
                            .strokeBorder(Color(red: 0.05, green: 0.055, blue: 0.068), lineWidth: 1.5)
                    )
                    .offset(x: -1, y: -1)
            }
        }
        .frame(width: size, height: size)
    }

    private var cliMiniTag: some View {
        Text(">_")
            .font(.system(size: 6.5, weight: .bold, design: .monospaced))
            .foregroundStyle(.white)
            .padding(.horizontal, 2.5)
            .padding(.vertical, 1)
            .background(Color(red: 0.10, green: 0.12, blue: 0.15), in: RoundedRectangle(cornerRadius: 3, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.28), lineWidth: 0.6)
            )
    }

    @ViewBuilder
    private var customVectorBadge: some View {
        switch agentId {
        case "claude-code":
            claudeBadge
        case "gemini-cli":
            geminiBadge
        case "codex":
            codexBadge
        case "cursor":
            cursorBadge
        case "windsurf":
            windsurfBadge
        case "deepseek-harness":
            deepseekBadge
        case "antigravity":
            antigravityBadge
        case "workbuddy-code":
            workbuddyBadge(isCli: true)
        case "workbuddy-desktop":
            workbuddyBadge(isCli: false)
        case "manual":
            manualPreviewBadge
        default:
            genericWebhookBadge
        }
    }

    // MARK: - Brand Vector Icons

    /// Claude Code: Warm terracotta squircle + Anthropic starburst spark
    private var claudeBadge: some View {
        squircle(
            gradient: [Color(red: 0.86, green: 0.48, blue: 0.34), Color(red: 0.74, green: 0.35, blue: 0.22)],
            borderOpacity: 0.20
        ) {
            Canvas { ctx, size in
                let c = CGPoint(x: size.width / 2, y: size.height / 2)
                let rayCount = 12
                let innerR = size.width * 0.10
                for i in 0..<rayCount {
                    let angle = (Double(i) / Double(rayCount)) * Double.pi * 2.0 - Double.pi / 2.0
                    let outerR = size.width * (i % 2 == 0 ? 0.37 : 0.30)
                    var path = Path()
                    path.move(to: CGPoint(x: c.x + cos(angle) * innerR, y: c.y + sin(angle) * innerR))
                    path.addLine(to: CGPoint(x: c.x + cos(angle) * outerR, y: c.y + sin(angle) * outerR))
                    ctx.stroke(
                        path,
                        with: .color(Color(red: 1.0, green: 0.97, blue: 0.94)),
                        style: StrokeStyle(lineWidth: i % 2 == 0 ? 1.85 : 1.45, lineCap: .round)
                    )
                }
                let hub = CGRect(x: c.x - 2.1, y: c.y - 2.1, width: 4.2, height: 4.2)
                ctx.fill(Path(ellipseIn: hub), with: .color(Color(red: 1.0, green: 0.97, blue: 0.94)))
            }
        }
    }

    /// Gemini CLI: Deep midnight squircle + Google Gemini 4-point concave gradient star
    private var geminiBadge: some View {
        squircle(
            gradient: [Color(red: 0.10, green: 0.13, blue: 0.22), Color(red: 0.05, green: 0.07, blue: 0.13)],
            borderOpacity: 0.20
        ) {
            Canvas { ctx, size in
                let w = size.width
                let h = size.height
                let cx = w * 0.5
                let cy = h * 0.5
                let r = w * 0.37
                var star = Path()
                star.move(to: CGPoint(x: cx, y: cy - r))
                star.addQuadCurve(to: CGPoint(x: cx + r, y: cy), control: CGPoint(x: cx + r * 0.08, y: cy - r * 0.08))
                star.addQuadCurve(to: CGPoint(x: cx, y: cy + r), control: CGPoint(x: cx + r * 0.08, y: cy + r * 0.08))
                star.addQuadCurve(to: CGPoint(x: cx - r, y: cy), control: CGPoint(x: cx - r * 0.08, y: cy + r * 0.08))
                star.addQuadCurve(to: CGPoint(x: cx, y: cy - r), control: CGPoint(x: cx - r * 0.08, y: cy - r * 0.08))
                star.closeSubpath()

                let grad = Gradient(colors: [
                    Color(red: 0.27, green: 0.58, blue: 0.98),
                    Color(red: 0.58, green: 0.45, blue: 0.96),
                    Color(red: 0.88, green: 0.42, blue: 0.54)
                ])
                ctx.fill(
                    star,
                    with: .linearGradient(grad, startPoint: CGPoint(x: cx - r, y: cy - r), endPoint: CGPoint(x: cx + r, y: cy + r))
                )
            }
        }
    }

    /// Codex CLI: OpenAI obsidian squircle + 6-petal hexagonal interlocking blossom
    private var codexBadge: some View {
        squircle(
            gradient: [Color(red: 0.15, green: 0.17, blue: 0.21), Color(red: 0.07, green: 0.08, blue: 0.11)],
            borderOpacity: 0.22
        ) {
            Canvas { ctx, size in
                let c = CGPoint(x: size.width / 2, y: size.height / 2)
                let orbitR = size.width * 0.175
                let loopW = size.width * 0.24
                let loopH = size.width * 0.36
                for i in 0..<6 {
                    let angle = (Double(i) / 6.0) * Double.pi * 2.0
                    var sub = ctx
                    sub.translateBy(x: c.x + cos(angle) * orbitR, y: c.y + sin(angle) * orbitR)
                    sub.rotate(by: .radians(angle + Double.pi / 2.0))
                    let rect = CGRect(x: -loopW / 2, y: -loopH / 2, width: loopW, height: loopH)
                    let petal = Path(roundedRect: rect, cornerRadius: loopW / 2)
                    sub.stroke(petal, with: .color(.white.opacity(0.95)), lineWidth: 1.45)
                }
            }
        }
    }

    /// Cursor: Dark obsidian squircle + iconic isometric 3D shaded cube
    private var cursorBadge: some View {
        squircle(
            gradient: [Color(red: 0.13, green: 0.14, blue: 0.17), Color(red: 0.06, green: 0.06, blue: 0.08)],
            borderOpacity: 0.22
        ) {
            Canvas { ctx, size in
                let cx = size.width * 0.5
                let cy = size.height * 0.5
                let r = size.width * 0.36
                let dx = r * 0.866
                let dy = r * 0.5

                let top = CGPoint(x: cx, y: cy - r)
                let upperRight = CGPoint(x: cx + dx, y: cy - dy)
                let lowerRight = CGPoint(x: cx + dx, y: cy + dy)
                let bottom = CGPoint(x: cx, y: cy + r)
                let lowerLeft = CGPoint(x: cx - dx, y: cy + dy)
                let upperLeft = CGPoint(x: cx - dx, y: cy - dy)
                let center = CGPoint(x: cx, y: cy)

                var topFace = Path()
                topFace.addLines([top, upperRight, center, upperLeft, top])
                ctx.fill(topFace, with: .color(.white.opacity(0.96)))

                var rightFace = Path()
                rightFace.addLines([center, upperRight, lowerRight, bottom, center])
                ctx.fill(rightFace, with: .color(Color(white: 0.62)))

                var leftFace = Path()
                leftFace.addLines([center, upperLeft, lowerLeft, bottom, center])
                ctx.fill(leftFace, with: .color(Color(white: 0.36)))

                // Inner bright cursor triangle accent
                var pointer = Path()
                pointer.move(to: CGPoint(x: cx, y: cy - r * 0.62))
                pointer.addLine(to: CGPoint(x: cx + dx * 0.62, y: cy + dy * 0.35))
                pointer.addLine(to: CGPoint(x: cx, y: cy + r * 0.12))
                pointer.closeSubpath()
                ctx.fill(pointer, with: .color(.white))
            }
        }
    }

    /// Windsurf: Deep sea midnight squircle + triple luminous teal wave-sail ribbons
    private var windsurfBadge: some View {
        squircle(
            gradient: [Color(red: 0.05, green: 0.16, blue: 0.20), Color(red: 0.02, green: 0.08, blue: 0.12)],
            borderOpacity: 0.22
        ) {
            Canvas { ctx, size in
                let w = size.width
                let h = size.height
                let strokeStyle = StrokeStyle(lineWidth: 2.3, lineCap: .round, lineJoin: .round)
                let grad = Gradient(colors: [
                    Color(red: 0.06, green: 0.78, blue: 0.68),
                    Color(red: 0.38, green: 0.96, blue: 0.84)
                ])
                let shading = GraphicsContext.Shading.linearGradient(
                    grad,
                    startPoint: CGPoint(x: w * 0.15, y: h * 0.8),
                    endPoint: CGPoint(x: w * 0.85, y: h * 0.2)
                )

                for offset in [-0.18, 0.0, 0.18] {
                    let dy = h * offset
                    var wave = Path()
                    wave.move(to: CGPoint(x: w * 0.19, y: h * 0.56 + dy))
                    wave.addCurve(
                        to: CGPoint(x: w * 0.81, y: h * 0.44 + dy),
                        control1: CGPoint(x: w * 0.42, y: h * 0.26 + dy),
                        control2: CGPoint(x: w * 0.58, y: h * 0.74 + dy)
                    )
                    ctx.stroke(wave, with: shading, style: strokeStyle)
                }
            }
        }
    }

    /// DeepSeek fallback: Royal blue squircle + stylized wave-whale emblem
    private var deepseekBadge: some View {
        squircle(
            gradient: [Color(red: 0.30, green: 0.44, blue: 0.99), Color(red: 0.17, green: 0.29, blue: 0.84)],
            borderOpacity: 0.22
        ) {
            Canvas { ctx, size in
                let w = size.width
                let h = size.height
                var whale = Path()
                whale.move(to: CGPoint(x: w * 0.20, y: h * 0.58))
                whale.addQuadCurve(to: CGPoint(x: w * 0.56, y: h * 0.30), control: CGPoint(x: w * 0.28, y: h * 0.26))
                whale.addQuadCurve(to: CGPoint(x: w * 0.82, y: h * 0.56), control: CGPoint(x: w * 0.78, y: h * 0.32))
                whale.addQuadCurve(to: CGPoint(x: w * 0.46, y: h * 0.74), control: CGPoint(x: w * 0.74, y: h * 0.76))
                whale.addQuadCurve(to: CGPoint(x: w * 0.20, y: h * 0.58), control: CGPoint(x: w * 0.26, y: h * 0.72))
                whale.closeSubpath()
                ctx.fill(whale, with: .color(.white.opacity(0.95)))

                let eye = CGRect(x: w * 0.58, y: h * 0.46, width: 2.2, height: 2.2)
                ctx.fill(Path(ellipseIn: eye), with: .color(Color(red: 0.17, green: 0.29, blue: 0.84)))
            }
        }
    }

    /// Antigravity fallback: Light platinum squircle + Google multicolor floating prism A
    private var antigravityBadge: some View {
        squircle(
            gradient: [Color(white: 0.95), Color(white: 0.84)],
            borderOpacity: 0.30
        ) {
            Canvas { ctx, size in
                let w = size.width
                let h = size.height
                var arch = Path()
                arch.move(to: CGPoint(x: w * 0.24, y: h * 0.76))
                arch.addCurve(
                    to: CGPoint(x: w * 0.50, y: h * 0.22),
                    control1: CGPoint(x: w * 0.33, y: h * 0.52),
                    control2: CGPoint(x: w * 0.40, y: h * 0.22)
                )
                arch.addCurve(
                    to: CGPoint(x: w * 0.76, y: h * 0.76),
                    control1: CGPoint(x: w * 0.60, y: h * 0.22),
                    control2: CGPoint(x: w * 0.67, y: h * 0.52)
                )
                let grad = Gradient(colors: [
                    Color(red: 0.26, green: 0.52, blue: 0.96),
                    Color(red: 0.20, green: 0.66, blue: 0.33),
                    Color(red: 0.98, green: 0.74, blue: 0.02),
                    Color(red: 0.92, green: 0.26, blue: 0.21)
                ])
                ctx.stroke(
                    arch,
                    with: .linearGradient(grad, startPoint: CGPoint(x: w * 0.2, y: h * 0.75), endPoint: CGPoint(x: w * 0.8, y: h * 0.25)),
                    style: StrokeStyle(lineWidth: 3.0, lineCap: .round)
                )
            }
        }
    }

    /// WorkBuddy fallback: Mint-teal squircle + geometric W or terminal glyph
    private func workbuddyBadge(isCli: Bool) -> some View {
        squircle(
            gradient: [Color(red: 0.14, green: 0.76, blue: 0.54), Color(red: 0.08, green: 0.50, blue: 0.42)],
            borderOpacity: 0.22
        ) {
            if isCli {
                Text(">_")
                    .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
            } else {
                Canvas { ctx, size in
                    let w = size.width
                    let h = size.height
                    var mark = Path()
                    mark.move(to: CGPoint(x: w * 0.20, y: h * 0.30))
                    mark.addLine(to: CGPoint(x: w * 0.35, y: h * 0.72))
                    mark.addLine(to: CGPoint(x: w * 0.50, y: h * 0.42))
                    mark.addLine(to: CGPoint(x: w * 0.65, y: h * 0.72))
                    mark.addLine(to: CGPoint(x: w * 0.80, y: h * 0.30))
                    ctx.stroke(
                        mark,
                        with: .color(.white.opacity(0.95)),
                        style: StrokeStyle(lineWidth: 2.3, lineCap: .round, lineJoin: .round)
                    )
                }
            }
        }
    }

    /// Manual preview badge: MagSafe dark aluminum squircle with glowing emerald LED dot
    private var manualPreviewBadge: some View {
        squircle(
            gradient: [Color(white: 0.18), Color(white: 0.08)],
            borderOpacity: 0.24
        ) {
            ZStack {
                Circle()
                    .fill(Color(red: 0.16, green: 0.89, blue: 0.36))
                    .frame(width: 14, height: 14)
                    .blur(radius: 4)
                    .opacity(0.65)
                Circle()
                    .fill(Color(red: 0.16, green: 0.89, blue: 0.36))
                    .frame(width: 8, height: 8)
            }
        }
    }

    /// Generic local HTTP / custom agent badge
    private var genericWebhookBadge: some View {
        squircle(
            gradient: [Color(red: 0.38, green: 0.44, blue: 0.56), Color(red: 0.22, green: 0.26, blue: 0.35)],
            borderOpacity: 0.20
        ) {
            Image(systemName: "network")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.94))
        }
    }

    private func squircle<Content: View>(
        gradient: [Color],
        borderOpacity: Double,
        @ViewBuilder content: () -> Content
    ) -> some View {
        RoundedRectangle(cornerRadius: 6.5, style: .continuous)
            .fill(LinearGradient(colors: gradient, startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay(content())
            .overlay(
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .strokeBorder(Color.white.opacity(borderOpacity), lineWidth: 0.75)
            )
    }
}
