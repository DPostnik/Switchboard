import ContextCore
import ContextTranscript
import SwiftUI

/// Destination inside the App Settings window.
struct AppSettingsTarget: Hashable, Sendable {
    let tab: SettingsView.Tab
    let advancedPanel: AdvancedSettings.Panel?
    let anchor: String
    let expandSection: String?

    init(
        tab: SettingsView.Tab,
        advancedPanel: AdvancedSettings.Panel? = nil,
        anchor: String,
        expandSection: String? = nil
    ) {
        self.tab = tab
        self.advancedPanel = advancedPanel
        self.anchor = anchor
        self.expandSection = expandSection
    }
}

/// Destination inside the Project Settings sheet.
struct ProjectSettingsTarget: Hashable, Sendable {
    let pane: ProjectSettingsView.Pane
    let anchor: String
    let expandFolders: Bool
    let expandExpertSandbox: Bool

    init(
        pane: ProjectSettingsView.Pane,
        anchor: String,
        expandFolders: Bool = false,
        expandExpertSandbox: Bool = false
    ) {
        self.pane = pane
        self.anchor = anchor
        self.expandFolders = expandFolders
        self.expandExpertSandbox = expandExpertSandbox
    }
}

/// Pure RU/EN settings search engine shared by App Settings and Project Settings.
enum SettingsSearch {
    struct Entry<Target: Hashable>: Identifiable {
        let id: String
        let target: Target?
        let title: String
        let subtitle: String
        let location: String
        let icon: String
        let keywords: [String]
        /// Non-nil when the matching setting lives in the other settings window.
        let otherWindowHint: String?

        init(
            id: String,
            target: Target?,
            title: String,
            subtitle: String,
            location: String,
            icon: String,
            keywords: [String],
            otherWindowHint: String? = nil
        ) {
            self.id = id
            self.target = target
            self.title = title
            self.subtitle = subtitle
            self.location = location
            self.icon = icon
            self.keywords = keywords
            self.otherWindowHint = otherWindowHint
        }
    }

    struct Result<Target: Hashable> {
        let local: [Entry<Target>]
        let otherWindow: [Entry<Target>]

        var isEmpty: Bool { local.isEmpty && otherWindow.isEmpty }
    }

    static func normalize(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: "ё", with: "е")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func tokens(_ query: String) -> [String] {
        normalize(query)
            .split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == "/" || $0 == "→" })
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    static func match<Target: Hashable>(_ entries: [Entry<Target>], query: String) -> Result<Target> {
        let normalizedQuery = normalize(query)
        let queryTokens = tokens(normalizedQuery)
        guard !queryTokens.isEmpty else { return Result(local: [], otherWindow: []) }

        var scoredLocal: [(score: Int, index: Int, entry: Entry<Target>)] = []
        var scoredOther: [(score: Int, index: Int, entry: Entry<Target>)] = []

        for (index, entry) in entries.enumerated() {
            guard let score = scoreEntry(entry, normalizedQuery: normalizedQuery, queryTokens: queryTokens) else {
                continue
            }
            if entry.otherWindowHint == nil {
                scoredLocal.append((score, index, entry))
            } else {
                scoredOther.append((score, index, entry))
            }
        }

        let sort: ((score: Int, index: Int, entry: Entry<Target>), (score: Int, index: Int, entry: Entry<Target>)) -> Bool = {
            $0.score == $1.score ? $0.index < $1.index : $0.score > $1.score
        }
        return Result(
            local: scoredLocal.sorted(by: sort).map(\.entry),
            otherWindow: scoredOther.sorted(by: sort).map(\.entry)
        )
    }

    private static func scoreEntry<Target>(
        _ entry: Entry<Target>,
        normalizedQuery: String,
        queryTokens: [String]
    ) -> Int? {
        let title = normalize(entry.title)
        let subtitle = normalize(entry.subtitle)
        let location = normalize(entry.location)
        let keywords = entry.keywords.map(normalize)
        let haystack = ([title, subtitle, location] + keywords).joined(separator: " ")

        for token in queryTokens {
            if !haystack.contains(token) { return nil }
        }

        if title == normalizedQuery { return 100 }
        if title.hasPrefix(normalizedQuery) { return 85 }
        if keywords.contains(normalizedQuery) { return 75 }
        if title.contains(normalizedQuery) { return 65 }
        if keywords.contains(where: { $0.hasPrefix(normalizedQuery) }) { return 55 }
        if queryTokens.allSatisfy({ title.contains($0) }) { return 45 }
        if queryTokens.allSatisfy({ token in keywords.contains(where: { $0.contains(token) }) }) { return 35 }
        return 20
    }
}

/// Active-rule counter for Project Settings → Command sandbox → Expert settings.
enum ProjectSandboxMetrics {
    static func nonEmptyLines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    static func expertRuleCount(
        commandsText: String,
        keychainCount: Int,
        proxyCount: Int,
        domainsText: String
    ) -> Int {
        nonEmptyLines(commandsText).count
            + max(0, keychainCount)
            + max(0, proxyCount)
            + nonEmptyLines(domainsText).count
    }

    static func expertRulesBadge(_ count: Int, language: AppLanguage = L10n.language) -> String {
        if count <= 0 {
            return language == .russian ? "Нет правил" : "No rules"
        }
        if language == .russian {
            let tens = count % 100
            let ones = count % 10
            let noun = (11...14).contains(tens) ? "правил"
                : ones == 1 ? "правило"
                : (2...4).contains(ones) ? "правила" : "правил"
            return "\(count) \(noun)"
        }
        return count == 1 ? "1 rule" : "\(count) rules"
    }
}

/// Search index for App Settings (and cross-window hints for settings that live in Project Settings).
enum AppSettingsCatalog {
    static func entries() -> [SettingsSearch.Entry<AppSettingsTarget>] {
        let general = SettingsView.Tab.general.title
        let notifications = SettingsView.Tab.notifications.title
        let accounts = SettingsView.Tab.accounts.title
        let browser = SettingsView.Tab.browser.title
        let advanced = SettingsView.Tab.advanced.title
        let projectHint = L10n.text(
            "Находится в настройках проекта: меню проекта → Настройки проекта…",
            "Lives in Project Settings: project menu → Project settings…"
        )

        return [
            .init(
                id: "general.language",
                target: .init(tab: .general, anchor: "general.language"),
                title: L10n.text("Язык интерфейса", "Interface language"),
                subtitle: L10n.text("Русский или английский интерфейс приложения", "Russian or English app interface"),
                location: general,
                icon: "globe",
                keywords: ["язык", "language", "russian", "english", "русский", "английский", "локализация", "locale"]
            ),
            .init(
                id: "general.theme",
                target: .init(tab: .general, anchor: "general.theme"),
                title: L10n.text("Тема оформления", "Appearance"),
                subtitle: L10n.text("Светлая, тёмная или мягкая палитра интерфейса", "Light, dark, or soft interface palette"),
                location: general,
                icon: "paintbrush",
                keywords: ["тема", "theme", "appearance", "dark", "light", "темная", "светлая", "оформление", "цвет", "палитра"]
            ),
            .init(
                id: "general.zoom",
                target: .init(tab: .general, anchor: "general.zoom"),
                title: L10n.text("Масштаб интерфейса", "Interface scale"),
                subtitle: L10n.text("Размер текста и элементов управления (⌘= / ⌘−)", "Text and control size (⌘= / ⌘−)"),
                location: general,
                icon: "textformat.size",
                keywords: ["масштаб", "zoom", "scale", "шрифт", "font", "размер", "текст", "4k", "мелко", "крупно"]
            ),
            .init(
                id: "general.editor",
                target: .init(tab: .general, anchor: "general.editor"),
                title: L10n.text("Редактор кода", "Code editor"),
                subtitle: L10n.text("В какой программе открывать файлы из чата", "Which app opens files clicked in chats"),
                location: general,
                icon: "chevron.left.forwardslash.chevron.right",
                keywords: ["редактор", "editor", "vscode", "cursor", "zed", "xcode", "файлы", "files", "открывать"]
            ),
            .init(
                id: "general.dictation",
                target: .init(tab: .general, anchor: "general.dictation", expandSection: "dictation.details"),
                title: L10n.text("Голосовой ввод", "Voice input"),
                subtitle: L10n.text("Кнопка микрофона, язык диктовки и проверка связи", "Microphone button, dictation language, and connection test"),
                location: general,
                icon: "mic",
                keywords: ["голос", "voice", "диктовка", "dictation", "микрофон", "mic", "речь", "speech", "anthropic"]
            ),
            .init(
                id: "general.turnProgress",
                target: .init(tab: .general, anchor: "general.turnProgress"),
                title: L10n.text("Сводка долгих ходов", "Long-turn progress summary"),
                subtitle: L10n.text("Автоматическая AI-сводка Antigravity (по умолчанию отключена)", "Automatic Antigravity AI summary (off by default)"),
                location: general,
                icon: "sparkles",
                keywords: ["сводка", "прогресс", "progress", "summary", "turn", "ход", "helium", "токены", "tokens", "antigravity"]
            ),
            .init(
                id: "general.window",
                target: .init(tab: .general, anchor: "general.window"),
                title: L10n.text("Экран главного окна", "Main window display"),
                subtitle: L10n.text("Открывать окно на встроенном экране Mac", "Open the window on the built-in Mac display"),
                location: general,
                icon: "macwindow",
                keywords: ["окно", "window", "экран", "screen", "монитор", "monitor", "display", "дисплей"]
            ),
            .init(
                id: "general.notch",
                target: .init(tab: .general, anchor: "general.notch"),
                title: L10n.text("Остров в нотче", "Notch island"),
                subtitle: L10n.text("Статус агентов над вырезом экрана MacBook", "Agent status bar over the MacBook notch"),
                location: general,
                icon: "menubar.rectangle",
                keywords: ["остров", "нотч", "notch", "island", "fringe", "челка", "вырез", "статус"]
            ),
            .init(
                id: "general.sleep",
                target: .init(tab: .general, anchor: "general.sleep"),
                title: L10n.text("Сон Mac", "Mac sleep"),
                subtitle: L10n.text("Не давать Mac засыпать, пока работают агенты (от сети и от батареи)", "Keep Mac awake while agents run (on power or battery)"),
                location: general,
                icon: "bolt.circle",
                keywords: ["сон", "sleep", "awake", "засыпать", "питание", "power", "батарея", "battery", "keepawake"]
            ),
            .init(
                id: "notifications.macos",
                target: .init(tab: .notifications, anchor: "notifications.macos"),
                title: L10n.text("Уведомления macOS", "macOS notifications"),
                subtitle: L10n.text("Системные баннеры, когда чат ждёт ответа", "System banners when a chat needs your input"),
                location: notifications,
                icon: "bell.badge",
                keywords: ["уведомления", "notifications", "macos", "баннеры", "alerts", "оповещения", "разрешить"]
            ),
            .init(
                id: "notifications.sound",
                target: .init(tab: .notifications, anchor: "notifications.sound"),
                title: L10n.text("Звук оповещений", "Notification sound"),
                subtitle: L10n.text("Звуковой сигнал, когда агент закончил или ждёт ответа", "Sound chime when an agent finishes or waits for you"),
                location: notifications,
                icon: "speaker.wave.2",
                keywords: ["звук", "sound", "audio", "аудио", "сигнал", "ping", "glass", "тихо", "mute", "оповещение", "нотч"]
            ),
            .init(
                id: "notifications.telegram",
                target: .init(tab: .notifications, anchor: "notifications.telegram"),
                title: L10n.text("Уведомления в Telegram", "Telegram notifications"),
                subtitle: L10n.text("Сообщать через бота, если чат ждёт дольше задержки", "Send a bot message when a chat waits longer than the delay"),
                location: notifications,
                icon: "paperplane",
                keywords: ["telegram", "телеграм", "бот", "bot", "уведомления", "задержка", "reply", "скрипт", "notifier"]
            ),
            .init(
                id: "accounts.signin",
                target: .init(tab: .accounts, anchor: "accounts.signin"),
                title: L10n.text("Аккаунты агентов (Codex, Claude, Gemini)", "Agent accounts (Codex, Claude, Gemini)"),
                subtitle: L10n.text("Вход, переподключение, версия CLI и обновления", "Sign-in, reconnect, CLI version, and updates"),
                location: accounts,
                icon: "person.crop.circle",
                keywords: ["аккаунт", "account", "codex", "claude", "gemini", "antigravity", "вход", "выход", "login", "signin", "logout", "cli", "версия", "version", "переподключить", "обновить"]
            ),
            .init(
                id: "accounts.advisor",
                target: .init(tab: .accounts, anchor: "accounts.advisor"),
                title: L10n.text("Советник Claude", "Claude advisor"),
                subtitle: L10n.text("Более сильная модель для сложных решений в Claude", "Stronger model Claude consults on difficult steps"),
                location: accounts,
                icon: "sparkles",
                keywords: ["советник", "advisor", "claude", "opus", "sonnet", "fable", "модель"]
            ),
            .init(
                id: "accounts.catalog",
                target: .init(tab: .accounts, anchor: "accounts.catalog", expandSection: "accounts.catalog"),
                title: L10n.text("Дополнительные агенты (каталог)", "Additional agents (catalog)"),
                subtitle: L10n.text("Список доступных и установленных агентов", "List of available and installed agents"),
                location: accounts,
                icon: "shippingbox",
                keywords: ["каталог", "catalog", "acp", "агенты", "agents", "установка", "install", "дополнительные"]
            ),
            .init(
                id: "browser.mychrome",
                target: .init(tab: .browser, anchor: "browser.mychrome"),
                title: L10n.text("Мой Chrome", "My Chrome"),
                subtitle: L10n.text("Подключение обычного Chrome с твоими вкладками и входами", "Connect your regular Chrome with your tabs and sign-ins"),
                location: browser,
                icon: "safari",
                keywords: ["мой chrome", "my chrome", "основной браузер", "main browser", "chrome", "хром", "расширение", "extension", "код", "вкладки", "профиль"]
            ),
            .init(
                id: "browser.agent",
                target: .init(tab: .browser, anchor: "browser.agent", expandSection: "browser.advanced"),
                title: L10n.text("Браузер агента", "Agent browser"),
                subtitle: L10n.text("Отдельный изолированный браузер и лимит открытых окон", "Isolated agent browser and simultaneous browser limit"),
                location: browser,
                icon: "globe",
                keywords: ["браузер", "browser", "агентный", "agent browser", "chrome", "devtools", "лимит", "limit", "окна", "совместимость"]
            ),
            .init(
                id: "advanced.folders",
                target: .init(tab: .advanced, advancedPanel: .folders, anchor: "advanced.folders"),
                title: L10n.text("Папки для всех проектов", "Folders for all projects"),
                subtitle: L10n.text("Общие папки, доступные агентам во всех проектах", "Shared folders accessible to agents across every project"),
                location: "\(advanced) → \(AdvancedSettings.Panel.folders.title)",
                icon: "folder.badge.plus",
                keywords: ["папки", "folders", "shared roots", "roots", "директории", "каталоги", "доступ", "все проекты", "all projects"]
            ),
            .init(
                id: "advanced.backlog",
                target: .init(tab: .advanced, advancedPanel: .backlog, anchor: "advanced.backlog"),
                title: L10n.text("Бэклог проектов", "Project backlog"),
                subtitle: L10n.text("Центральный хаб бэклога и автопоиск локальных задач", "Central backlog hub and local project backlog discovery"),
                location: "\(advanced) → \(AdvancedSettings.Panel.backlog.title)",
                icon: "checklist",
                keywords: ["бэклог", "backlog", "задачи", "tasks", "superwiki", "вики", "wiki", "хаб", "hub", "inbox", "todo"]
            ),
            .init(
                id: "advanced.mail",
                target: .init(tab: .advanced, advancedPanel: .mail, anchor: "advanced.mail"),
                title: L10n.text("Почта (IMAP/SMTP)", "Mail (IMAP/SMTP)"),
                subtitle: L10n.text("Почтовый коннектор для Gemini, Codex и Claude (пароль в Связке ключей)", "App-owned mail connector for Gemini, Codex and Claude (Keychain password)"),
                location: "\(advanced) → \(AdvancedSettings.Panel.mail.title)",
                icon: "envelope",
                keywords: ["почта", "mail", "email", "gmail", "imap", "smtp", "коннектор", "connector", "письма", "app password", "пароль приложения"]
            ),
            .init(
                id: "advanced.mobile",
                target: .init(tab: .advanced, advancedPanel: .mobile, anchor: "advanced.mobile"),
                title: L10n.text("Телефон и веб (мобильный доступ)", "Phone & web (mobile access)"),
                subtitle: L10n.text("Подключение iPhone, Supabase и push-уведомления", "iPhone access, Supabase sync, and push notifications"),
                location: "\(advanced) → \(AdvancedSettings.Panel.mobile.title)",
                icon: "iphone",
                keywords: ["телефон", "phone", "iphone", "мобильный", "mobile", "supabase", "облако", "cloud", "push", "пуши", "apns", "удаленный", "remote", "веб", "web"]
            ),
            .init(
                id: "advanced.permissions",
                target: .init(tab: .advanced, advancedPanel: .permissions, anchor: "advanced.permissions"),
                title: L10n.text("Журнал разрешений", "Permission log"),
                subtitle: L10n.text("История разрешённых, запрошенных и отклонённых действий", "History of allowed, asked, and denied agent actions"),
                location: "\(advanced) → \(AdvancedSettings.Panel.permissions.title)",
                icon: "lock.shield",
                keywords: ["журнал", "log", "разрешения", "permissions", "роли", "roles", "решения", "ledger", "аудит", "audit", "отклонено"]
            ),
            .init(
                id: "advanced.plugins",
                target: .init(tab: .advanced, advancedPanel: .plugins, anchor: "advanced.plugins"),
                title: L10n.text("Плагины", "Plugins"),
                subtitle: L10n.text("Необязательные обработчики запросов для Codex", "Optional request processors for Codex"),
                location: "\(advanced) → \(AdvancedSettings.Panel.plugins.title)",
                icon: "puzzlepiece.extension",
                keywords: ["плагины", "plugins", "codex", "маршрут", "route", "оптимизатор"]
            ),
            .init(
                id: "advanced.data",
                target: .init(tab: .advanced, advancedPanel: .system, anchor: "advanced.data"),
                title: L10n.text("Папка данных приложения", "App data folder"),
                subtitle: L10n.text("Открыть хранилище чатов и настроек Switchboard", "Open Switchboard’s chats and settings folder"),
                location: "\(advanced) → \(AdvancedSettings.Panel.system.title)",
                icon: "externaldrive",
                keywords: ["данные", "data", "папка", "folder", "хранилище", "storage", "база", "sqlite"]
            ),
            .init(
                id: "advanced.processes",
                target: .init(tab: .advanced, advancedPanel: .system, anchor: "advanced.processes"),
                title: L10n.text("Процессы завершённых чатов", "Processes of finished chats"),
                subtitle: L10n.text("Остановка оставшихся фоновых команд агентов", "Stop leftover background commands from finished chats"),
                location: "\(advanced) → \(AdvancedSettings.Panel.system.title)",
                icon: "cpu",
                keywords: ["процессы", "processes", "фоновые", "background", "orphan", "завершить", "убить", "kill"]
            ),
            .init(
                id: "advanced.about",
                target: .init(tab: .advanced, advancedPanel: .system, anchor: "advanced.about"),
                title: L10n.text("О приложении и версия", "About & version"),
                subtitle: L10n.text("Номер версии, коммит сборки и история изменений", "Version number, build commit, and changelog"),
                location: "\(advanced) → \(AdvancedSettings.Panel.system.title)",
                icon: "info.circle",
                keywords: ["о приложении", "about", "версия", "version", "сборка", "build", "коммит", "commit", "changelog", "изменения"]
            ),

            // Cross-window pointers to Project Settings
            .init(
                id: "project.cookies",
                target: nil,
                title: L10n.text("Сайты для импорта cookie", "Cookie import sites"),
                subtitle: L10n.text("Раздел «Браузер и вход» в настройках нужного проекта", "Browser & sign-in section in the project’s settings"),
                location: L10n.text("Настройки проекта → Браузер и вход", "Project Settings → Browser & sign-in"),
                icon: "globe",
                keywords: ["cookie", "cookies", "куки", "импорт", "import", "сайты", "вход", "сессия", "linkedin"],
                otherWindowHint: projectHint
            ),
            .init(
                id: "project.sandbox",
                target: nil,
                title: L10n.text("Песочница команд, наборы доступа, Keychain, прокси и домены", "Command sandbox, access sets, Keychain, proxy & domains"),
                subtitle: L10n.text("Раздел «Песочница команд» в настройках нужного проекта", "Command sandbox section in the project’s settings"),
                location: L10n.text("Настройки проекта → Песочница команд", "Project Settings → Command sandbox"),
                icon: "lock.square",
                keywords: ["песочница", "sandbox", "keychain", "связка ключей", "прокси", "proxy", "секреты", "secrets", "фантомный", "phantom", "домены", "domains", "наборы", "presets", "nono", ".env", "команды вне песочницы", "commands", "пароли"],
                otherWindowHint: projectHint
            ),
            .init(
                id: "project.roles",
                target: nil,
                title: L10n.text("Роли проекта и папки вне проекта", "Project roles & folders outside project"),
                subtitle: L10n.text("Раздел «Что можно агентам» в настройках нужного проекта", "What agents may do section in the project’s settings"),
                location: L10n.text("Настройки проекта → Что можно агентам", "Project Settings → What agents may do"),
                icon: "shield.lefthalf.filled",
                keywords: ["роль", "role", "разработчик", "developer", "редактор", "папки вне проекта", "outside project", "рутины", "расписание"],
                otherWindowHint: projectHint
            ),
            .init(
                id: "project.model",
                target: nil,
                title: L10n.text("Модель по умолчанию для проекта", "Default model for a project"),
                subtitle: L10n.text("Раздел «Модель» в настройках нужного проекта", "Model section in the project’s settings"),
                location: L10n.text("Настройки проекта → Модель", "Project Settings → Model"),
                icon: "cpu",
                keywords: ["модель", "model", "рассуждение", "reasoning", "effort", "умолчанию"],
                otherWindowHint: projectHint
            ),
            .init(
                id: "project.mcp",
                target: nil,
                title: L10n.text("MCP-серверы проекта", "Project MCP servers"),
                subtitle: L10n.text("Одобрение серверов из файла .mcp.json проекта", "Approve servers from the project’s .mcp.json file"),
                location: L10n.text("Настройки проекта → MCP-серверы", "Project Settings → MCP servers"),
                icon: "puzzlepiece.extension",
                keywords: ["mcp", ".mcp.json", "серверы", "servers", "инструменты", "tools"],
                otherWindowHint: projectHint
            )
        ]
    }
}

/// Search index for Project Settings (and cross-window hints for settings that live in App Settings).
enum ProjectSettingsCatalog {
    static func entries() -> [SettingsSearch.Entry<ProjectSettingsTarget>] {
        let roles = ProjectSettingsView.Pane.roles.title
        let model = ProjectSettingsView.Pane.model.title
        let sandbox = ProjectSettingsView.Pane.sandbox.title
        let expert = L10n.text("Экспертные настройки", "Expert settings")
        let browser = ProjectSettingsView.Pane.browser.title
        let phone = ProjectSettingsView.Pane.phone.title
        let mcp = ProjectSettingsView.Pane.advanced.title
        let appHint = L10n.text(
            "Находится в общих настройках приложения: Switchboard → Настройки (⌘,)",
            "Lives in App Settings: Switchboard → Settings (⌘,)"
        )

        return [
            .init(
                id: "roles.chat",
                target: .init(pane: .roles, anchor: "roles.chat"),
                title: L10n.text("Роль для новых чатов", "Role for new chats"),
                subtitle: L10n.text("Читатель, Редактор, Разработчик или Оператор", "Reader, Editor, Developer, or Operator"),
                location: roles,
                icon: "shield.lefthalf.filled",
                keywords: ["роль", "role", "права", "разработчик", "developer", "читатель", "reader", "редактор", "editor", "оператор", "operator", "что можно"]
            ),
            .init(
                id: "roles.addons",
                target: .init(pane: .roles, anchor: "roles.addons"),
                title: L10n.text("Дополнения к роли", "Role add-ons"),
                subtitle: L10n.text("Доступ к Мой Chrome, почте и коннекторам для чатов", "Allow My Chrome, mail, and connectors for chats"),
                location: roles,
                icon: "plus.circle",
                keywords: ["дополнения", "addons", "мой chrome", "my chrome", "почта", "mail", "коннекторы", "connectors"]
            ),
            .init(
                id: "roles.jobs",
                target: .init(pane: .roles, anchor: "roles.jobs"),
                title: L10n.text("Роль для заданий по расписанию", "Role for scheduled jobs"),
                subtitle: L10n.text("С какими правами запускаются рутины этого проекта", "Permissions used by scheduled routines in this project"),
                location: roles,
                icon: "clock",
                keywords: ["рутины", "routines", "задания", "jobs", "расписание", "schedule", "аудит", "audit"]
            ),
            .init(
                id: "roles.folders",
                target: .init(pane: .roles, anchor: "roles.folders", expandFolders: true),
                title: L10n.text("Папки вне проекта", "Folders outside the project"),
                subtitle: L10n.text("Дополнительные папки, к которым агент получает доступ без вопросов", "Extra folders agents can access without asking"),
                location: roles,
                icon: "folder.badge.plus",
                keywords: ["папки", "folders", "roots", "extra roots", "вне проекта", "outside", "директории", "запись", "writable", "доступ"]
            ),
            .init(
                id: "model.default",
                target: .init(pane: .model, anchor: "model.default"),
                title: L10n.text("Модель и уровень рассуждения", "Default model & reasoning"),
                subtitle: L10n.text("С какой моделью открывать новые чаты этого проекта", "Model and reasoning effort for new chats in this project"),
                location: model,
                icon: "cpu",
                keywords: ["модель", "model", "рассуждение", "reasoning", "effort", "codex", "claude", "gemini", "умолчанию"]
            ),
            .init(
                id: "sandbox.toggle",
                target: .init(pane: .sandbox, anchor: "sandbox.toggle"),
                title: L10n.text("Песочница команд", "Command sandbox"),
                subtitle: L10n.text("Включить или выключить изоляцию команд агента", "Turn agent command isolation on or off"),
                location: sandbox,
                icon: "lock.square",
                keywords: ["песочница", "sandbox", "изоляция", "безопасность", "граница", "boundary", "nono", "команды"]
            ),
            .init(
                id: "sandbox.env",
                target: .init(pane: .sandbox, anchor: "sandbox.env"),
                title: L10n.text("Чтение dev-файлов .env", "Read development .env files"),
                subtitle: L10n.text("Разрешить «Разработчику» читать .env, .env.local и .env.development*", "Allow Developer to read .env, .env.local, and .env.development*"),
                location: sandbox,
                icon: "doc.text",
                keywords: [".env", "env", "dev", "development", "переменные", "ключи", "секреты", "production"]
            ),
            .init(
                id: "sandbox.presets",
                target: .init(pane: .sandbox, anchor: "sandbox.presets"),
                title: L10n.text("Наборы доступа", "Access sets"),
                subtitle: L10n.text("Готовые наборы инструментов: GitHub, Swift, Node, Docker и др.", "Ready-made tool sets: GitHub, Swift, Node, Docker, and more"),
                location: sandbox,
                icon: "checklist",
                keywords: ["наборы", "sets", "presets", "addPresets", "github", "swift", "node", "docker", "vercel", "python", "homebrew", "apple-signing", "browsers"]
            ),
            .init(
                id: "sandbox.commands",
                target: .init(pane: .sandbox, anchor: "sandbox.commands", expandExpertSandbox: true),
                title: L10n.text("Команды вне песочницы", "Commands outside the sandbox"),
                subtitle: L10n.text("Доверенные префиксы команд без ограничений песочницы", "Trusted command prefixes allowed outside the sandbox"),
                location: "\(sandbox) → \(expert)",
                icon: "terminal",
                keywords: ["команды", "commands", "вне песочницы", "outside sandbox", "trusted", "доверенные", "addCommands", "экспертные", "expert", "shell"]
            ),
            .init(
                id: "sandbox.keychain",
                target: .init(pane: .sandbox, anchor: "sandbox.keychain", expandExpertSandbox: true),
                title: L10n.text("Записи Связки ключей (Keychain)", "Keychain items"),
                subtitle: L10n.text("Конкретные пароли из Keychain, доступные скриптам проекта", "Specific Keychain items project scripts may read"),
                location: "\(sandbox) → \(expert)",
                icon: "key",
                keywords: ["keychain", "связка ключей", "пароли", "секреты", "secrets", "security", "find-generic-password", "addKeychainItems", "токены", "экспертные", "expert"]
            ),
            .init(
                id: "sandbox.proxy",
                target: .init(pane: .sandbox, anchor: "sandbox.proxy", expandExpertSandbox: true),
                title: L10n.text("Секреты через защищённый прокси", "Secrets via protected proxy"),
                subtitle: L10n.text("Передача API-ключей на HTTPS-хост без раскрытия агенту", "Inject API keys to an HTTPS host without exposing them to the agent"),
                location: "\(sandbox) → \(expert)",
                icon: "shield.lefthalf.filled",
                keywords: ["прокси", "proxy", "секреты", "secrets", "фантомный", "phantom", "токен", "token", "nono", "api", "env", "экспертные", "expert"]
            ),
            .init(
                id: "sandbox.domains",
                target: .init(pane: .sandbox, anchor: "sandbox.domains", expandExpertSandbox: true),
                title: L10n.text("Разрешённые домены сети", "Allowed network domains"),
                subtitle: L10n.text("Ограничить выход в интернет указанными доменами", "Restrict outbound network access to listed domains"),
                location: "\(sandbox) → \(expert)",
                icon: "network",
                keywords: ["домены", "domains", "сеть", "network", "интернет", "internet", "whitelist", "nono", "экспертные", "expert"]
            ),
            .init(
                id: "browser.cookies",
                target: .init(pane: .browser, anchor: "browser.cookies"),
                title: L10n.text("Сайты для импорта cookie", "Cookie import sites"),
                subtitle: L10n.text("Домены, с которых рутины могут импортировать вход из Chrome", "Domains routines may import a Chrome sign-in from"),
                location: browser,
                icon: "globe",
                keywords: ["cookie", "cookies", "куки", "импорт", "import", "вход", "сессия", "chrome", "браузер", "сайты", "домены", "linkedin"]
            ),
            .init(
                id: "browser.profiles",
                target: .init(pane: .browser, anchor: "browser.profiles"),
                title: L10n.text("Сохранённые профили браузера", "Saved browser profiles"),
                subtitle: L10n.text("Список профилей браузера агента в этом проекте", "Agent browser profiles saved in this project"),
                location: browser,
                icon: "person.2",
                keywords: ["профили", "profiles", "браузер", "browser", "chrome", "сессия"]
            ),
            .init(
                id: "phone.show",
                target: .init(pane: .phone, anchor: "phone.show"),
                title: L10n.text("Показывать проект на телефоне", "Show project on the phone"),
                subtitle: L10n.text("Видимость чатов этого проекта в мобильном доступе", "Include this project’s chats in mobile access"),
                location: phone,
                icon: "iphone",
                keywords: ["телефон", "phone", "iphone", "мобильный", "mobile", "supabase", "облако", "удаленный"]
            ),
            .init(
                id: "mcp.servers",
                target: .init(pane: .advanced, anchor: "mcp.servers"),
                title: L10n.text("MCP-серверы проекта", "Project MCP servers"),
                subtitle: L10n.text("Одобрение серверов из файла .mcp.json этого проекта", "Approve servers from this project’s .mcp.json"),
                location: mcp,
                icon: "puzzlepiece.extension",
                keywords: ["mcp", ".mcp.json", "серверы", "servers", "инструменты", "tools", "дополнительно", "advanced"]
            ),

            // Cross-window pointers to App Settings
            .init(
                id: "app.sound",
                target: nil,
                title: L10n.text("Звук и уведомления", "Sound & notifications"),
                subtitle: L10n.text("Уведомления macOS, звук сигнала и Telegram", "macOS banners, chime sound, and Telegram"),
                location: L10n.text("Настройки приложения → Уведомления", "App Settings → Notifications"),
                icon: "bell.badge",
                keywords: ["звук", "sound", "уведомления", "notifications", "telegram", "телеграм", "audio"],
                otherWindowHint: appHint
            ),
            .init(
                id: "app.appearance",
                target: nil,
                title: L10n.text("Язык, тема, масштаб и редактор", "Language, theme, scale & editor"),
                subtitle: L10n.text("Общие настройки вида и поведения Switchboard", "General appearance and behavior settings"),
                location: L10n.text("Настройки приложения → Основные", "App Settings → General"),
                icon: "gearshape",
                keywords: ["язык", "language", "тема", "theme", "масштаб", "zoom", "редактор", "editor", "голос", "диктовка", "нотч", "сон"],
                otherWindowHint: appHint
            ),
            .init(
                id: "app.sharedFolders",
                target: nil,
                title: L10n.text("Папки для всех проектов", "Folders for all projects"),
                subtitle: L10n.text("Общие папки, действующие сразу во всех проектах", "Shared folders applied to every project at once"),
                location: L10n.text("Настройки приложения → Дополнительно → Папки для всех проектов", "App Settings → Advanced → Folders for all projects"),
                icon: "folder.badge.plus",
                keywords: ["папки для всех", "shared roots", "все проекты", "all projects"],
                otherWindowHint: appHint
            ),
            .init(
                id: "app.accounts",
                target: nil,
                title: L10n.text("Аккаунты агентов и Мой Chrome", "Agent accounts & My Chrome"),
                subtitle: L10n.text("Вход в Codex/Claude/Gemini и подключение обычного Chrome", "Codex/Claude/Gemini sign-in and regular Chrome pairing"),
                location: L10n.text("Настройки приложения → Аккаунты / Браузер", "App Settings → Accounts / Browser"),
                icon: "person.crop.circle",
                keywords: ["аккаунт", "account", "вход", "login", "советник", "advisor", "мой chrome", "my chrome", "расширение", "extension"],
                otherWindowHint: appHint
            )
        ]
    }
}

/// Shared search results view using `SidebarHover` and `SidebarRowBackground` (no hover animations).
struct SettingsSearchResultsList<Target: Hashable>: View {
    let query: String
    let result: SettingsSearch.Result<Target>
    let onSelect: (Target) -> Void
    @State private var hover = SidebarHover()

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: .ui(12)) {
                if result.isEmpty {
                    VStack(alignment: .leading, spacing: .ui(6)) {
                        Text(L10n.text("Ничего не найдено по запросу «\(query)»", "No settings found for “\(query)”"))
                            .font(.ui(.callout).weight(.medium))
                            .foregroundStyle(DeskPalette.ink)
                        Text(L10n.text("Попробуй другие слова: звук, папки, cookie, keychain, телефон, модель, браузер.",
                                       "Try keywords like sound, folders, cookie, keychain, phone, model, or browser."))
                            .font(.ui(.caption))
                            .foregroundStyle(DeskPalette.muted)
                    }
                    .padding(.ui(16))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DeskPalette.surface, in: RoundedRectangle(cornerRadius: .ui(12), style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: .ui(12), style: .continuous)
                        .strokeBorder(DeskPalette.border, lineWidth: 1))
                } else {
                    if !result.local.isEmpty {
                        VStack(alignment: .leading, spacing: .ui(4)) {
                            ForEach(result.local) { entry in
                                if let target = entry.target {
                                    SettingsSearchRow(entry: entry, hover: hover) {
                                        onSelect(target)
                                    }
                                }
                            }
                        }
                        .padding(.ui(6))
                        .background(DeskPalette.surface, in: RoundedRectangle(cornerRadius: .ui(12), style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: .ui(12), style: .continuous)
                            .strokeBorder(DeskPalette.border, lineWidth: 1))
                    }

                    if !result.otherWindow.isEmpty {
                        VStack(alignment: .leading, spacing: .ui(6)) {
                            Text(L10n.text("В другом окне настроек", "In the other settings window"))
                                .font(.ui(.caption).weight(.semibold))
                                .foregroundStyle(DeskPalette.muted)
                                .padding(.horizontal, .ui(4))
                            VStack(alignment: .leading, spacing: .ui(6)) {
                                ForEach(result.otherWindow) { entry in
                                    HStack(alignment: .top, spacing: .ui(10)) {
                                        Image(systemName: entry.icon)
                                            .font(.ui(size: 13, weight: .medium))
                                            .foregroundStyle(DeskPalette.muted)
                                            .frame(width: .ui(20), height: .ui(20))
                                        VStack(alignment: .leading, spacing: .ui(2)) {
                                            Text(entry.title)
                                                .font(.ui(.callout).weight(.medium))
                                                .foregroundStyle(DeskPalette.ink)
                                            Text(entry.location)
                                                .font(.ui(.caption))
                                                .foregroundStyle(DeskPalette.accentDeep)
                                            if let hint = entry.otherWindowHint {
                                                Text(hint)
                                                    .font(.ui(.caption))
                                                    .foregroundStyle(DeskPalette.muted)
                                            }
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.ui(10))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(DeskPalette.subtle, in: RoundedRectangle(cornerRadius: .ui(10), style: .continuous))
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.ui(20))
        }
        .background(DeskPalette.canvas)
    }
}

private struct SettingsSearchRow<Target: Hashable>: View {
    let entry: SettingsSearch.Entry<Target>
    let hover: SidebarHover
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: .ui(10)) {
                Image(systemName: entry.icon)
                    .font(.ui(size: 13, weight: .medium))
                    .foregroundStyle(DeskPalette.accentDeep)
                    .frame(width: .ui(22), height: .ui(22))
                    .background(DeskPalette.accentWash, in: RoundedRectangle(cornerRadius: .ui(6), style: .continuous))
                VStack(alignment: .leading, spacing: .ui(2)) {
                    HStack(spacing: .ui(6)) {
                        Text(entry.title)
                            .font(.ui(.callout).weight(.semibold))
                            .foregroundStyle(DeskPalette.ink)
                            .lineLimit(1)
                        Spacer(minLength: .ui(8))
                        Text(entry.location)
                            .font(.ui(.caption))
                            .foregroundStyle(DeskPalette.muted)
                            .lineLimit(1)
                    }
                    Text(entry.subtitle)
                        .font(.ui(.caption))
                        .foregroundStyle(DeskPalette.inkSoft)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                Image(systemName: "chevron.right")
                    .font(.ui(size: 10, weight: .semibold))
                    .foregroundStyle(DeskPalette.muted)
            }
            .padding(.horizontal, .ui(10))
            .padding(.vertical, .ui(8))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SidebarRowBackground(hover: hover, rowID: entry.id, base: .clear))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .onHover { hover.set(entry.id, inside: $0) }
        .pointingHandCursor()
        .accessibilityLabel("\(entry.title), \(entry.location)")
    }
}

/// Marks a settings card or block as a scroll + brief focus-ring target when jumped to from search.
struct SettingsAnchorHighlight: ViewModifier {
    let anchor: String
    let highlighted: String?
    var cornerRadius: CGFloat = 12
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let active = highlighted == anchor
        content
            .id(anchor)
            .overlay(
                RoundedRectangle(cornerRadius: .ui(cornerRadius), style: .continuous)
                    .strokeBorder(DeskPalette.accent, lineWidth: 2)
                    .opacity(active ? 1 : 0)
                    .allowsHitTesting(false)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: active)
            )
    }
}

extension View {
    func settingsAnchor(_ anchor: String, highlighted: String?, cornerRadius: CGFloat = 12) -> some View {
        modifier(SettingsAnchorHighlight(anchor: anchor, highlighted: highlighted, cornerRadius: cornerRadius))
    }
}
