import Foundation

/// Manages scheduled Quiet Hours (e.g. 23:00–08:00) and temporary 30-minute Snooze.
/// During suppression, clamshell no-sleep keeps running safely on AC power, while
/// phone push alerts (and optionally physical MagSafe / edge LEDs) stay quiet.
final class QuietModeController: ObservableObject {
    @Published var quietHoursEnabled: Bool {
        didSet {
            UserDefaults.standard.set(quietHoursEnabled, forKey: "agentiris.quiet.enabled")
            recompute()
        }
    }

    @Published var startHour: Int {
        didSet {
            let clamped = max(0, min(23, startHour))
            if clamped != startHour { startHour = clamped; return }
            UserDefaults.standard.set(startHour, forKey: "agentiris.quiet.startHour")
            recompute()
        }
    }

    @Published var endHour: Int {
        didSet {
            let clamped = max(0, min(23, endHour))
            if clamped != endHour { endHour = clamped; return }
            UserDefaults.standard.set(endHour, forKey: "agentiris.quiet.endHour")
            recompute()
        }
    }

    @Published var muteLedDuringQuiet: Bool {
        didSet {
            UserDefaults.standard.set(muteLedDuringQuiet, forKey: "agentiris.quiet.muteLed")
            recompute()
        }
    }

    @Published private(set) var snoozeUntil: Date?
    @Published private(set) var isQuietScheduleActive: Bool = false
    @Published private(set) var isSnoozed: Bool = false

    var onSuppressionChanged: (() -> Void)?

    private var timer: Timer?
    private var lastLedSuppressed: Bool = false
    private var lastPushSuppressed: Bool = false

    var isPushSuppressed: Bool {
        isSnoozed || isQuietScheduleActive
    }

    var isLedSuppressed: Bool {
        isSnoozed || (isQuietScheduleActive && muteLedDuringQuiet)
    }

    var scheduleLabel: String {
        String(format: "%02d:00 – %02d:00", startHour, endHour)
    }

    init() {
        let d = UserDefaults.standard
        self.quietHoursEnabled = d.bool(forKey: "agentiris.quiet.enabled")
        self.startHour = d.object(forKey: "agentiris.quiet.startHour") as? Int ?? 23
        self.endHour = d.object(forKey: "agentiris.quiet.endHour") as? Int ?? 8
        self.muteLedDuringQuiet = d.object(forKey: "agentiris.quiet.muteLed") as? Bool ?? true
        recompute(notify: false)
    }

    deinit {
        timer?.invalidate()
    }

    func snooze(minutes: Int = 30) {
        snoozeUntil = Date().addingTimeInterval(TimeInterval(minutes * 60))
        recompute()
    }

    func cancelSnooze() {
        snoozeUntil = nil
        recompute()
    }

    func remainingSnoozeMinutes(now: Date = Date()) -> Int {
        guard let until = snoozeUntil else { return 0 }
        let rem = until.timeIntervalSince(now)
        return rem > 0 ? max(1, Int(ceil(rem / 60.0))) : 0
    }

    func statusBadgeText(now: Date = Date()) -> String? {
        if isSnoozed {
            let m = remainingSnoozeMinutes(now: now)
            return L10n.tr("已暂挂 \(m)m", "Snoozed \(m)m")
        }
        if isQuietScheduleActive {
            return L10n.tr("勿扰中", "Quiet")
        }
        return nil
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func syncTimer() {
        let needsTimer = quietHoursEnabled || snoozeUntil != nil
        if !needsTimer {
            timer?.invalidate()
            timer = nil
            return
        }
        guard timer == nil else { return }
        let t = Timer(timeInterval: 30.0, repeats: true) { [weak self] _ in
            self?.recompute()
        }
        t.tolerance = 5.0
        timer = t
        RunLoop.main.add(t, forMode: .common)
    }

    func recompute(notify: Bool = true) {
        let now = Date()
        let activeSnooze: Bool
        if let until = snoozeUntil {
            if now < until {
                activeSnooze = true
            } else {
                snoozeUntil = nil
                activeSnooze = false
            }
        } else {
            activeSnooze = false
        }

        let activeQuiet: Bool
        if quietHoursEnabled {
            let hour = Calendar.current.component(.hour, from: now)
            if startHour == endHour {
                activeQuiet = true
            } else if startHour < endHour {
                activeQuiet = hour >= startHour && hour < endHour
            } else {
                activeQuiet = hour >= startHour || hour < endHour
            }
        } else {
            activeQuiet = false
        }

        if isSnoozed != activeSnooze { isSnoozed = activeSnooze }
        if isQuietScheduleActive != activeQuiet { isQuietScheduleActive = activeQuiet }

        let ledSup = isLedSuppressed
        let pushSup = isPushSuppressed
        if notify && (ledSup != lastLedSuppressed || pushSup != lastPushSuppressed) {
            lastLedSuppressed = ledSup
            lastPushSuppressed = pushSup
            onSuppressionChanged?()
        } else {
            lastLedSuppressed = ledSup
            lastPushSuppressed = pushSup
        }
        syncTimer()
    }
}
