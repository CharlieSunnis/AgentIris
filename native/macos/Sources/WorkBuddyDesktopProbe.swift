import AppKit
import Darwin
import Foundation

/// Watches WorkBuddy Desktop's own session transcript for write activity.
/// The desktop app has no hooks API, but every tool call / model turn appends
/// to the active session .jsonl. A growing transcript means "agent is working";
/// no growth for `idleAfter` seconds means the turn ended.
///
/// This is intentionally a separate agent session (`workbuddy-desktop`) so it
/// coexists with the WorkBuddy Code CLI hook integration.
final class WorkBuddyDesktopProbe {
    private let engine: AgentStateEngine
    private let probeQueue = DispatchQueue(label: "com.agentiris.workbuddy-probe", qos: .utility)
    private var timer: Timer?
    private var isEnabled: Bool = false
    private var isActiveOnQueue: Bool = false
    private var launchObserver: NSObjectProtocol?
    private var terminateObserver: NSObjectProtocol?
    private var lastSize: [String: UInt64] = [:]
    private var lastChange: [String: Date] = [:]
    private var isWorking = false
    private var lastHeartbeat: Date = .distantPast
    private var initializedBaseline = false

    private let home: String
    private let idleAfter: TimeInterval = 20
    private let heartbeatInterval: TimeInterval = 30
    private let session = "desktop"

    private lazy var projectsRoot: String = "\(home)/.workbuddy/projects"

    static func isInstalled(home: String = NSHomeDirectory()) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: "\(home)/.workbuddy")
            || fm.fileExists(atPath: "/Applications/WorkBuddy.app")
            || fm.fileExists(atPath: "\(home)/Applications/WorkBuddy.app")
    }

    init(engine: AgentStateEngine, home: String = NSHomeDirectory()) {
        self.engine = engine
        self.home = home
    }

    deinit {
        stop()
    }

    private static func isWorkBuddyRunning() -> Bool {
        NSWorkspace.shared.runningApplications.contains { app in
            guard !app.isTerminated else { return false }
            if let name = app.localizedName,
               name.localizedCaseInsensitiveCompare("WorkBuddy") == .orderedSame {
                return true
            }
            if let bn = app.bundleURL?.deletingPathExtension().lastPathComponent,
               bn.localizedCaseInsensitiveCompare("WorkBuddy") == .orderedSame {
                return true
            }
            return false
        }
    }

    func start() {
        guard !isEnabled, Self.isInstalled(home: home) else { return }
        isEnabled = true

        let wsCenter = NSWorkspace.shared.notificationCenter
        launchObserver = wsCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.isEnabled else { return }
            if Self.isWorkBuddyRunning() {
                self.startPollingTimerIfNeeded()
            }
        }
        terminateObserver = wsCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.isEnabled else { return }
            if !Self.isWorkBuddyRunning() {
                self.pausePollingAndResetOnTermination()
            }
        }

        // Only run the 4s transcript probe while WorkBuddy Desktop is actually running (0 wakeups otherwise).
        if Self.isWorkBuddyRunning() {
            startPollingTimerIfNeeded()
        }
    }

    private func startPollingTimerIfNeeded() {
        guard timer == nil else { return }
        probeQueue.async { [weak self] in
            guard let self else { return }
            self.isActiveOnQueue = true
            self.refreshBaselineOnQueue()
        }
        let t = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.probeQueue.async { [weak self] in
                self?.tickOnQueue()
            }
        }
        t.tolerance = 0.8
        timer = t
    }

    private func pausePollingAndResetOnTermination() {
        timer?.invalidate()
        timer = nil
        probeQueue.async { [weak self] in
            guard let self else { return }
            let wasWorking = self.isWorking
            self.isActiveOnQueue = false
            self.isWorking = false
            self.lastHeartbeat = .distantPast
            self.initializedBaseline = false
            self.lastSize.removeAll()
            self.lastChange.removeAll()
            if wasWorking {
                self.engine.report(agent: "workbuddy-desktop", state: .idle, sessionId: self.session)
            }
        }
    }

    func stop() {
        isEnabled = false
        let wsCenter = NSWorkspace.shared.notificationCenter
        if let obs = launchObserver {
            wsCenter.removeObserver(obs)
            launchObserver = nil
        }
        if let obs = terminateObserver {
            wsCenter.removeObserver(obs)
            terminateObserver = nil
        }
        timer?.invalidate()
        timer = nil
        probeQueue.async { [weak self] in
            guard let self else { return }
            self.isActiveOnQueue = false
            self.isWorking = false
            self.lastHeartbeat = .distantPast
            self.initializedBaseline = false
            self.lastSize.removeAll()
            self.lastChange.removeAll()
        }
    }

    private func refreshBaselineOnQueue() {
        let now = Date()
        for (path, fileSize) in transcriptFilesWithSizes() {
            lastSize[path] = fileSize
            lastChange[path] = now
        }
        initializedBaseline = true
    }

    /// Scans project dirs using direct POSIX `stat()` (zero Foundation dictionary bridging or allocations).
    private func transcriptFilesWithSizes() -> [(String, UInt64)] {
        let fm = FileManager.default
        var result: [(String, UInt64)] = []
        let cutoffSec = Int(Date().timeIntervalSince1970) - 900
        guard let dirs = try? fm.contentsOfDirectory(atPath: projectsRoot) else { return result }
        var st = stat()
        for dir in dirs {
            let path = "\(projectsRoot)/\(dir)"
            guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { continue }
            guard let files = try? fm.contentsOfDirectory(atPath: path) else { continue }
            for file in files where file.hasSuffix(".jsonl") {
                let full = "\(path)/\(file)"
                guard lstat(full, &st) == 0,
                      Int(st.st_mtimespec.tv_sec) > cutoffSec else { continue }
                result.append((full, UInt64(max(0, st.st_size))))
            }
        }
        return result
    }

    private func tickOnQueue() {
        guard isActiveOnQueue else { return }
        if !initializedBaseline {
            refreshBaselineOnQueue()
            return
        }

        let now = Date()
        let activeFiles = transcriptFilesWithSizes()
        var activeSet = Set<String>()
        var anyGrowing = false

        for (file, current) in activeFiles {
            activeSet.insert(file)
            if let previous = lastSize[file] {
                if current != previous {
                    lastSize[file] = current
                    lastChange[file] = now
                    anyGrowing = true
                }
            } else {
                lastSize[file] = current
                lastChange[file] = now
                anyGrowing = true
            }
        }

        // Prune stale entries outside the active window so memory stays bounded.
        for key in Array(lastSize.keys) where !activeSet.contains(key) {
            lastSize.removeValue(forKey: key)
            lastChange.removeValue(forKey: key)
        }

        if anyGrowing {
            // Always send periodic heartbeats so long runs (>120s) are never falsely marked stalled.
            if !isWorking || now.timeIntervalSince(lastHeartbeat) >= heartbeatInterval {
                isWorking = true
                lastHeartbeat = now
                engine.report(agent: "workbuddy-desktop", state: .working,
                              sessionId: session, detail: L10n.tr("桌面版会话活跃", "Desktop session active"))
            }
            return
        }

        let newestChange = lastChange.values.max() ?? .distantPast
        let quiet = now.timeIntervalSince(newestChange)
        if isWorking && quiet >= idleAfter {
            isWorking = false
            lastHeartbeat = .distantPast
            engine.report(agent: "workbuddy-desktop", state: .done,
                          sessionId: session, detail: L10n.tr("桌面版本轮结束", "Desktop turn completed"))
        }
    }
}
