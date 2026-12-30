import Foundation
import Observation

/// The app colour themes: light (Swiss Zinc, Nordic Mist, the dimmer Dusk Paper) and dark (Midnight Slate,
/// Forest Dusk, One Dark Pro).
public enum AppTheme: String, CaseIterable, Identifiable, Sendable {
    case swissZinc = "swiss-zinc"
    case nordicMist = "nordic-mist"
    case duskPaper = "dusk-paper"
    case midnightSlate = "midnight-slate"
    case forestDusk = "forest-dusk"
    case oneDarkPro = "one-dark-pro"

    public var id: String { rawValue }
    public static let defaultTheme: AppTheme = .swissZinc

    public var isDark: Bool {
        switch self {
        case .swissZinc, .nordicMist, .duskPaper: false
        case .midnightSlate, .forestDusk, .oneDarkPro: true
        }
    }

    public var title: String {
        switch self {
        case .swissZinc: "Swiss Zinc"
        case .nordicMist: "Nordic Mist"
        case .duskPaper: "Dusk Paper"
        case .midnightSlate: "Midnight Slate"
        case .forestDusk: "Forest Dusk"
        case .oneDarkPro: "One Dark Pro"
        }
    }

    public var summary: String {
        switch self {
        case .swissZinc: L10n.text("Светлая · чистый монохром", "Light · crisp monochrome")
        case .nordicMist: L10n.text("Светлая · прохладный слейт", "Light · cool slate")
        case .duskPaper: L10n.text("Светлая · вечерняя бумага", "Light · evening paper")
        case .midnightSlate: L10n.text("Тёмная · глубокий графит", "Dark · deep graphite")
        case .forestDusk: L10n.text("Тёмная · мягкая хвоя", "Dark · soft forest")
        case .oneDarkPro: L10n.text("Тёмная · как в VS Code", "Dark · as in VS Code")
        }
    }

    /// Next theme in the cycle order, used by keyboard and quick toggle controls.
    public var next: AppTheme {
        let all = Self.allCases
        guard let index = all.firstIndex(of: self) else { return .defaultTheme }
        return all[(index + 1) % all.count]
    }
}

/// App-wide selected colour theme. SwiftUI views observe `theme` through Observation; nonisolated AppKit drawing
/// callbacks read `current`, which is kept in sync synchronously when the shared store updates.
@MainActor @Observable public final class AppThemeStore {
    public static let shared = AppThemeStore(defaults: .standard, syncGlobal: true)
    public static let preferenceKey = "appTheme"
    /// Posted on the main actor whenever the shared store switches to a different theme.
    public static let didChangeNotification = Notification.Name("SwitchboardAppThemeDidChange")

    public private(set) var theme: AppTheme
    public private(set) var increasedContrast: Bool
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let syncGlobal: Bool
    /// Invoked on the main actor when the theme or contrast changes (used by the app shell to update `NSApplication.appearance`).
    @ObservationIgnored public var onThemeChange: ((AppTheme) -> Void)?

    private nonisolated static let lock = NSLock()
    nonisolated(unsafe) private static var activeTheme: AppTheme = .defaultTheme
    nonisolated(unsafe) private static var activeIncreasedContrast = false

    /// Thread-safe snapshot of the shared store's active theme for AppKit drawing callbacks.
    public nonisolated static var current: AppTheme {
        lock.lock(); defer { lock.unlock() }
        return activeTheme
    }

    /// Thread-safe snapshot of whether macOS Increase Contrast is active.
    public nonisolated static var isIncreasedContrast: Bool {
        lock.lock(); defer { lock.unlock() }
        return activeIncreasedContrast
    }

    private nonisolated static func storeActive(_ theme: AppTheme) {
        lock.lock()
        activeTheme = theme
        lock.unlock()
    }

    private nonisolated static func storeIncreasedContrast(_ value: Bool) {
        lock.lock()
        activeIncreasedContrast = value
        lock.unlock()
    }

    public init(defaults: UserDefaults = .standard, syncGlobal: Bool = false, increasedContrast: Bool = false) {
        self.defaults = defaults
        self.syncGlobal = syncGlobal
        let initial = Self.resolve(defaults.string(forKey: Self.preferenceKey))
        self.theme = initial
        self.increasedContrast = increasedContrast
        if syncGlobal {
            Self.storeActive(initial)
            Self.storeIncreasedContrast(increasedContrast)
        }
    }

    public func set(_ value: AppTheme) {
        guard value != theme else { return }
        if syncGlobal { Self.storeActive(value) }
        theme = value
        defaults.set(value.rawValue, forKey: Self.preferenceKey)
        onThemeChange?(value)
        if syncGlobal {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    public func setIncreasedContrast(_ value: Bool) {
        guard value != increasedContrast else { return }
        if syncGlobal { Self.storeIncreasedContrast(value) }
        increasedContrast = value
        onThemeChange?(theme)
        if syncGlobal {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    public func cycle() { set(theme.next) }

    /// Missing or unknown preferences fall back to the default theme.
    public static func resolve(_ rawValue: String?) -> AppTheme {
        guard let rawValue, let resolved = AppTheme(rawValue: rawValue) else { return .defaultTheme }
        return resolved
    }
}
