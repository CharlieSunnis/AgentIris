import AppKit
import Combine
import CryptoKit
import Darwin
import Foundation
import IOKit.ps

enum MagSafeColor: String, Codable {
    case system
    case off
    case green
    case orange
}

final class MagSafeDriver: ObservableObject {
    @Published private(set) var hardwareActive: Bool = false
    @Published private(set) var lidClosed: Bool = false
    @Published private(set) var onACPower: Bool = true
    @Published private(set) var hasPrivilege: Bool = false
    /// Published on a dedicated Combine subject so high-frequency LED pattern beats never trigger
    /// `MagSafeDriver.objectWillChange` across settings/hero views that only care about power/privilege state.
    let liveLedColorPublisher = CurrentValueSubject<MagSafeColor, Never>(.system)
    private(set) var liveLedColor: MagSafeColor = .system {
        didSet {
            if oldValue != liveLedColor {
                liveLedColorPublisher.send(liveLedColor)
            }
        }
    }
    @Published private(set) var hardwareError: String?

    @Published var lidOnly: Bool {
        didSet {
            UserDefaults.standard.set(lidOnly, forKey: "lidOnly")
            restartPatternLoop()
        }
    }

    @Published var preventClamshellSleep: Bool {
        didSet {
            UserDefaults.standard.set(preventClamshellSleep, forKey: "preventClamshellSleep")
            if hardwareActive {
                if shouldKeepAwake { enableNoSleep() } else { disableNoSleep() }
            }
        }
    }

    private var shouldKeepAwake: Bool {
        hardwareActive && preventClamshellSleep && noSleepForTask && onACPower
    }

    private var currentState: AgentLightState = .idle
    private var forcePreview: Bool = false
    private var ledMutedForQuiet: Bool = false
    private var editorOverridePattern: [(MagSafeColor, Double)]?
    private var activePatterns: [AgentLightState: [(MagSafeColor, Double)]] = MagSafeDriver.defaultPatterns
    private var lastHwColor: MagSafeColor?
    private var stepIndex: Int = 0
    private var loopGeneration: Int = 0
    private var caffeinateProc: Process?
    private var pollTimer: Timer?
    private var noSleepForTask: Bool = false
    private var lastObservedSleepDisabled: Bool = false
    private var cachedPrivilege: Bool = false
    private var privilegeCheckTick: Int = 0
    private var wakeObserver: NSObjectProtocol?
    private var powerRunLoopSource: CFRunLoopSource?
    private var didShutdown: Bool = false
    private let hwQueue = DispatchQueue(label: "com.agentiris.magsafe", qos: .userInitiated)
    /// Dedicated queue for interactive `osascript` admin prompts so they never block `hwQueue` or `shutdownSync()`.
    private let authQueue = DispatchQueue(label: "com.agentiris.auth", qos: .userInitiated)
    private let authProcLock = NSLock()
    private var activeAuthProc: Process?

    var onLidOpen: (() -> Void)?
    var onUnpluggedToBattery: (() -> Void)?

    // Generous dwell times (>=350ms) strictly chained AFTER each SMC write completes.
    // All active patterns avoid macOS native solid charging LEDs and pure-amber fault blinks.
    static let defaultPatterns: [AgentLightState: [(MagSafeColor, Double)]] = [
        .idle: [(.system, 1.5)],
        .working: [
            (.green, 0.42),
            (.off, 0.38),
            (.green, 0.42),
            (.off, 1.80)
        ],
        .waiting: [
            (.green, 0.38),
            (.off, 0.35),
            (.green, 0.38),
            (.off, 0.35),
            (.green, 0.38),
            (.off, 1.40)
        ],
        .done: [
            (.green, 1.10),
            (.orange, 1.10)
        ],
        .error: [
            (.orange, 0.45),
            (.green, 0.45)
        ],
        // Asymmetric orange-then-green pulse with long pause: distinct from native
        // pure-amber charger fault blink and all other active patterns.
        .stalled: [
            (.orange, 0.45),
            (.off, 0.38),
            (.green, 0.45),
            (.off, 1.80)
        ]
    ]

    init() {
        let defaults = UserDefaults.standard
        self.lidOnly = defaults.object(forKey: "lidOnly") as? Bool ?? true
        self.preventClamshellSleep = defaults.object(forKey: "preventClamshellSleep") as? Bool ?? true
        self.activePatterns = PatternStore.shared.driverPatternMap()
        self.onACPower = Self.readOnACPowerSync()

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self, self.hardwareActive else { return }
            self.onACPower = Self.readOnACPowerSync()
            self.lastHwColor = nil
            if self.shouldKeepAwake {
                self.enableNoSleep()
            } else {
                self.disableNoSleep()
            }
            self.restartPatternLoop()
        }

        installPowerSourceObserver()
        refreshPrivilegeAndSleepStatus()
    }

    deinit {
        if let obs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        removePowerSourceObserver()
    }

    private func installPowerSourceObserver() {
        let context = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        if let src = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            let driver = Unmanaged<MagSafeDriver>.fromOpaque(ctx).takeUnretainedValue()
            driver.handlePowerSourceChange()
        }, context)?.takeRetainedValue() {
            powerRunLoopSource = src
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        }
    }

    private func removePowerSourceObserver() {
        if let src = powerRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
            powerRunLoopSource = nil
        }
    }

    private func handlePowerSourceChange() {
        let ac = Self.readOnACPowerSync()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let wasOnAC = self.onACPower
            if ac != wasOnAC {
                self.onACPower = ac
                if !ac {
                    // Safety safeguard: immediately restore normal macOS sleep when unplugged
                    // so closing the lid and putting the MacBook into a bag never overheats it.
                    self.disableNoSleep()
                    if self.noSleepForTask && self.preventClamshellSleep {
                        self.onUnpluggedToBattery?()
                    }
                    NSLog("[AgentIris] switched to battery power — immediately restored SleepDisabled=0")
                } else if self.shouldKeepAwake {
                    self.enableNoSleep()
                    NSLog("[AgentIris] reconnected AC power while task active — re-enabled clamshell no-sleep")
                }
            }
        }
    }

    private static func readOnACPowerSync() -> Bool {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            // Fail-closed: never enable clamshell disablesleep when AC power cannot be verified.
            return false
        }
        if let sourceType = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() as String? {
            return sourceType == kIOPMACPowerKey
        }
        // Desktop Macs (Mac mini / Mac Studio / Mac Pro) expose an empty power-sources list (no internal battery).
        if let list = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef], list.isEmpty {
            return true
        }
        return false
    }

    static let privilegedHelperPath = "/Library/PrivilegedHelperTools/com.agentiris.magsafe_led"

    var isRunningFromDiskImage: Bool {
        Bundle.main.bundlePath.hasPrefix("/Volumes/")
    }

    var helperPath: String {
        Self.privilegedHelperPath
    }

    private var bundledHelperPath: String {
        if let resPath = Bundle.main.resourcePath {
            let bundled = (resPath as NSString).appendingPathComponent("magsafe_led")
            if FileManager.default.isExecutableFile(atPath: bundled) {
                return bundled
            }
        }
        return "/Applications/AgentIris.app/Contents/Resources/magsafe_led"
    }

    /// Verifies that the installed privileged helper and its ancestor directories are
    /// root-owned, non-symlinked, and not writable by unprivileged users.
    private func isPrivilegedHelperSecure() -> Bool {
        func statEntry(_ path: String) -> stat? {
            var st = stat()
            guard lstat(path, &st) == 0 else { return nil }
            return st
        }
        guard let rootSt = statEntry("/"),
              (rootSt.st_mode & S_IFMT) == S_IFDIR,
              rootSt.st_uid == 0,
              (rootSt.st_mode & S_IWOTH) == 0 else {
            return false
        }
        guard let libSt = statEntry("/Library"),
              (libSt.st_mode & S_IFMT) == S_IFDIR,
              libSt.st_uid == 0,
              (libSt.st_mode & S_IWOTH) == 0,
              ((libSt.st_mode & S_IWGRP) == 0 || (libSt.st_mode & S_ISVTX) != 0) else {
            return false
        }
        guard let dirSt = statEntry("/Library/PrivilegedHelperTools"),
              (dirSt.st_mode & S_IFMT) == S_IFDIR,
              dirSt.st_uid == 0,
              (dirSt.st_mode & (S_IWGRP | S_IWOTH)) == 0 else {
            return false
        }
        guard let binSt = statEntry(Self.privilegedHelperPath),
              (binSt.st_mode & S_IFMT) == S_IFREG,
              binSt.st_uid == 0,
              (binSt.st_mode & (S_IWGRP | S_IWOTH)) == 0,
              (binSt.st_mode & S_IXUSR) != 0 else {
            return false
        }
        return true
    }

    private static func shellSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func sha256Hex(ofFile path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path), !data.isEmpty else {
            return nil
        }
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func refreshPrivilegeAndSleepStatus() {
        hwQueue.async { [weak self] in
            autoreleasepool {
                guard let self = self else { return }
                let priv = self.checkPrivilegeSync()
                self.cachedPrivilege = priv
                let closed = self.readLidClosedSync()
                DispatchQueue.main.async {
                    if self.hasPrivilege != priv { self.hasPrivilege = priv }
                    if self.lidClosed != closed { self.lidClosed = closed }
                }
            }
        }
    }

    func promptPrivilegeIfNeeded(completion: @escaping (Bool, String) -> Void) {
        guard !isRunningFromDiskImage else { return }
        hwQueue.async { [weak self] in
            autoreleasepool {
                guard let self = self else { return }
                let priv = self.checkPrivilegeSync()
                self.cachedPrivilege = priv
                DispatchQueue.main.async {
                    self.hasPrivilege = priv
                    if !priv {
                        self.setupPrivilege(completion: completion)
                    }
                }
            }
        }
    }

    func setupPrivilege(completion: @escaping (Bool, String) -> Void) {
        if isRunningFromDiskImage {
            completion(false, L10n.tr("请先将 AgentIris 拖入「应用程序」文件夹再授权", "Move AgentIris to Applications before authorizing"))
            return
        }

        let user = NSUserName()
        guard !user.isEmpty,
              user.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil else {
            completion(false, L10n.tr("当前用户名不支持自动写入 sudoers", "Unsupported username for sudoers authorization"))
            return
        }

        let srcBin = bundledHelperPath
        guard FileManager.default.isExecutableFile(atPath: srcBin),
              let helperDigest = Self.sha256Hex(ofFile: srcBin) else {
            completion(false, L10n.tr("未找到内置硬件驱动组件，请重新安装 AgentIris", "Bundled hardware helper not found. Please reinstall AgentIris."))
            return
        }

        // Pin both the root-owned helper path and its SHA-256 digest with an explicit
        // argument allowlist (no arbitrary flags or raw hex writes).
        let allowedArgs = ["read", "system", "off", "green", "orange", "slow", "fast"]
        let helperEntries = allowedArgs.map { arg in
            "sha256:\(helperDigest) \(Self.privilegedHelperPath) \(arg)"
        }.joined(separator: ", ")
        let rule = "\(user) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1, \(helperEntries)"

        // Encode the rule as base64, copy the bundled helper into an exclusive root-owned
        // 0700 mktemp directory, verify its SHA-256 there before installing root:wheel 0755,
        // and validate sudoers with visudo -cf before atomic move into /etc/sudoers.d/.
        let encoded = Data((rule + "\n").utf8).base64EncodedString()
        let quotedSrc = Self.shellSingleQuote(srcBin)
        let stagedHelper = "/Library/PrivilegedHelperTools/.com.agentiris.magsafe_led.new"
        let shellCmd = """
umask 077 && d=$(/usr/bin/mktemp -d /private/tmp/agentiris-sudoers.XXXXXX) || exit 1; \
trap '/bin/rm -rf "$d" \(stagedHelper)' EXIT; \
[ ! -L /Library ] && [ ! -L /Library/PrivilegedHelperTools ] || exit 1; \
[ -d /Library/PrivilegedHelperTools ] || /usr/bin/install -d -o root -g wheel -m 1755 /Library/PrivilegedHelperTools || exit 1; \
/bin/cp -f \(quotedSrc) "$d/helper" && \
actual=$(/usr/bin/shasum -a 256 "$d/helper" | /usr/bin/awk '{print $1}') && \
[ "$actual" = '\(helperDigest)' ] && \
/usr/bin/install -o root -g wheel -m 0755 "$d/helper" \(stagedHelper) && \
/bin/mv -f \(stagedHelper) \(Self.privilegedHelperPath) && \
f="$d/agentiris"; \
printf '%s' '\(encoded)' | /usr/bin/base64 -D > "$f" && \
/usr/sbin/chown root:wheel "$f" && \
/bin/chmod 0440 "$f" && \
/usr/sbin/visudo -cf "$f" && \
/bin/mv -f "$f" /etc/sudoers.d/agentiris
"""
        let escapedShell = shellCmd
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escapedShell)\" with administrator privileges"

        authQueue.async { [weak self] in
            autoreleasepool {
                guard let self = self else { return }
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                proc.arguments = ["-e", script]
                proc.standardOutput = FileHandle.nullDevice
                let errPipe = Pipe()
                proc.standardError = errPipe
                let errHandle = errPipe.fileHandleForReading

                self.authProcLock.lock()
                self.activeAuthProc = proc
                self.authProcLock.unlock()

                defer {
                    self.authProcLock.lock()
                    if self.activeAuthProc === proc { self.activeAuthProc = nil }
                    self.authProcLock.unlock()
                }

                do {
                    try proc.run()
                    // Drain stderr before waiting so a chatty subprocess can never deadlock on a full pipe.
                    let errData = errHandle.readDataToEndOfFile()
                    proc.waitUntilExit()
                    try? errHandle.close()

                    if proc.terminationStatus == 0 {
                        let verified = self.checkPrivilegeSync()
                        self.hwQueue.async { [weak self] in
                            self?.cachedPrivilege = verified
                        }
                        DispatchQueue.main.async {
                            self.hasPrivilege = verified
                            if verified {
                                self.hardwareError = nil
                                if self.shouldKeepAwake {
                                    self.enableNoSleep()
                                }
                                if self.hardwareActive {
                                    self.lastHwColor = nil
                                    self.restartPatternLoop()
                                }
                                completion(true, L10n.tr("权限已授予并生效", "Permission granted and active"))
                            } else {
                                completion(false, L10n.tr("权限校验未通过，请重试", "Permission verification failed. Please retry."))
                            }
                        }
                    } else {
                        let errStr = String(data: errData, encoding: .utf8) ?? ""
                        let cancelled = errStr.contains("-128") || errStr.lowercased().contains("canceled")
                        DispatchQueue.main.async {
                            completion(false, cancelled
                                ? L10n.tr("已取消授权", "Authorization canceled")
                                : L10n.tr("授权未完成", "Authorization incomplete"))
                        }
                    }
                } catch {
                    try? errHandle.close()
                    DispatchQueue.main.async {
                        completion(false, L10n.tr("授权调用失败", "Failed to request authorization"))
                    }
                }
            }
        }
    }

    func reloadPatterns(_ next: [AgentLightState: [(MagSafeColor, Double)]]) {
        activePatterns = next
        if hardwareActive && currentState != .idle && editorOverridePattern == nil {
            restartPatternLoop()
        }
    }

    /// Drives the physical MagSafe LED with an in-progress custom pattern from the editor
    /// without mutating AgentStateEngine or clamshell sleep settings.
    func setEditorHardwarePreview(_ steps: [(MagSafeColor, Double)]?) {
        if let steps, !steps.isEmpty {
            editorOverridePattern = steps
            lastHwColor = nil
            restartPatternLoop()
        } else if editorOverridePattern != nil {
            editorOverridePattern = nil
            lastHwColor = nil
            if hardwareActive {
                restartPatternLoop()
            } else {
                loopGeneration += 1
                liveLedColor = .system
                hwQueue.async { [weak self] in
                    autoreleasepool {
                        self?.writeLedSync(.system)
                    }
                }
            }
        }
    }

    func setLedMutedForQuiet(_ muted: Bool) {
        guard ledMutedForQuiet != muted else { return }
        ledMutedForQuiet = muted
        if hardwareActive && editorOverridePattern == nil {
            lastHwColor = nil
            restartPatternLoop()
        }
    }

    func updateState(_ state: AgentLightState, forcePreview: Bool) {
        guard state != currentState || forcePreview != self.forcePreview else { return }
        self.currentState = state
        self.forcePreview = forcePreview
        self.stepIndex = 0
        if forcePreview && state != .idle && !hardwareActive {
            start()
        } else if hardwareActive {
            restartPatternLoop()
        }
    }

    /// Clamshell no-sleep follows real agent activity AND requires AC power (never holds awake on battery).
    func setNoSleepForActiveTask(_ active: Bool) {
        noSleepForTask = active
        guard hardwareActive else { return }
        if shouldKeepAwake { enableNoSleep() } else { disableNoSleep() }
    }

    /// Recovery path for a previous crash / SIGKILL that left disablesleep=1 behind.
    func recoverStaleNoSleep() {
        noSleepForTask = false
        disableNoSleep(force: true)
    }

    /// Called shortly after launch: if there is no active agent task and the
    /// system still reports SleepDisabled=1, force it back to 0. This covers a
    /// SIGKILL between UserDefaults write and disk flush.
    func armStartupNoSleepFallback() {
        guard !noSleepForTask else { return }
        hwQueue.async { [weak self] in
            autoreleasepool {
                guard let self else { return }
                let priv = self.checkPrivilegeSync()
                self.cachedPrivilege = priv
                guard priv else { return }
                if self.readActualSleepDisabledSync() {
                    if self.runSudoSync(["/usr/bin/pmset", "-a", "disablesleep", "0"]) {
                        self.lastObservedSleepDisabled = false
                    }
                    NSLog("[AgentIris] cleared stale SleepDisabled on startup fallback")
                }
            }
        }
    }

    /// Explicitly removes the NOPASSWD sudoers rule and installed root helper (called from the menu bar).
    func removePrivilege(completion: @escaping (Bool, String) -> Void) {
        let script = "do shell script \"/bin/rm -f /etc/sudoers.d/agentiris \(Self.privilegedHelperPath)\" with administrator privileges"
        authQueue.async { [weak self] in
            autoreleasepool {
                guard let self else { return }
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                p.arguments = ["-e", script]
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice

                self.authProcLock.lock()
                self.activeAuthProc = p
                self.authProcLock.unlock()

                defer {
                    self.authProcLock.lock()
                    if self.activeAuthProc === p { self.activeAuthProc = nil }
                    self.authProcLock.unlock()
                }

                do {
                    try p.run()
                    p.waitUntilExit()
                    let ok = p.terminationStatus == 0
                    let stillPriv = self.checkPrivilegeSync()
                    self.hwQueue.async { [weak self] in
                        self?.cachedPrivilege = stillPriv
                    }
                    DispatchQueue.main.async {
                        self.hasPrivilege = stillPriv
                        completion(ok, ok
                            ? L10n.tr("系统授权已清除", "System permission revoked")
                            : L10n.tr("清除未完成", "Revocation canceled"))
                    }
                } catch {
                    DispatchQueue.main.async { completion(false, L10n.tr("清除失败", "Failed to revoke permission")) }
                }
            }
        }
    }

    func start() {
        didShutdown = false
        hardwareActive = true
        lastHwColor = nil

        // Never disable sleep just because the app was opened, and never while on battery.
        onACPower = Self.readOnACPowerSync()
        if shouldKeepAwake {
            enableNoSleep()
        } else {
            disableNoSleep()
        }
        startPolling()
        restartPatternLoop()
    }

    func stop() {
        hardwareActive = false
        forcePreview = false
        editorOverridePattern = nil
        loopGeneration += 1
        pollTimer?.invalidate()
        pollTimer = nil
        hardwareError = nil
        liveLedColor = .system
        lastHwColor = nil
        disableNoSleep()
        hwQueue.async { [weak self] in
            autoreleasepool {
                self?.writeLedSync(.system)
            }
        }
    }

    /// Idempotent blocking cleanup called on quit / SIGTERM / SIGINT
    func shutdownSync() {
        guard !didShutdown else { return }
        didShutdown = true
        hardwareActive = false
        forcePreview = false
        editorOverridePattern = nil
        loopGeneration += 1
        pollTimer?.invalidate()
        pollTimer = nil
        removePowerSourceObserver()

        // Cancel any open interactive osascript prompt so shutdown never lingers.
        authProcLock.lock()
        let pendingAuth = activeAuthProc
        authProcLock.unlock()
        if let pendingAuth, pendingAuth.isRunning {
            pendingAuth.terminate()
        }

        hwQueue.sync {
            autoreleasepool {
                self.stopCaffeinateOnQueue()
                if self.cachedPrivilege && self.lastObservedSleepDisabled {
                    self.runSudoSync(["/usr/bin/pmset", "-a", "disablesleep", "0"])
                    self.lastObservedSleepDisabled = false
                }
                if self.cachedPrivilege {
                    self.writeLedSync(.system)
                }
            }
        }
    }

    private func enableNoSleep() {
        hwQueue.async { [weak self] in
            autoreleasepool {
                guard let self = self else { return }
                if self.cachedPrivilege {
                    if self.runSudoSync(["/usr/bin/pmset", "-a", "disablesleep", "1"]) {
                        self.lastObservedSleepDisabled = true
                    }
                }
                self.startCaffeinateOnQueueIfNeeded()
            }
        }
    }

    private func disableNoSleep(force: Bool = false) {
        hwQueue.async { [weak self] in
            autoreleasepool {
                guard let self = self else { return }
                self.stopCaffeinateOnQueue()
                if self.cachedPrivilege && (self.lastObservedSleepDisabled || force) {
                    if self.runSudoSync(["/usr/bin/pmset", "-a", "disablesleep", "0"]) {
                        self.lastObservedSleepDisabled = false
                    }
                } else {
                    self.lastObservedSleepDisabled = false
                }
            }
        }
    }

    private func startCaffeinateOnQueueIfNeeded() {
        if let existing = caffeinateProc, existing.isRunning { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        // -w binds caffeinate lifetime to our PID: even kill -9 will never leave an orphan caffeinate!
        p.arguments = ["-s", "-w", "\(ProcessInfo.processInfo.processIdentifier)"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        caffeinateProc = p
    }

    private func stopCaffeinateOnQueue() {
        if let p = caffeinateProc {
            if p.isRunning { p.terminate() }
            caffeinateProc = nil
        }
    }

    private func startPolling() {
        guard pollTimer == nil else { return }
        let t = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            let acNow = Self.readOnACPowerSync()
            if acNow != self.onACPower {
                self.onACPower = acNow
                if !acNow {
                    self.disableNoSleep()
                } else if self.shouldKeepAwake {
                    self.enableNoSleep()
                }
            }
            let wantsNoSleep = self.shouldKeepAwake
            self.hwQueue.async { [weak self] in
                autoreleasepool {
                    guard let self = self else { return }
                    let closed = self.readLidClosedSync()
                    self.privilegeCheckTick += 1
                    // Once authorized, avoid spawning `sudo -n magsafe_led read` on a timer (actual LED writes validate privilege).
                    if !self.cachedPrivilege && self.privilegeCheckTick % 8 == 1 {
                        self.cachedPrivilege = self.checkPrivilegeSync()
                    }
                    let priv = self.cachedPrivilege

                    // Self-heal pmset only when keeping awake or recovering an observed disablesleep=1.
                    // Idle startup recovery is already handled once by `armStartupNoSleepFallback()`.
                    if priv && (wantsNoSleep || self.lastObservedSleepDisabled) {
                        let sleepDis = self.readActualSleepDisabledSync()
                        if wantsNoSleep && !sleepDis {
                            if self.runSudoSync(["/usr/bin/pmset", "-a", "disablesleep", "1"]) {
                                self.lastObservedSleepDisabled = true
                            }
                            self.startCaffeinateOnQueueIfNeeded()
                        } else if !wantsNoSleep && sleepDis {
                            self.stopCaffeinateOnQueue()
                            if self.runSudoSync(["/usr/bin/pmset", "-a", "disablesleep", "0"]) {
                                self.lastObservedSleepDisabled = false
                            }
                        } else {
                            self.lastObservedSleepDisabled = sleepDis
                            if wantsNoSleep {
                                self.startCaffeinateOnQueueIfNeeded()
                            }
                        }
                    }

                    DispatchQueue.main.async {
                        if priv != self.hasPrivilege {
                            self.hasPrivilege = priv
                        }
                        if closed != self.lidClosed {
                            self.lidClosed = closed
                            if !closed {
                                self.onLidOpen?()
                            }
                            self.lastHwColor = nil
                            self.restartPatternLoop()
                        }
                    }
                }
            }
        }
        t.tolerance = 0.8
        pollTimer = t
    }

    private func restartPatternLoop() {
        loopGeneration += 1
        let gen = loopGeneration
        stepIndex = 0
        guard hardwareActive || editorOverridePattern != nil else {
            liveLedColor = .system
            return
        }
        runNextStep(generation: gen)
    }

    private func runNextStep(generation gen: Int) {
        let isEditorPreview = (editorOverridePattern != nil)
        guard hardwareActive || isEditorPreview, gen == loopGeneration else { return }

        if !isEditorPreview && currentState == .idle {
            let needWrite = (lastHwColor != .system)
            lastHwColor = .system
            if needWrite {
                hwQueue.async { [weak self] in
                    autoreleasepool {
                        self?.writeLedSync(.system)
                    }
                }
            }
            if liveLedColor != .system {
                liveLedColor = .system
            }
            // Stay completely asleep while idle; updateState() restarts the loop when activity begins.
            return
        }

        let pattern = editorOverridePattern ?? activePatterns[currentState] ?? Self.defaultPatterns[currentState] ?? [(.system, 1.0)]
        let (color, delay) = pattern[stepIndex % pattern.count]
        stepIndex = (stepIndex + 1) % pattern.count

        let physicalShouldYield = !isEditorPreview && (ledMutedForQuiet || (lidOnly && !lidClosed && !forcePreview))
        let needSystemReset = physicalShouldYield && (lastHwColor != .system)
        if physicalShouldYield {
            lastHwColor = .system
        } else {
            lastHwColor = color
        }

        hwQueue.async { [weak self] in
            autoreleasepool {
                guard let self = self else { return }
                if physicalShouldYield {
                    if needSystemReset {
                        self.writeLedSync(.system)
                    }
                } else {
                    self.writeLedSync(color)
                }

                DispatchQueue.main.async { [weak self] in
                    guard let self = self, gen == self.loopGeneration else { return }
                    // UI orb reflects active Agent pattern even while open-lid yields physical MagSafe to macOS
                    self.liveLedColor = color
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        self?.runNextStep(generation: gen)
                    }
                }
            }
        }
    }

    private func checkPrivilegeSync() -> Bool {
        guard !isRunningFromDiskImage, isPrivilegedHelperSecure() else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        p.arguments = ["-n", Self.privilegedHelperPath, "read"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus == 0
        } catch {
            return false
        }
    }

    private func readActualSleepDisabledSync() -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = ["-g"]
        let pipe = Pipe()
        let handle = pipe.fileHandleForReading
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            let data = handle.readDataToEndOfFile()
            p.waitUntilExit()
            try? handle.close()
            let out = String(data: data, encoding: .utf8) ?? ""
            return out.range(of: #"SleepDisabled\s+1\b"#, options: .regularExpression) != nil
        } catch {
            try? handle.close()
            return false
        }
    }

    /// Direct in-process IOKit lookup of `AppleClamshellState` (~0.02ms, zero subprocess spawn).
    private func readLidClosedSync() -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != IO_OBJECT_NULL else { return false }
        defer { IOObjectRelease(service) }
        guard let prop = IORegistryEntryCreateCFProperty(
            service,
            "AppleClamshellState" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() else {
            return false
        }
        return (prop as? Bool) == true
    }

    private func writeLedSync(_ color: MagSafeColor) {
        guard !isRunningFromDiskImage else { return }
        guard isPrivilegedHelperSecure() else {
            if color != .system {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if self.hardwareError == nil {
                        self.hardwareError = L10n.tr(
                            "指示灯写入失败：请检查系统授权与机型支持",
                            "LED write failed: check system permission and Mac model"
                        )
                    }
                }
            }
            return
        }
        let ok = runSudoSync([Self.privilegedHelperPath, color.rawValue])
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if ok {
                if self.hardwareError != nil { self.hardwareError = nil }
            } else if self.hardwareError == nil {
                self.hardwareError = L10n.tr(
                    "指示灯写入失败：请检查系统授权与机型支持",
                    "LED write failed: check system permission and Mac model"
                )
            }
        }
    }

    @discardableResult
    private func runSudoSync(_ args: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        p.arguments = ["-n"] + args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus == 0
        } catch {
            return false
        }
    }
}
