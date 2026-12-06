import AppKit
import Carbon
import Foundation

/// Pure-native macOS global hotkeys (Carbon RegisterEventHotKey — ZERO Accessibility permission needed!)
/// plus one-click `agentiris` CLI helper installation & `agentiris://` URL scheme routing.
final class ShortcutsAndCLIController: ObservableObject {
    enum HotkeyAction: UInt32 {
        case togglePopover = 1
        case resetLed = 2
        case toggleSnooze = 3
    }

    @Published var hotkeysEnabled: Bool {
        didSet {
            UserDefaults.standard.set(hotkeysEnabled, forKey: "agentiris.hotkeys.enabled")
            if hotkeysEnabled {
                registerHotkeys()
            } else {
                unregisterHotkeys()
            }
        }
    }

    @Published private(set) var cliInstalledPath: String?

    var onTogglePopover: (() -> Void)?
    var onResetLed: (() -> Void)?
    var onToggleSnooze: (() -> Void)?

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRefs: [EventHotKeyRef] = []
    private let signature: OSType = 0x41495253 // 'AIRS'

    init() {
        let d = UserDefaults.standard
        let stored = d.object(forKey: "agentiris.hotkeys.enabled") as? Bool ?? true
        self.hotkeysEnabled = stored
        self.cliInstalledPath = Self.detectInstalledCliPath()
        if stored {
            registerHotkeys()
        }
    }

    deinit {
        unregisterHotkeys()
    }

    func stop() {
        unregisterHotkeys()
    }

    func refreshCliStatus() {
        cliInstalledPath = Self.detectInstalledCliPath()
    }

    // MARK: - Carbon Global Hotkeys (No Accessibility Permission Needed)

    private func registerHotkeys() {
        unregisterHotkeys()

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let handler: EventHandlerUPP = { _, eventRef, userData in
            guard let userData, let eventRef else { return noErr }
            var hkId = EventHotKeyID()
            let status = GetEventParameter(
                eventRef,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hkId
            )
            guard status == noErr else { return noErr }
            let ctrl = Unmanaged<ShortcutsAndCLIController>.fromOpaque(userData).takeUnretainedValue()
            guard hkId.signature == ctrl.signature else { return noErr }
            DispatchQueue.main.async {
                ctrl.handleHotkey(id: hkId.id)
            }
            return noErr
        }

        let installStatus = InstallEventHandler(GetApplicationEventTarget(), handler, 1, &eventType, selfPtr, &eventHandlerRef)
        guard installStatus == noErr else {
            NSLog("[AgentIris] Failed to install Carbon hotkey handler: \(installStatus)")
            return
        }

        let mods = UInt32(optionKey | cmdKey)
        let bindings: [(UInt32, HotkeyAction)] = [
            (UInt32(kVK_ANSI_I), .togglePopover), // ⌥⌘I
            (UInt32(kVK_ANSI_R), .resetLed),      // ⌥⌘R
            (UInt32(kVK_ANSI_S), .toggleSnooze)   // ⌥⌘S
        ]

        for (keyCode, action) in bindings {
            var ref: EventHotKeyRef?
            let hkId = EventHotKeyID(signature: signature, id: action.rawValue)
            let st = RegisterEventHotKey(keyCode, mods, hkId, GetApplicationEventTarget(), 0, &ref)
            if st == noErr, let ref {
                hotKeyRefs.append(ref)
            }
        }
    }

    private func unregisterHotkeys() {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
    }

    private func handleHotkey(id: UInt32) {
        guard let action = HotkeyAction(rawValue: id) else { return }
        switch action {
        case .togglePopover:
            onTogglePopover?()
        case .resetLed:
            onResetLed?()
        case .toggleSnooze:
            onToggleSnooze?()
        }
    }

    // MARK: - Lightweight `agentiris` CLI Helper Installer

    private static var candidateCliPaths: [String] {
        let home = NSHomeDirectory()
        return [
            "/opt/homebrew/bin/agentiris",
            "/usr/local/bin/agentiris",
            "\(home)/.local/bin/agentiris"
        ]
    }

    static func detectInstalledCliPath() -> String? {
        let fm = FileManager.default
        for p in candidateCliPaths {
            if fm.isExecutableFile(atPath: p) {
                return p
            }
        }
        return nil
    }

    func installCliHelper() -> (Bool, String) {
        let fm = FileManager.default
        let home = NSHomeDirectory()

        // Prefer /opt/homebrew/bin or /usr/local/bin if writable without sudo, else ~/.local/bin
        let targetDir: String
        if fm.isWritableFile(atPath: "/opt/homebrew/bin") {
            targetDir = "/opt/homebrew/bin"
        } else if fm.isWritableFile(atPath: "/usr/local/bin") {
            targetDir = "/usr/local/bin"
        } else {
            targetDir = "\(home)/.local/bin"
            try? fm.createDirectory(atPath: targetDir, withIntermediateDirectories: true)
        }

        let targetPath = "\(targetDir)/agentiris"
        do {
            try Self.cliScriptSource.write(toFile: targetPath, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: targetPath)
            cliInstalledPath = targetPath
            let pathNote = (targetDir == "\(home)/.local/bin")
                ? L10n.tr("（确保 ~/.local/bin 在 PATH 中）", "(ensure ~/.local/bin is in PATH)")
                : ""
            return (true, L10n.tr("已安装命令行工具：\(targetPath)\(pathNote)", "Installed CLI at \(targetPath) \(pathNote)"))
        } catch {
            return (false, L10n.tr("安装 CLI 失败：\(error.localizedDescription)", "CLI install failed: \(error.localizedDescription)"))
        }
    }

    func uninstallCliHelper() -> (Bool, String) {
        guard let existing = Self.detectInstalledCliPath() else {
            cliInstalledPath = nil
            return (true, L10n.tr("未找到已安装的 CLI", "CLI not installed"))
        }
        do {
            try FileManager.default.removeItem(atPath: existing)
            cliInstalledPath = nil
            return (true, L10n.tr("已移除 \(existing)", "Removed \(existing)"))
        } catch {
            return (false, L10n.tr("移除失败：\(error.localizedDescription)", "Remove failed: \(error.localizedDescription)"))
        }
    }

    func copyShortcutURLSample() {
        let sample = "agentiris://snooze?min=30"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(sample, forType: .string)
    }

    private static let cliScriptSource = """
    #!/usr/bin/env bash
    # AgentIris CLI — control MagSafe 3 LED, Screen Ambient Glow, Snooze & Phone Push from terminal or scripts.
    set -euo pipefail
    BASE="http://127.0.0.1:4789"
    CMD="${1:-status}"

    urlencode() {
      python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$1" 2>/dev/null || printf '%s' "$1"
    }

    case "$CMD" in
      status)
        curl -fsS "$BASE/status"
        echo ""
        ;;
      working|waiting|done|error|stalled|idle)
        PROJ="${2:-$(basename "$PWD")}"
        DETAIL="${3:-}"
        Q="agent=cli&project=$(urlencode "$PROJ")"
        if [ -n "$DETAIL" ]; then Q="$Q&detail=$(urlencode "$DETAIL")"; fi
        curl -fsS -X POST "$BASE/state/$CMD?$Q" >/dev/null
        echo "AgentIris -> $CMD ($PROJ)"
        ;;
      reset)
        curl -fsS -X POST "$BASE/reset" >/dev/null
        echo "AgentIris -> reset"
        ;;
      snooze)
        ARG="${2:-30}"
        if [ "$ARG" = "off" ] || [ "$ARG" = "0" ]; then
          curl -fsS -X POST "$BASE/snooze?off=1" >/dev/null
          echo "AgentIris -> snooze cancelled"
        else
          curl -fsS -X POST "$BASE/snooze?min=$ARG" >/dev/null
          echo "AgentIris -> snoozed ${ARG}m"
        fi
        ;;
      open)
        open "agentiris://open"
        ;;
      run)
        shift || true
        if [ $# -eq 0 ]; then
          echo "Usage: agentiris run <command...>" >&2
          exit 2
        fi
        PROJ="$(basename "$PWD")"
        SID="cli-$$"
        ENC_PROJ="$(urlencode "$PROJ")"
        ENC_DETAIL="$(urlencode "$1")"
        curl -fsS -X POST "$BASE/state/working?agent=cli&session=$SID&project=$ENC_PROJ&detail=$ENC_DETAIL" >/dev/null 2>&1 || true
        # Background heartbeat every 45s so long-running builds/tests are never falsely marked stalled.
        (
          SLEEP_PID=""
          trap '[ -n "$SLEEP_PID" ] && kill "$SLEEP_PID" 2>/dev/null || true; exit 0' TERM INT EXIT
          while true; do
            sleep 45 &
            SLEEP_PID=$!
            wait "$SLEEP_PID" 2>/dev/null || exit 0
            curl -fsS -X POST "$BASE/state/working?agent=cli&session=$SID&project=$ENC_PROJ&detail=$ENC_DETAIL" >/dev/null 2>&1 || true
          done
        ) &
        HB_PID=$!
        FINISHED=0
        cleanup_hb() {
          kill "$HB_PID" 2>/dev/null || true
          wait "$HB_PID" 2>/dev/null || true
        }
        on_interrupt() {
          cleanup_hb
          if [ "$FINISHED" -eq 0 ]; then
            FINISHED=1
            curl -fsS --max-time 1 -X POST "$BASE/state/idle?agent=cli&session=$SID&project=$ENC_PROJ" >/dev/null 2>&1 || true
          fi
          exit 130
        }
        trap cleanup_hb EXIT
        trap on_interrupt INT TERM
        if "$@"; then
          FINISHED=1
          cleanup_hb
          curl -fsS -X POST "$BASE/state/done?agent=cli&session=$SID&project=$ENC_PROJ&detail=$ENC_DETAIL" >/dev/null 2>&1 || true
        else
          RC=$?
          FINISHED=1
          cleanup_hb
          curl -fsS -X POST "$BASE/state/error?agent=cli&session=$SID&project=$ENC_PROJ&detail=$ENC_DETAIL" >/dev/null 2>&1 || true
          exit "$RC"
        fi
        ;;
      -h|--help|help)
        cat <<'HELP'
    AgentIris CLI (localhost:4789)
      agentiris status                           Show live state JSON
      agentiris working|waiting|done|error|idle [project] [detail]
      agentiris run <command...>                 Wrap any shell command with live LED & push
      agentiris snooze [30|off]                  Snooze alerts for N minutes (or cancel)
      agentiris reset                            Clear all active sessions & reset LED
      agentiris open                             Open AgentIris menu bar panel
    HELP
        ;;
      *)
        echo "Unknown command: $CMD (try 'agentiris --help')" >&2
        exit 2
        ;;
    esac
    """
}
