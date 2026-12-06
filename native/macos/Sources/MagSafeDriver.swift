import AppKit
import Combine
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

    var isRunningFromDiskImage: Bool {
        Bundle.main.bundlePath.hasPrefix("/Volumes/")
    }

    var helperPath: String {
        if let resPath = Bundle.main.resourcePath {
            let bundled = (resPath as NSString).appendingPathComponent("magsafe_led")
            if FileManager.default.isExecutableFile(atPath: bundled) {
                return bundled
            }
        }
        return "/Applications/AgentIris.app/Contents/Resources/magsafe_led"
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
        let escapedBin = helperPath.replacingOccurrences(of: " ", with: "\\ ")
        let rule = "\(user) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1, \(escapedBin)"

        // Encode the rule as base64 and stage it inside an exclusive root-owned 0700 mktemp
        // directory so no unprivileged process can pre-plant a /tmp symlink.
        let encoded = Data((rule + "\n").utf8).base64EncodedString()
        let shellCmd = "umask 077 && d=$(/usr/bin/mktemp -d /private/tmp/agentiris-sudoers.XXXXXX) || exit 1; trap '/bin/rm -rf \"$d\"' EXIT; f=\"$d/agentiris\"; printf '%s' '\(encoded)' | /usr/bin/base64 -D > \"$f\" && /usr/sbin/chown root:wheel \"$f\" && /bin/chmod 0440 \"$f\" && /usr/sbin/visudo -cf \"$f\" && /bin/mv -f \"$f\" /etc/sudoers.d/agentiris"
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
                    proc.waitUntilExit()
                    let errData = errHandle.readDataToEndOfFile()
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
        disableNoSleep()
    }

    /// Called shortly after launch: if there is no active agent task and the
    /// system still reports SleepDisabled=1, force it back to 0. This covers a
    /// SIGKILL between UserDefaults write and disk flush.
    func armStartupNoSleepFallback() {
        guard !noSleepForTask else { return }
        hwQueue.async { [weak self] in
            autoreleasepool {
                guard let self else { return }
                guard self.checkPrivilegeSync() else { return }
                if self.readActualSleepDisabledSync() {
                    self.runSudoSync(["/usr/bin/pmset", "-a", "disablesleep", "0"])
                    NSLog("[AgentIris] cleared stale SleepDisabled on startup fallback")
                }
            }
        }
    }

    /// Explicitly removes the NOPASSWD sudoers rule (called from the menu bar).
    func removePrivilege(completion: @escaping (Bool, String) -> Void) {
        let script = "do shell script \"rm -f /etc/sudoers.d/agentiris\" with administrator privileges"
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
                self.runSudoSync(["/usr/bin/pmset", "-a", "disablesleep", "0"])
                self.writeLedSync(.system)
            }
        }
    }

    private func enableNoSleep() {
        hwQueue.async { [weak self] in
            autoreleasepool {
                guard let self = self else { return }
                self.runSudoSync(["/usr/bin/pmset", "-a", "disablesleep", "1"])
                self.lastObservedSleepDisabled = true
                self.startCaffeinateOnQueueIfNeeded()
            }
        }
    }

    private func disableNoSleep() {
        hwQueue.async { [weak self] in
            autoreleasepool {
                guard let self = self else { return }
                self.stopCaffeinateOnQueue()
                self.runSudoSync(["/usr/bin/pmset", "-a", "disablesleep", "0"])
                self.lastObservedSleepDisabled = false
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

                    // Self-heal pmset only when active or every 15th tick (~60s) when idle to avoid spawning pmset frequently.
                    if priv && (wantsNoSleep || self.lastObservedSleepDisabled || self.privilegeCheckTick % 15 == 1) {
                        let sleepDis = self.readActualSleepDisabledSync()
                        if wantsNoSleep && !sleepDis {
                            self.runSudoSync(["/usr/bin/pmset", "-a", "disablesleep", "1"])
                            self.lastObservedSleepDisabled = true
                        } else if !wantsNoSleep && sleepDis {
                            self.stopCaffeinateOnQueue()
                            self.runSudoSync(["/usr/bin/pmset", "-a", "disablesleep", "0"])
                            self.lastObservedSleepDisabled = false
                        } else {
                            self.lastObservedSleepDisabled = sleepDis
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
        guard !isRunningFromDiskImage,
              FileManager.default.isExecutableFile(atPath: helperPath) else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        p.arguments = ["-n", helperPath, "read"]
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
        guard !isRunningFromDiskImage,
              FileManager.default.isExecutableFile(atPath: helperPath) else { return }
        let ok = runSudoSync([helperPath, color.rawValue])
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
