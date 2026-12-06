import AppKit
import Foundation

/// Lightweight, zero-dependency GitHub Releases update checker.
/// Checks at most once per 24 hours silently in the background; never shows intrusive popups.
final class ReleaseUpdateChecker: ObservableObject {
    @Published private(set) var availableVersion: String?
    @Published private(set) var releaseURL: URL?

    private let repoSlug = "CharlieSunnis/AgentIris"
    private let lastCheckKey = "agentiris.update.lastCheckAt"
    private let lastAttemptKey = "agentiris.update.lastAttemptAt"
    private let checkInterval: TimeInterval = 24 * 3600
    private let failureBackoff: TimeInterval = 3600
    private var isChecking: Bool = false

    var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
    }

    func checkIfDue(force: Bool = false) {
        guard !isChecking else { return }
        let now = Date()
        if !force {
            if let last = UserDefaults.standard.object(forKey: lastCheckKey) as? Date,
               now.timeIntervalSince(last) < checkInterval {
                return
            }
            if let lastAttempt = UserDefaults.standard.object(forKey: lastAttemptKey) as? Date,
               now.timeIntervalSince(lastAttempt) < failureBackoff {
                return
            }
        }
        guard let url = URL(string: "https://api.github.com/repos/\(repoSlug)/releases/latest") else { return }

        isChecking = true
        UserDefaults.standard.set(now, forKey: lastAttemptKey)
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8.0)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("AgentIris/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        URLSession.shared.dataTask(with: req) { [weak self] data, response, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isChecking = false
                guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                      let data,
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let rawTag = obj["tag_name"] as? String else {
                    return
                }
                UserDefaults.standard.set(Date(), forKey: self.lastCheckKey)
                let latest = rawTag.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "^v", with: "", options: .regularExpression)
                if Self.isVersion(latest, newerThan: self.currentVersion) {
                    self.availableVersion = latest
                    self.releaseURL = self.validatedReleaseURL(from: obj["html_url"] as? String)
                } else {
                    self.availableVersion = nil
                    self.releaseURL = nil
                }
            }
        }.resume()
    }

    private func validatedReleaseURL(from raw: String?) -> URL? {
        let fallback = URL(string: "https://github.com/\(repoSlug)/releases/latest")
        guard let raw,
              let candidate = URL(string: raw),
              candidate.scheme?.lowercased() == "https",
              candidate.host?.lowercased() == "github.com",
              candidate.path.hasPrefix("/\(repoSlug)/") else {
            return fallback
        }
        return candidate
    }

    func openReleasePage() {
        let target = releaseURL ?? URL(string: "https://github.com/\(repoSlug)/releases/latest")
        if let target {
            NSWorkspace.shared.open(target)
        }
    }

    private static func isVersion(_ a: String, newerThan b: String) -> Bool {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0) ?? 0 }
        let count = max(pa.count, pb.count)
        for i in 0..<count {
            let va = i < pa.count ? pa[i] : 0
            let vb = i < pb.count ? pb[i] : 0
            if va != vb { return va > vb }
        }
        return false
    }
}
