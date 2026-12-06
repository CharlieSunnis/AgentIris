import Combine
import Foundation

enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case zhHans
    case en

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return L10n.tr("跟随系统", "System")
        case .zhHans: return "中文"
        case .en: return "English"
        }
    }
}

final class L10n: ObservableObject {
    static let shared = L10n()

    private static let storageKey = "agentiris.language"

    @Published var preference: AppLanguage {
        didSet {
            UserDefaults.standard.set(preference.rawValue, forKey: Self.storageKey)
            let resolved = Self.resolveIsChinese(preference, systemIsChinese: systemIsChinese)
            lock.lock()
            threadSafeIsChinese = resolved
            lock.unlock()
        }
    }

    private let systemIsChinese: Bool
    private let lock = NSLock()
    private var threadSafeIsChinese: Bool

    private init() {
        let raw = UserDefaults.standard.string(forKey: Self.storageKey) ?? AppLanguage.system.rawValue
        let pref = AppLanguage(rawValue: raw) ?? .system
        let sysZh = Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") ?? false
        self.preference = pref
        self.systemIsChinese = sysZh
        self.threadSafeIsChinese = Self.resolveIsChinese(pref, systemIsChinese: sysZh)
    }

    private static func resolveIsChinese(_ pref: AppLanguage, systemIsChinese: Bool) -> Bool {
        switch pref {
        case .zhHans:
            return true
        case .en:
            return false
        case .system:
            return systemIsChinese
        }
    }

    var isChinese: Bool {
        lock.lock()
        let val = threadSafeIsChinese
        lock.unlock()
        return val
    }

    static func tr(_ zh: String, _ en: String) -> String {
        shared.isChinese ? zh : en
    }
}
