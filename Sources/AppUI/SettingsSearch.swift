import AppCore
import AppTranscript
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
        sshCount: Int,
        domainsText: String
    ) -> Int {
        nonEmptyLines(commandsText).count
            + max(0, keychainCount)
            + max(0, proxyCount)
            + max(0, sshCount)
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
                id: "general.codingWorker",
                target: .init(tab: .general, anchor: "general.codingWorker"),
                title: L10n.text("Кодер Claude для Gemini", "Claude coding worker for Gemini"),
                subtitle: L10n.text("Делегирование сложного кода из Antigravity в Claude CLI (Opus)", "Delegate complex coding from Antigravity to Claude CLI (Opus)"),
                location: general,
                icon: "hammer",
                keywords: ["кодер", "worker", "opus", "claude", "gemini", "antigravity", "делегирование", "subagent", "подагент", "max-turns"]
            ),
            .init(
                id: "general.visualTaskRouting",
                target: .init(tab: .general, anchor: "general.visualTaskRouting"),
                title: L10n.text("Маршрутизация визуальных задач", "Visual task routing"),
                subtitle: L10n.text("Направлять изображения, макеты и UI-редизайн в Claude", "Route images, visual mockups, and UI redesign to Claude"),
                location: general,
                icon: "paintpalette",
                keywords: ["визуал", "редизайн", "дизайн", "макет", "изображение", "картинка", "ui", "visual", "redesign", "design", "mockup", "image", "claude", "opus", "маршрутизация", "routing", "координатор", "автономия", "antigravity"]
            ),
            .init(
                id: "general.coordinatorAutonomy",
                target: .init(tab: .general, anchor: "general.coordinatorAutonomy"),
                title: L10n.text("Автономия координатора", "Coordinator autonomy"),
                subtitle: L10n.text("Тихие сводки и продолжение зависших чатов (по умолчанию выключено)", "Silent digests and continuing stuck chats (off by default)"),
                location: general,
                icon: "person.2.wave.2",
                keywords: ["координатор", "coordinator", "автономия", "autonomy", "сводка", "digest", "зависание", "stall", "сбой", "failure", "разбор", "wakeup", "рубильник", "kill switch", "бюджет", "budget", "запросы доступа", "access requests", "пробный", "trial", "боевой", "live", "запуск задач", "launch tasks", "план", "plan", "хендофф", "handoff"]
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
                id: "notifications.macos",
                target: .init(tab: .notifications, anchor: "notifications.macos"),
                title: L10n.text("Уведомления macOS", "macOS notifications"),
                subtitle: L10n.text("Системные баннеры, когда чат ждёт ответа", "System banners when a chat needs your input"),
                location: notifications,
                icon: "bell.badge",
                keywords: ["уведомления", "notifications", "macos", "баннеры", "alerts", "оповещения", "разрешить"]
            ),
            .init(
                id: "accounts.signin",
                target: .init(tab: .accounts, anchor: "accounts.signin"),
                title: L10n.text("Аккаунты агентов (Codex, Claude, Antigravity)", "Agent accounts (Codex, Claude, Antigravity)"),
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
                subtitle: L10n.text("Почтовый коннектор для Antigravity, Codex и Claude (пароль в Связке ключей)", "App-owned mail connector for Antigravity, Codex and Claude (Keychain password)"),
                location: "\(advanced) → \(AdvancedSettings.Panel.mail.title)",
                icon: "envelope",
                keywords: ["почта", "mail", "email", "gmail", "imap", "smtp", "коннектор", "connector", "письма", "app password", "пароль приложения"]
            ),
            .init(
                id: "advanced.mobile",
                target: .init(tab: .advanced, advancedPanel: .mobile, anchor: "advanced.mobile"),
                title: L10n.text("Телефон и веб (мобильный доступ)", "Phone & web (mobile access)"),
                subtitle: L10n.text("Подключение веб-клиента, Supabase и Web Push", "Web client access, Supabase sync, and Web Push"),
                location: "\(advanced) → \(AdvancedSettings.Panel.mobile.title)",
                icon: "iphone",
                keywords: ["телефон", "phone", "мобильный", "mobile", "supabase", "облако", "cloud", "push", "пуши", "удаленный", "remote", "веб", "web"]
            ),
            .init(
                id: "advanced.directRemote",
                target: .init(tab: .advanced, advancedPanel: .mobile, anchor: "advanced.directRemote"),
                title: L10n.text("Прямой Tailscale (MacBook)", "Direct Tailscale (MacBook)"),
                subtitle: L10n.text("Доступ с MacBook через Tailscale: порт, код подключения, браузеры и Bridge",
                                    "Access from a MacBook over Tailscale: port, pairing code, browsers and Bridge"),
                location: "\(advanced) → \(AdvancedSettings.Panel.mobile.title)",
                icon: "laptopcomputer",
                keywords: ["tailscale", "macbook", "direct", "прямой", "bridge", "мост", "ssh", "pair", "код", "code", "funnel"]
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
                id: "advanced.data",
                target: .init(tab: .advanced, advancedPanel: .system, anchor: "advanced.data"),
                title: L10n.text("Папка данных приложения", "App data folder"),
                subtitle: L10n.text("Открыть хранилище чатов и настроек Switchboard", "Open Switchboard’s chats and settings folder"),
                location: "\(advanced) → \(AdvancedSettings.Panel.system.title)",
                icon: "externaldrive",
                keywords: ["данные", "data", "папка", "folder", "хранилище", "storage", "база", "sqlite"]
            ),
            .init(
                id: "advanced.backups",
                target: .init(tab: .advanced, advancedPanel: .system, anchor: "advanced.backups"),
                title: L10n.text("Резервные копии", "Backups"),
                subtitle: L10n.text("Ночные дампы, Google Drive или S3 / R2, ключ восстановления", "Nightly backups, Google Drive or S3 / R2, recovery key"),
                location: "\(advanced) → \(AdvancedSettings.Panel.system.title)",
                icon: "externaldrive.badge.timemachine",
                keywords: ["бэкап", "backup", "дамп", "копия", "google drive", "rclone", "s3", "r2", "облако", "cloud", "ключ восстановления", "recovery key", "восстановление", "restore"]
            ),
            .init(
                id: "advanced.cold-offload",
                target: .init(tab: .advanced, advancedPanel: .system, anchor: "advanced.backups"),
                title: L10n.text("Выгрузка старых сессий", "Storage offload"),
                subtitle: L10n.text("Файлы сессий старых чатов в Google Drive, освобождённое место", "Session files of old chats in Google Drive, freed space"),
                location: "\(advanced) → \(AdvancedSettings.Panel.system.title)",
                icon: "icloud.and.arrow.up",
                keywords: ["выгрузка", "offload", "старые чаты", "old chats", "сессии", "sessions", "место на диске", "disk space", "google drive", "cold"]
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
                title: L10n.text("Песочница команд, наборы доступа, Keychain, SSH, прокси и домены", "Command sandbox, access sets, Keychain, SSH, proxy & domains"),
                subtitle: L10n.text("Раздел «Песочница команд» в настройках нужного проекта", "Command sandbox section in the project’s settings"),
                location: L10n.text("Настройки проекта → Песочница команд", "Project Settings → Command sandbox"),
                icon: "lock.square",
                keywords: ["песочница", "sandbox", "ssh", "keychain", "связка ключей", "прокси", "proxy", "секреты", "secrets", "фантомный", "phantom", "домены", "domains", "наборы", "presets", "nono", ".env", "команды вне песочницы", "commands", "пароли"],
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
            ),
            .init(
                id: "project.memory",
                target: nil,
                title: L10n.text("Семантическая память (funes)", "Semantic memory (funes)"),
                subtitle: L10n.text("Группа, в которой проект ищет по прошлым чатам", "The group whose past chats the project searches"),
                location: L10n.text("Настройки проекта → MCP-серверы", "Project Settings → MCP servers"),
                icon: "brain.head.profile",
                keywords: ["память", "memory", "funes", "семантика", "semantic", "recall", "скоуп", "scope", "группа", "group"],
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
                id: "model.codingWorker",
                target: .init(pane: .model, anchor: "model.codingWorker"),
                title: L10n.text("Кодер Claude для Gemini", "Claude coding worker for Gemini"),
                subtitle: L10n.text("Переопределение делегирования кода в Claude CLI для этого проекта", "Per-project override for delegating coding to Claude CLI"),
                location: model,
                icon: "hammer",
                keywords: ["кодер", "worker", "opus", "claude", "gemini", "antigravity", "делегирование", "subagent", "подагент"]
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
                id: "sandbox.ssh",
                target: .init(pane: .sandbox, anchor: "sandbox.ssh", expandExpertSandbox: true),
                title: L10n.text("SSH-цели", "SSH targets"),
                subtitle: L10n.text("Серверы, на которых чат с SSH-доступом может выполнять команды", "Servers where a chat with SSH access can run commands"),
                location: "\(sandbox) → \(expert)",
                icon: "terminal",
                keywords: ["ssh", "rsync", "сервер", "server", "host", "хост", "known_hosts", "id_ed25519", "remote", "удалённый", "экспертные", "expert"]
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
                id: "overview.module",
                target: .init(pane: .overview, anchor: "overview.module"),
                title: L10n.text("Модуль обзора", "Overview module"),
                subtitle: L10n.text("Карточки, показатели и рутины проекта на странице «Обзор»", "The project's cards, metrics and routines on the Overview page"),
                location: ProjectSettingsView.Pane.overview.title,
                icon: "tray.full",
                keywords: ["обзор", "overview", "карточки", "cards", "рутины", "routines", "overview.json", "модуль", "module"]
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
            .init(
                id: "mcp.memory",
                target: .init(pane: .advanced, anchor: "mcp.memory"),
                title: L10n.text("Семантическая память (funes)", "Semantic memory (funes)"),
                subtitle: L10n.text("Группа, в которой проект ищет по прошлым чатам", "The group whose past chats the project searches"),
                location: mcp,
                icon: "brain.head.profile",
                keywords: ["память", "memory", "funes", "семантика", "semantic", "recall", "скоуп", "scope", "группа", "group"]
            ),

            // Cross-window pointers to App Settings
            .init(
                id: "app.notifications",
                target: nil,
                title: L10n.text("Уведомления", "Notifications"),
                subtitle: L10n.text("Уведомления macOS", "macOS banners"),
                location: L10n.text("Настройки приложения → Уведомления", "App Settings → Notifications"),
                icon: "bell.badge",
                keywords: ["уведомления", "notifications", "macos", "баннеры", "alerts"],
                otherWindowHint: appHint
            ),
            .init(
                id: "app.appearance",
                target: nil,
                title: L10n.text("Язык, тема, масштаб и редактор", "Language, theme, scale & editor"),
                subtitle: L10n.text("Общие настройки вида и поведения Switchboard", "General appearance and behavior settings"),
                location: L10n.text("Настройки приложения → Основные", "App Settings → General"),
                icon: "gearshape",
                keywords: ["язык", "language", "тема", "theme", "масштаб", "zoom", "редактор", "editor", "голос", "диктовка", "сон"],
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
                subtitle: L10n.text("Вход в Codex/Claude/Antigravity и подключение обычного Chrome", "Codex/Claude/Antigravity sign-in and regular Chrome pairing"),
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
                            .foregroundStyle(AppPalette.ink)
                        Text(L10n.text("Попробуй другие слова: звук, папки, cookie, keychain, телефон, модель, браузер.",
                                       "Try keywords like sound, folders, cookie, keychain, phone, model, or browser."))
                            .font(.ui(.caption))
                            .foregroundStyle(AppPalette.muted)
                    }
                    .padding(.ui(16))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: .ui(12), style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: .ui(12), style: .continuous)
                        .strokeBorder(AppPalette.border, lineWidth: 1))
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
                        .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: .ui(12), style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: .ui(12), style: .continuous)
                            .strokeBorder(AppPalette.border, lineWidth: 1))
                    }

                    if !result.otherWindow.isEmpty {
                        VStack(alignment: .leading, spacing: .ui(6)) {
                            Text(L10n.text("В другом окне настроек", "In the other settings window"))
                                .font(.ui(.caption).weight(.semibold))
                                .foregroundStyle(AppPalette.muted)
                                .padding(.horizontal, .ui(4))
                            VStack(alignment: .leading, spacing: .ui(6)) {
                                ForEach(result.otherWindow) { entry in
                                    HStack(alignment: .top, spacing: .ui(10)) {
                                        Image(systemName: entry.icon)
                                            .font(.ui(size: 13, weight: .medium))
                                            .foregroundStyle(AppPalette.muted)
                                            .frame(width: .ui(20), height: .ui(20))
                                        VStack(alignment: .leading, spacing: .ui(2)) {
                                            Text(entry.title)
                                                .font(.ui(.callout).weight(.medium))
                                                .foregroundStyle(AppPalette.ink)
                                            Text(entry.location)
                                                .font(.ui(.caption))
                                                .foregroundStyle(AppPalette.accentDeep)
                                            if let hint = entry.otherWindowHint {
                                                Text(hint)
                                                    .font(.ui(.caption))
                                                    .foregroundStyle(AppPalette.muted)
                                            }
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.ui(10))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: .ui(10), style: .continuous))
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.ui(20))
        }
        .background(AppPalette.canvas)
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
                    .foregroundStyle(AppPalette.accentDeep)
                    .frame(width: .ui(22), height: .ui(22))
                    .background(AppPalette.accentWash, in: RoundedRectangle(cornerRadius: .ui(6), style: .continuous))
                VStack(alignment: .leading, spacing: .ui(2)) {
                    HStack(spacing: .ui(6)) {
                        Text(entry.title)
                            .font(.ui(.callout).weight(.semibold))
                            .foregroundStyle(AppPalette.ink)
                            .lineLimit(1)
                        Spacer(minLength: .ui(8))
                        Text(entry.location)
                            .font(.ui(.caption))
                            .foregroundStyle(AppPalette.muted)
                            .lineLimit(1)
                    }
                    Text(entry.subtitle)
                        .font(.ui(.caption))
                        .foregroundStyle(AppPalette.inkSoft)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                Image(systemName: "chevron.right")
                    .font(.ui(size: 10, weight: .semibold))
                    .foregroundStyle(AppPalette.muted)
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
                    .strokeBorder(AppPalette.accent, lineWidth: 2)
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
