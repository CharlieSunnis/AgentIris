import AppKit
import CryptoKit
import Foundation
import UserNotifications

enum BannerAuthState: Equatable {
    case notDetermined
    case authorized
    case denied
}

/// Manages local desktop sensory alerts:
/// 1) Native macOS background banner notifications (UNUserNotificationCenter) — click to jump straight to the Agent + project window.
/// 2) Subtle Apple-native ambient sound cues (NSSound built-in glass/chime tones) — AirPods & headphones friendly.
/// Strictly respects Quiet Hours, Snooze, background-only gating, and unified state checkboxes.
final class DesktopAlertController: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    @Published var bannerEnabled: Bool {
        didSet {
            UserDefaults.standard.set(bannerEnabled, forKey: "agentiris.desktop.bannerEnabled")
            if !bannerEnabled {
                clearDeliveredBanners()
            }
        }
    }

    @Published var bannerOnlyWhenBackground: Bool {
        didSet { UserDefaults.standard.set(bannerOnlyWhenBackground, forKey: "agentiris.desktop.bannerOnlyBg") }
    }

    @Published var soundEnabled: Bool {
        didSet { UserDefaults.standard.set(soundEnabled, forKey: "agentiris.desktop.soundEnabled") }
    }

    @Published var soundOnlyWhenBackground: Bool {
        didSet { UserDefaults.standard.set(soundOnlyWhenBackground, forKey: "agentiris.desktop.soundOnlyBg") }
    }

    @Published var soundVolume: Double {
        didSet {
            let clamped = max(0.15, min(1.0, soundVolume))
            if abs(clamped - soundVolume) > 0.001 { soundVolume = clamped; return }
            UserDefaults.standard.set(clamped, forKey: "agentiris.desktop.soundVolume")
        }
    }

    @Published private(set) var bannerAuth: BannerAuthState = .notDetermined

    var soundVolumePercent: Int {
        Int(round(soundVolume * 100.0))
    }

    var onBannerClicked: ((String, String) -> Void)?
    var onToast: ((String) -> Void)?

    private var lastAlertBySession: [String: (state: AgentLightState, at: Date)] = [:]
    private let alertCooldown: TimeInterval = 12.0
    private var activeSound: NSSound?
    private lazy var luminousGlowWavData: Data = Self.synthesizeLuminousGlowTone()

    private var isBundledApp: Bool {
        Bundle.main.bundleURL.pathExtension.lowercased() == "app" && Bundle.main.bundleIdentifier != nil
    }

    override init() {
        let d = UserDefaults.standard
        self.bannerEnabled = d.bool(forKey: "agentiris.desktop.bannerEnabled")
        self.bannerOnlyWhenBackground = d.object(forKey: "agentiris.desktop.bannerOnlyBg") as? Bool ?? true
        self.soundEnabled = d.bool(forKey: "agentiris.desktop.soundEnabled")
        self.soundOnlyWhenBackground = d.object(forKey: "agentiris.desktop.soundOnlyBg") as? Bool ?? true
        let savedVol = d.object(forKey: "agentiris.desktop.soundVolume") as? Double ?? 0.55
        self.soundVolume = max(0.15, min(1.0, savedVol))
        super.init()

        if isBundledApp {
            UNUserNotificationCenter.current().delegate = self
            refreshBannerAuth()
        }
    }

    func refreshBannerAuth() {
        guard isBundledApp else { return }
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            let mapped: BannerAuthState
            switch settings.authorizationStatus {
            case .authorized, .provisional:
                mapped = .authorized
            case .notDetermined:
                mapped = .notDetermined
            case .denied:
                mapped = .denied
            @unknown default:
                mapped = .denied
            }
            DispatchQueue.main.async {
                self?.bannerAuth = mapped
            }
        }
    }

    /// Requests macOS Notification Center authorization on first launch if status is `.notDetermined`,
    /// ensuring AgentIris registers in System Settings → Notifications right away.
    func requestAuthorizationOnLaunchIfNeeded() {
        guard isBundledApp else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [weak self] settings in
            guard let self else { return }
            NSLog("[AgentIris] Notification auth status on launch: \(settings.authorizationStatus.rawValue)")
            if settings.authorizationStatus == .notDetermined {
                center.requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] granted, error in
                    NSLog("[AgentIris] Notification requestAuthorization on launch: granted=\(granted), error=\(String(describing: error))")
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.refreshBannerAuth()
                        let hasUserChoice = UserDefaults.standard.object(forKey: "agentiris.desktop.bannerEnabled") != nil
                        if granted && !hasUserChoice {
                            self.bannerEnabled = true
                        }
                    }
                }
            } else {
                self.refreshBannerAuth()
            }
        }
    }

    func setBannerEnabledWithAuthorization(_ next: Bool) {
        if !next {
            bannerEnabled = false
            return
        }
        guard isBundledApp else {
            onToast?(L10n.tr("请从 AgentIris.app 启动以使用系统通知", "Launch from AgentIris.app for macOS banners"))
            return
        }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [weak self] settings in
            DispatchQueue.main.async {
                guard let self else { return }
                switch settings.authorizationStatus {
                case .authorized, .provisional:
                    self.bannerAuth = .authorized
                    self.bannerEnabled = true
                    self.onToast?(L10n.tr("已开启原生后台横幅通知", "macOS background banners enabled"))
                case .notDetermined:
                    NSApp.activate(ignoringOtherApps: true)
                    self.onToast?(L10n.tr("请在屏幕右上角弹窗中点击「允许」授予通知权限", "Click Allow in the top-right macOS notification prompt"))
                    center.requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] granted, error in
                        NSLog("[AgentIris] Notification requestAuthorization on toggle: granted=\(granted), error=\(String(describing: error))")
                        DispatchQueue.main.async {
                            guard let self else { return }
                            self.refreshBannerAuth()
                            if granted {
                                self.bannerEnabled = true
                                self.onToast?(L10n.tr("通知已授权，后台横幅已开启", "Notification access granted"))
                            } else if let error {
                                self.bannerEnabled = false
                                self.onToast?(L10n.tr("通知权限请求失败：\(error.localizedDescription)", "Notification error: \(error.localizedDescription)"))
                            } else {
                                self.bannerEnabled = false
                                self.onToast?(L10n.tr("未授予通知权限，可在系统设置 → 通知中开启", "Permission not granted — enable in System Settings → Notifications"))
                            }
                        }
                    }
                case .denied:
                    self.bannerAuth = .denied
                    self.bannerEnabled = false
                    self.onToast?(L10n.tr("请在「系统设置 → 通知 → AgentIris」中允许通知", "Allow AgentIris in System Settings → Notifications"))
                    self.openNotificationsSettings()
                @unknown default:
                    self.bannerEnabled = false
                }
            }
        }
    }

    func sendTestBanner() {
        guard isBundledApp else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [weak self] settings in
            DispatchQueue.main.async {
                guard let self else { return }
                switch settings.authorizationStatus {
                case .authorized, .provisional:
                    let content = UNMutableNotificationContent()
                    content.title = L10n.tr("✨ AgentIris 桌面横幅测试", "✨ AgentIris Banner Test")
                    content.body = L10n.tr("通知权限已生效，后台任务完成或等待决策时会在此提示", "Notifications are active for background task alerts")
                    let req = UNNotificationRequest(identifier: "agentiris.test.\(UUID().uuidString)", content: content, trigger: nil)
                    center.add(req) { [weak self] err in
                        DispatchQueue.main.async {
                            if let err {
                                self?.onToast?(L10n.tr("发送横幅失败：\(err.localizedDescription)", "Banner failed: \(err.localizedDescription)"))
                            } else {
                                self?.onToast?(L10n.tr("已发送桌面横幅，请查看屏幕右上角", "Test banner sent — check top-right corner"))
                            }
                        }
                    }
                case .notDetermined:
                    self.setBannerEnabledWithAuthorization(true)
                case .denied:
                    self.bannerAuth = .denied
                    self.onToast?(L10n.tr("通知权限已被拒绝，正在打开系统设置", "Notifications denied — opening System Settings"))
                    self.openNotificationsSettings()
                @unknown default:
                    break
                }
            }
        }
    }

    func openNotificationsSettings() {
        let target = "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=com.agentiris.macos"
        if let url = URL(string: target) {
            NSWorkspace.shared.open(url)
        }
    }

    func clearDeliveredBanners() {
        lastAlertBySession.removeAll()
        guard isBundledApp else { return }
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
    }

    func clearDeliveredBanners(forSession sessionId: String) {
        lastAlertBySession.removeValue(forKey: sessionId)
        guard isBundledApp else { return }
        let safeSession = Self.sanitizeIdentifier(sessionId)
        let ids = [AgentLightState.waiting, .done, .error, .stalled].map {
            "agentiris.\(safeSession).\($0.rawValue)"
        }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
    }

    /// Per-session alert handler: parallel sessions alert independently and resuming work
    /// in Session B never dismisses an unread banner belonging to Session A.
    func handleSessionEvent(
        session: AgentSession,
        previousState: AgentLightState?,
        lidClosed: Bool,
        suppressedByQuiet: Bool,
        shouldNotifyState: Bool,
        stallMinutesLabel: String
    ) {
        guard session.agent != "manual" else { return }

        if session.state == .working || session.state == .idle {
            clearDeliveredBanners(forSession: session.id)
            return
        }

        guard !suppressedByQuiet, shouldNotifyState else { return }
        guard bannerEnabled || soundEnabled else { return }
        guard !lidClosed else { return } // Lid-closed alerts belong to MagSafe & Phone Push

        let now = Date()
        if let prev = lastAlertBySession[session.id],
           prev.state == session.state,
           now.timeIntervalSince(prev.at) < alertCooldown {
            return
        }
        if lastAlertBySession.count > 128 {
            lastAlertBySession = lastAlertBySession.filter { now.timeIntervalSince($0.value.at) < alertCooldown * 4 }
        }
        lastAlertBySession[session.id] = (session.state, now)

        let agentInForeground = AgentVisualCatalog.isAgentFrontmost(session.agent)

        if soundEnabled && (!soundOnlyWhenBackground || !agentInForeground) {
            playSound(for: session.state)
        }

        if bannerEnabled && bannerAuth == .authorized && (!bannerOnlyWhenBackground || !agentInForeground) {
            postBanner(session: session, state: session.state, stallMinutesLabel: stallMinutesLabel)
        }
    }

    func playSound(for state: AgentLightState) {
        guard state != .working && state != .idle else { return }
        playUnifiedGlowChime()
    }

    func playTestSound() {
        playUnifiedGlowChime()
    }

    /// Plays a unified 0.52s ultra-soft, lingering luminous glow chime with zero sharp or harsh edge.
    private func playUnifiedGlowChime() {
        activeSound?.stop()
        guard let sound = NSSound(data: luminousGlowWavData) else { return }
        sound.volume = Float(soundVolume)
        activeSound = sound
        sound.play()
    }

    /// Synthesizes a pure 0.52s 44.1kHz 16-bit mono PCM WAV in memory (~46 KB, zero asset bloat):
    /// - 110ms raised-cosine bloom-in melts in smoothly with zero transient click or brightness.
    /// - Warm A4 (440 Hz) core + velvety A3 sub-octave + soft E5 fifth shimmer strictly below
    ///   660 Hz, fading out over 410ms like a lingering wave of soft light.
    private static func synthesizeLuminousGlowTone() -> Data {
        let sampleRate = 44_100.0
        let duration = 0.52
        let count = Int(sampleRate * duration)
        let attack = 0.110
        let release = duration - attack

        var samples = [Int16](repeating: 0, count: count)
        var phase = 0.0

        for i in 0..<count {
            let t = Double(i) / sampleRate
            let u = t / duration

            // Ultra-gentle upward light-flow breath (~1.8% pitch lift settling smoothly over ~85ms)
            let glide = 1.0 - 0.018 * exp(-t / 0.085)
            phase += (2.0 * Double.pi * 440.0 * glide) / sampleRate

            // Silky, lingering zero-click envelope (110ms smooth bloom -> 410ms plush decay to exact 0)
            let env: Double
            if t < attack {
                let a = t / attack
                let raised = 0.5 * (1.0 - cos(Double.pi * a))
                env = raised * raised
            } else {
                let d = min(1.0, (t - attack) / release)
                env = pow(0.5 * (1.0 + cos(Double.pi * d)), 1.55)
            }

            // Soft fifth aura blooms gently in the middle and stays strictly velvety (<= 660 Hz)
            let auraEnv = pow(sin(Double.pi * min(1.0, u)), 1.8)
            let fundamental = 0.64 * sin(phase)
            let warmBody = 0.22 * sin(phase * 0.5)
            let lightShimmer = 0.20 * sin(phase * 1.5) * auraEnv

            let raw = (fundamental + warmBody + lightShimmer) * env
            let clamped = max(-1.0, min(1.0, raw))
            samples[i] = Int16(clamped * 17_500.0)
        }

        let dataBytes = count * 2
        var wav = Data(capacity: 44 + dataBytes)
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { wav.append(contentsOf: $0) }
        }

        wav.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendLE(UInt32(36 + dataBytes))
        wav.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        wav.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendLE(UInt32(16))                             // PCM header size
        appendLE(UInt16(1))                              // AudioFormat = PCM
        appendLE(UInt16(1))                              // NumChannels = 1 (mono)
        appendLE(UInt32(44_100))                         // SampleRate
        appendLE(UInt32(44_100 * 2))                     // ByteRate
        appendLE(UInt16(2))                              // BlockAlign
        appendLE(UInt16(16))                             // BitsPerSample
        wav.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendLE(UInt32(dataBytes))

        samples.withUnsafeBufferPointer { buf in
            for s in buf {
                appendLE(s)
            }
        }
        return wav
    }

    private func postBanner(session: AgentSession, state: AgentLightState, stallMinutesLabel: String) {
        guard isBundledApp else { return }
        let agentName = AgentVisualCatalog.displayName(for: session.agent)
        let proj = session.project.trimmingCharacters(in: .whitespacesAndNewlines)
        let subject = proj.isEmpty ? agentName : "\(agentName) · \(proj)"
        let cleanDetail = session.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = cleanDetail.isEmpty ? "" : " (\(cleanDetail))"

        let content = UNMutableNotificationContent()
        switch state {
        case .waiting:
            content.title = L10n.tr("⚡ \(subject) 等待决策", "⚡ \(subject) Needs Input")
            content.body = L10n.tr("点击直达窗口确认权限或回复\(suffix)", "Click to jump straight to the window\(suffix)")
        case .done:
            content.title = L10n.tr("✅ \(subject) 任务完成", "✅ \(subject) Completed")
            content.body = L10n.tr("后台任务已结束，点击查看结果", "Background task finished — click to review")
        case .error:
            content.title = L10n.tr("⚠️ \(subject) 执行异常", "⚠️ \(subject) Error")
            content.body = L10n.tr("工具调用或运行报错，点击定位现场\(suffix)", "Execution errored — click to inspect\(suffix)")
        case .stalled:
            content.title = L10n.tr("⏸ \(subject) 疑似卡住", "⏸ \(subject) Stalled")
            content.body = L10n.tr("已超过 \(stallMinutesLabel) 无新心跳，点击检查", "No heartbeat for \(stallMinutesLabel) — click to check")
        case .working, .idle:
            return
        }
        content.userInfo = [
            "agent": session.agent,
            "project": session.project,
            "session": session.id
        ]

        // Include sanitized session ID so parallel projects under the same Agent never overwrite each other.
        let safeSession = Self.sanitizeIdentifier(session.id)
        let req = UNNotificationRequest(
            identifier: "agentiris.\(safeSession).\(state.rawValue)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }

    /// Deterministic 128-bit SHA-256 hex digest of the full session ID so arbitrarily long
    /// session IDs sharing a 64-char prefix can never collide or cancel each other's banners.
    private static func sanitizeIdentifier(_ raw: String) -> String {
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - UNUserNotificationCenterDelegate

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        let agent = info["agent"] as? String ?? ""
        let project = info["project"] as? String ?? ""
        if !agent.isEmpty {
            DispatchQueue.main.async { [weak self] in
                self?.onBannerClicked?(agent, project)
            }
        }
        completionHandler()
    }
}
