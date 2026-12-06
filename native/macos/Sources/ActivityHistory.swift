import Foundation

struct ActivityHistoryEntry: Identifiable, Codable, Equatable {
    let id: UUID
    let sessionId: String?
    let agent: String
    let project: String
    let outcome: AgentLightState
    let detail: String
    let startedAt: Date
    let finishedAt: Date
    let durationSeconds: Int

    private static let formatterLock = NSLock()
    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()
    private static let dateClockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    var formattedDuration: String {
        Self.formatDuration(durationSeconds)
    }

    var formattedClock: String {
        Self.formatterLock.lock()
        defer { Self.formatterLock.unlock() }
        return Self.clockFormatter.string(from: finishedAt)
    }

    var formattedDateClock: String {
        if Calendar.current.isDateInToday(finishedAt) {
            return formattedClock
        }
        Self.formatterLock.lock()
        defer { Self.formatterLock.unlock() }
        return Self.dateClockFormatter.string(from: finishedAt)
    }

    static func formatDuration(_ seconds: Int) -> String {
        let s = max(0, seconds)
        if s < 60 { return "\(s)s" }
        let m = s / 60
        let remS = s % 60
        if m < 60 {
            return remS > 0 ? "\(m)m \(remS)s" : "\(m)m"
        }
        let h = m / 60
        let remM = m % 60
        return remM > 0 ? "\(h)h \(remM)m" : "\(h)h"
    }
}

/// Lightweight local-only run timeline & today's summary persisted to `~/.agentiris/history.json`.
/// Keeps at most the latest 50 entries; zero telemetry or cloud upload.
final class ActivityHistoryStore: ObservableObject {
    static let maxEntries = 50

    @Published private(set) var entries: [ActivityHistoryEntry] = []

    private var cachedDayStart: Date = .distantPast
    private var cachedTodayEntries: [ActivityHistoryEntry] = []
    private var cachedTodayCount: Int = 0
    private var cachedTodayErrorCount: Int = 0
    private var cachedTodayTotalSeconds: Int = 0

    private let fileURL: URL
    private let ioQueue = DispatchQueue(label: "com.agentiris.history", qos: .utility)

    init() {
        let dir = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent(".agentiris", isDirectory: true)
        self.fileURL = dir.appendingPathComponent("history.json")
        loadFromDisk()
        recomputeTodayStats()
    }

    private func ensureTodayStatsFresh() {
        if !Calendar.current.isDateInToday(cachedDayStart) {
            recomputeTodayStats()
        }
    }

    private func recomputeTodayStats() {
        let cal = Calendar.current
        let now = Date()
        cachedDayStart = cal.startOfDay(for: now)
        var today: [ActivityHistoryEntry] = []
        var errs = 0
        var totalSec = 0
        for e in entries where cal.isDateInToday(e.finishedAt) {
            today.append(e)
            if e.outcome == .error || e.outcome == .stalled {
                errs += 1
            }
            totalSec += max(0, e.durationSeconds)
        }
        cachedTodayEntries = today
        cachedTodayCount = today.count
        cachedTodayErrorCount = errs
        cachedTodayTotalSeconds = totalSec
    }

    var todayEntries: [ActivityHistoryEntry] {
        ensureTodayStatsFresh()
        return cachedTodayEntries
    }

    var todayCount: Int {
        ensureTodayStatsFresh()
        return cachedTodayCount
    }

    var todayErrorCount: Int {
        ensureTodayStatsFresh()
        return cachedTodayErrorCount
    }

    var todayTotalSeconds: Int {
        ensureTodayStatsFresh()
        return cachedTodayTotalSeconds
    }

    var todayCompactSummary: String {
        let count = todayCount
        guard count > 0 else {
            return L10n.tr("今日暂无记录", "No runs today")
        }
        let dur = ActivityHistoryEntry.formatDuration(todayTotalSeconds)
        return L10n.tr("今日 \(count) 次 · \(dur)", "\(count) today · \(dur)")
    }

    func record(
        sessionId: String = "",
        agent: String,
        project: String,
        outcome: AgentLightState,
        detail: String,
        startedAt: Date,
        finishedAt: Date = Date()
    ) {
        guard agent != "manual" else { return }
        let dur = max(1, Int(finishedAt.timeIntervalSince(startedAt)))
        let normSession = sessionId.isEmpty ? nil : sessionId

        let apply = { [weak self] in
            guard let self else { return }
            // Perform deduplication on the main thread alongside `entries` mutation to avoid data races.
            // Include sessionId so parallel sessions in the same project finishing within 4s are both preserved.
            if let first = self.entries.first,
               first.agent == agent,
               first.project == project,
               first.outcome == outcome,
               (first.sessionId ?? "") == (normSession ?? ""),
               abs(finishedAt.timeIntervalSince(first.finishedAt)) < 4.0 {
                return
            }

            let entry = ActivityHistoryEntry(
                id: UUID(),
                sessionId: normSession,
                agent: agent,
                project: project,
                outcome: outcome,
                detail: detail,
                startedAt: startedAt,
                finishedAt: finishedAt,
                durationSeconds: dur
            )
            self.entries.insert(entry, at: 0)
            if self.entries.count > Self.maxEntries {
                self.entries = Array(self.entries.prefix(Self.maxEntries))
            }
            self.recomputeTodayStats()
            self.saveToDisk(self.entries)
        }

        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    func clearAll() {
        entries.removeAll()
        recomputeTodayStats()
        saveToDisk([])
    }

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode([ActivityHistoryEntry].self, from: data) {
            self.entries = Array(decoded.prefix(Self.maxEntries))
        }
    }

    private func saveToDisk(_ snapshot: [ActivityHistoryEntry]) {
        let target = fileURL
        ioQueue.async {
            let dir = target.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            if let data = try? encoder.encode(snapshot) {
                try? data.write(to: target, options: .atomic)
            }
        }
    }
}
