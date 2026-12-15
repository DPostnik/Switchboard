import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct MobileSettings: View {
    @ObservedObject var model: MobileModel
    @Binding var language: AppLanguage
    @Environment(\.dismiss) private var dismiss
    @Environment(\.mobilePalette) private var palette
    private let themeStore = MobileThemeStore.shared

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(MobileThemePreference.allCases) { option in
                        let selected = themeStore.preference == option
                        Button {
                            themeStore.set(option)
                        } label: {
                            HStack(spacing: 12) {
                                MobileThemeSwatches(preference: option, size: 14)
                                    .frame(width: 36, alignment: .leading)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(option.title)
                                        .font(.body.weight(selected ? .semibold : .regular))
                                        .foregroundStyle(palette.ink)
                                    Text(option.summary)
                                        .font(.caption)
                                        .foregroundStyle(palette.muted)
                                }
                                Spacer(minLength: 8)
                                if selected {
                                    Image(systemName: "checkmark")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(palette.accentDeep)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(palette.surface)
                        .listRowSeparatorTint(palette.border)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier("theme-option-" + option.rawValue)
                    }
                } header: {
                    Text(L10n.text("Тема оформления", "Appearance"))
                } footer: {
                    Text(L10n.text("Переключается сразу, как на Mac и в веб-версии.", "Applies immediately, matching Switchboard on Mac and Web."))
                }
                Section {
                    Picker(selection: $language) {
                        ForEach(AppLanguage.allCases, id: \.self) { Text($0.nativeName).tag($0) }
                    } label: {
                        Label("Язык / Language", systemImage: "globe")
                    }.accessibilityIdentifier("language-picker")
                        .listRowBackground(palette.surface)
                } header: {
                    Text(L10n.text("Язык", "Language"))
                } footer: {
                    Text(L10n.text("Меняется сразу. Твои сообщения и ответы агентов не переводятся.", "Changes right away. Your messages and agent answers are not translated."))
                }
                Section {
                    Toggle(L10n.text("Уведомления", "Notifications"), isOn: Binding(get: { model.pushEnabled }, set: { value in
                        Task { await model.setPushEnabled(value) }
                    })).disabled(model.pushChanging).accessibilityIdentifier("push-toggle")
                        .listRowBackground(palette.surface)
                        .listRowSeparatorTint(palette.border)
                    Text(model.pushState.text).font(.footnote).foregroundStyle(palette.muted).accessibilityIdentifier("push-status")
                        .listRowBackground(palette.surface)
                        .listRowSeparatorTint(palette.border)
                    if model.pushState == .denied {
                        Link(L10n.text("Открыть настройки iOS", "Open iOS Settings"), destination: URL(string: UIApplication.openSettingsURLString)!)
                            .listRowBackground(palette.surface)
                    }
                } header: {
                    Text(L10n.text("Уведомления", "Notifications"))
                } footer: {
                    Text(L10n.text("Mac отправляет уведомления, пока Switchboard запущен и подключён к сети. Настройки текста и отправки находятся на Mac.", "Your Mac sends notifications while Switchboard is running and online. Configure text and delivery on the Mac."))
                }
                Section {
                    Label(L10n.text("Последние \(WebChats.phoneMessageLimit) сообщений целиком", "The latest \(WebChats.phoneMessageLimit) messages in full"), systemImage: "clock.arrow.circlepath")
                        .listRowBackground(palette.surface)
                } header: {
                    Text(L10n.text("История", "History"))
                } footer: {
                    Text(L10n.text("Чат открывается на последних 20 сообщениях; кнопка над ними показывает более ранние. Сообщения показаны целиком. Вся история остаётся на Mac. Файл проекта из ответа открывается нажатием на его путь.", "A chat opens at its latest 20 messages; the button above them shows earlier ones. Messages are shown in full. The whole history stays on your Mac. Tap a project file path in an answer to open the file."))
                }
                if model.signedIn {
                    ForEach(model.devices) { device in MobileRestartSection(model: model, device: device, showsName: model.devices.count > 1) }
                    Section {
                        Button(L10n.text("Выйти из аккаунта", "Sign out"), role: .destructive) { Task { await model.signOut(); dismiss() } }
                            .listRowBackground(palette.surface)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(palette.sidebar)
            .toolbarBackground(palette.sidebar, for: .navigationBar)
            .navigationTitle(L10n.text("Настройки", "Settings")).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(L10n.text("Готово", "Done")) { dismiss() } } }
        }
    }
}

/// Restarts Switchboard on one Mac the way its menu's "Restart after tasks finish" does.
struct MobileRestartSection: View {
    @ObservedObject var model: MobileModel
    let device: RemoteDevice
    let showsName: Bool
    @State private var confirming = false
    @Environment(\.mobilePalette) private var palette
    var body: some View {
        let key = MobileModel.restartKey(device: device.id)
        let latest = model.latestRestart(device: device.id)
        let waiting = latest.map { ["pending", "claimed"].contains($0.status) } == true
        Section {
            Button {
                confirming = true
            } label: {
                HStack {
                    Label(L10n.text("Перезапустить Switchboard", "Restart Switchboard"), systemImage: "arrow.clockwise")
                    Spacer()
                    if model.isSending(key) { ProgressView() }
                }
            }
            .listRowBackground(palette.surface)
            .listRowSeparatorTint(palette.border)
            .disabled(model.isSending(key) || waiting || device.snapshot.projects.isEmpty)
            .accessibilityIdentifier("restart-mac")
            .confirmationDialog(L10n.text("Перезапустить Switchboard на Mac?", "Restart Switchboard on the Mac?"), isPresented: $confirming, titleVisibility: .visible) {
                Button(L10n.text("Перезапустить", "Restart")) { Task { await model.requestRestart(device: device) } }
            } message: {
                Text(L10n.text("Mac перезапустит приложение, когда все чаты закончат работу. Пока он перезапускается, связи с ним нет.", "The Mac restarts the app once every chat has finished. While it restarts, the Mac is unreachable."))
            }
            if let latest {
                Text(MobileText.command(latest.status, kind: latest.kind)).font(.footnote).foregroundStyle(palette.muted)
                    .listRowBackground(palette.surface)
                    .accessibilityIdentifier("restart-status")
            }
            if let error = model.chatErrors[key] {
                Label(error, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(palette.problem)
                    .listRowBackground(palette.surface)
            }
        } header: {
            Text(showsName ? "Mac · " + device.name : "Mac")
        } footer: {
            Text(L10n.text("Как «Перезапустить после завершения задач» в меню Switchboard на Mac. Отменить ожидающий перезапуск можно там же.", "Same as \"Restart after tasks finish\" in the Switchboard menu on the Mac. A pending restart can be cancelled there."))
        }
    }
}

struct MobileOptionsSection: View {
    @Binding var options: RemoteChatOptions
    let models: [RemoteModelOption]
    let projectAccess: RemoteAccessMode
    /// Hosts that publish roles get `MobileRoleSection` instead of the legacy access picker.
    var showsAccess = true
    @Environment(\.mobilePalette) private var palette
    var body: some View {
        Section {
            Picker(L10n.text("Модель", "Model"), selection: $options.model) {
                if !models.contains(where: { $0.id == options.model }) {
                    Text(options.model.isEmpty ? L10n.text("Недоступна", "Unavailable") : options.model).tag(options.model)
                }
                // Models tagged with agents are grouped, so the choice shows which agent runs the chat.
                let agents = models.reduce(into: [String]()) { if !$0.contains($1.agentTitle) { $0.append($1.agentTitle) } }
                if models.contains(where: { $0.agent != nil }) {
                    ForEach(agents, id: \.self) { agent in
                        Section(agent) { ForEach(models.filter { $0.agentTitle == agent }) { Text($0.name).tag($0.id) } }
                    }
                } else {
                    ForEach(models) { Text($0.name).tag($0.id) }
                }
            }
            .listRowBackground(palette.surface)
            .listRowSeparatorTint(palette.border)
            .accessibilityIdentifier("chat-model")
            .onChange(of: options.model) { _, nextID in
                guard let next = models.first(where: { $0.id == nextID }) else { return }
                let efforts = next.efforts ?? []
                if efforts.isEmpty {
                    options.effort = nil
                } else if let current = options.effort, !efforts.contains(current) {
                    options.effort = next.defaultEffort ?? efforts.first
                }
            }
            if let selectedModel = models.first(where: { $0.id == options.model }),
               let efforts = selectedModel.efforts, !efforts.isEmpty {
                let currentEffort = options.effort ?? selectedModel.defaultEffort ?? efforts[0]
                let allEfforts = efforts.contains(currentEffort) ? efforts : efforts + [currentEffort]
                Picker(L10n.text("Рассуждение", "Reasoning"), selection: Binding(
                    get: { currentEffort },
                    set: { options.effort = $0 }
                )) {
                    ForEach(allEfforts, id: \.self) { level in
                        Text(AgentConfigOption.effortName(level)).tag(level)
                    }
                }
                .listRowBackground(palette.surface)
                .listRowSeparatorTint(palette.border)
                .accessibilityIdentifier("chat-effort")
            }
            if let selectedModel = models.first(where: { $0.id == options.model && $0.agent != nil }) {
                let agent = selectedModel.agentTitle
                HStack(spacing: 6) {
                    if let provider = MobileProviderKind.resolve(agent: selectedModel.agent, modelID: selectedModel.id, modelName: selectedModel.name) {
                        MobileProviderIcon(provider: provider, size: 12, tinted: true)
                    }
                    Text(L10n.text("Агент: \(agent)", "Agent: \(agent)")).font(.footnote).foregroundStyle(palette.muted)
                        .accessibilityIdentifier("chat-agent")
                }
                .listRowBackground(palette.surface)
                .listRowSeparatorTint(palette.border)
            }
            if showsAccess {
                Picker(L10n.text("Доступ к системе", "System access"), selection: Binding(
                    get: { options.access?.rawValue ?? "" }, set: { options.access = RemoteAccessMode(rawValue: $0) })) {
                    Text(L10n.text("По умолчанию проекта", "Project default") + ": " + projectAccess.title).tag("")
                    ForEach(RemoteAccessMode.allCases, id: \.self) { Text($0.title).tag($0.rawValue) }
                }
                .listRowBackground(palette.surface)
                .listRowSeparatorTint(palette.border)
                .accessibilityIdentifier("chat-access")
            }
            if showsAccess && (options.access ?? projectAccess) == .fullAccess {
                Text(L10n.text("Команды, файлы и сеть доступны без подтверждений агента.", "Commands, files and network access are allowed without agent approvals."))
                    .font(.footnote).foregroundStyle(palette.muted)
                    .listRowBackground(palette.surface)
            }
        } header: {
            Text(L10n.text("Настройки чата", "Chat settings"))
        }
    }
}

/// Role and add-ons, for hosts that publish them. The host lists the roles the phone may choose, in order of reach;
/// add-ons follow `RemoteChatSettings.addOnChoices`: on only within the project default, off always.
struct MobileRoleSection: View {
    @Binding var options: RemoteChatOptions
    /// The settings the choice starts from: a chat's published settings, or the project's for a new chat.
    let settings: RemoteChatSettings
    /// Add-ons the project default grants (the project's published list); nil for a new chat, whose list holds only those.
    var granted: [String]?
    /// New chat: add-ons left equal to the project default stay unset, so the chat follows the project.
    var followsProject = false
    @Environment(\.mobilePalette) private var palette
    static func shows(_ settings: RemoteChatSettings) -> Bool { !(settings.roles ?? []).isEmpty || !(settings.addOns ?? []).isEmpty }
    var body: some View {
        let roles = settings.roles ?? []
        let projectName = roles.first { $0.id == settings.projectRole }?.name
        let selected = options.addOns ?? (followsProject ? settings.projectAddOns ?? [] : [])
        let choices = settings.addOnChoices(selected: selected, granted: granted)
        Section {
            if !roles.isEmpty {
                Picker(L10n.text("Роль", "Role"), selection: Binding(get: { options.role ?? "" }, set: { id in
                    options.role = id.isEmpty ? nil : id
                    // The role wins over the legacy access mode; the one the chat already has keeps its published pair.
                    options.access = options.role == settings.options.role ? settings.options.access : nil
                })) {
                    Text(projectName.map { $0 + " · " + L10n.text("по умолчанию", "default") } ?? L10n.text("По умолчанию проекта", "Project default")).tag("")
                    ForEach(roles) { Text($0.name).tag($0.id) }
                }
                .listRowBackground(palette.surface)
                .listRowSeparatorTint(palette.border)
                .accessibilityIdentifier("chat-role")
                if let chosen = roles.firstIndex(where: { $0.id == options.role }),
                   let project = roles.firstIndex(where: { $0.id == settings.projectRole }), chosen > project {
                    Text(L10n.text("Эта роль шире роли проекта. Она действует только для этого чата.", "This role is wider than the project's role. It applies to this chat only."))
                        .font(.footnote).foregroundStyle(palette.attention).accessibilityIdentifier("chat-role-wider")
                        .listRowBackground(palette.surface)
                }
            }
            ForEach(choices) { choice in
                Toggle(isOn: Binding(get: { choice.isOn }, set: { on in
                    let next = settings.addOns(selected, setting: choice.id, on: on, granted: granted)
                    options.addOns = followsProject && Set(next) == Set(settings.projectAddOns ?? []) ? nil : next
                })) {
                    Label {
                        VStack(alignment: .leading, spacing: 3) {
                        Text(choice.option.name).foregroundStyle(palette.ink)
                        if let summary = choice.option.summary, !summary.isEmpty {
                            Text(summary).font(.footnote).foregroundStyle(palette.muted)
                        }
                        if !choice.isOn && !choice.canTurnOn {
                            Text(L10n.text("Не входит в настройки проекта по умолчанию. Включить можно на Mac.", "Not part of the project default. Turn it on on the Mac."))
                                .font(.footnote).foregroundStyle(palette.attention)
                        } else if choice.outsideDefault {
                            Text(L10n.text("Включено на Mac сверх настроек проекта. После выключения включить снова можно только на Mac.", "Turned on at the Mac beyond the project default. Once off, only the Mac can turn it on again."))
                                .font(.footnote).foregroundStyle(palette.attention)
                        }
                        }
                    } icon: {
                        Image(systemName: choice.option.symbol ?? "puzzlepiece.extension")
                    }
                }
                .listRowBackground(palette.surface)
                .listRowSeparatorTint(palette.border)
                .disabled(!choice.isOn && !choice.canTurnOn)
                .accessibilityIdentifier("chat-add-on-" + choice.id)
            }
        } header: {
            Text(L10n.text("Роль и дополнения", "Role and add-ons"))
        } footer: {
            Text(L10n.text("Роль действует только для этого чата. С телефона включаются только дополнения из настроек проекта по умолчанию; выключить можно любое.",
                           "The role applies to this chat only. From the phone you can turn on only add-ons the project default includes; any add-on can be turned off."))
        }
    }
}

struct MobileChatSettingsView: View {
    @ObservedObject var model: MobileModel
    let deviceID: String
    let chatID: String
    @State var expected: RemoteChatSettings
    @State var options: RemoteChatOptions
    /// Add-ons the project default grants; see `MobileRoleSection.granted`.
    var granted: [String]? = nil
    @State private var receiptID: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.mobilePalette) private var palette
    private var key: MobileChatKey { MobileChatKey(device: deviceID, chat: chatID) }
    var body: some View {
        NavigationStack {
            Form {
                if let device = model.devices.first(where: { $0.id == deviceID }),
                   let chat = device.snapshot.chats.first(where: { $0.id == chatID }) {
                    let locked = model.isSending(key) || receiptID != nil || chat.settings?.canEdit != true
                    let project = device.snapshot.projects.first(where: { $0.id == chat.project })
                    let chatModels: [RemoteModelOption] = {
                        let tagged = (project?.newChatModels ?? []).filter { $0.agent == chat.agent }
                        if !tagged.isEmpty { return tagged }
                        return project?.models ?? []
                    }()
                    MobileOptionsSection(options: $options, models: chatModels,
                                         projectAccess: expected.projectAccess, showsAccess: (expected.roles ?? []).isEmpty)
                        .disabled(locked)
                    if MobileRoleSection.shows(expected) {
                        MobileRoleSection(options: $options, settings: expected, granted: granted)
                            .disabled(locked)
                    }
                    Section {
                        Button {
                            Task { receiptID = await model.configureChat(device: device, chat: chat, options: options, expected: expected)?.id }
                        } label: {
                            HStack { Text(L10n.text("Сохранить", "Save")).fontWeight(.semibold); Spacer(); if model.isSending(key) { ProgressView() } }
                        }.accessibilityIdentifier("save-chat-settings")
                            .listRowBackground(palette.surface)
                            .disabled(options == expected.options || options.model.isEmpty || model.isBlocked(key) || receiptID != nil || chat.settings?.canEdit != true || model.pendingSettings(device: deviceID, chat: chatID))
                        if let receiptID, let receipt = model.commands.first(where: { $0.id == receiptID }) {
                            Text(settingsStatus(receipt.status, applied: chat.settings?.options == options))
                                .font(.footnote).foregroundStyle(palette.muted).accessibilityIdentifier("chat-settings-status")
                                .listRowBackground(palette.surface)
                        }
                    } footer: {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(L10n.text("Применяется со следующего сообщения. Настройки проекта не меняются.", "Applies from the next message. Project settings stay unchanged."))
                            if chat.settings?.canEdit != true {
                                Text(L10n.text("Дождись окончания работы и ответь на ожидающие запросы, чтобы изменить настройки.", "Wait for the chat to finish and answer pending requests before changing settings."))
                            }
                        }
                    }
                    let receipt = model.receipt(key)
                    if receipt != nil || model.chatErrors[key] != nil {
                        Section { MobileDeliveryNotice(model: model, key: key, receipt: receipt) }
                            .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(palette.sidebar)
            .toolbarBackground(palette.sidebar, for: .navigationBar)
            .navigationTitle(L10n.text("Настройки чата", "Chat settings")).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(L10n.text("Готово", "Done")) { dismiss() }.disabled(model.isSending(key)) } }
            .interactiveDismissDisabled(model.isSending(key))
        }
    }
    private func settingsStatus(_ status: String, applied: Bool) -> String {
        switch status {
        case "pending", "claimed": L10n.text("Настройки ожидают Mac", "Settings waiting for Mac")
        case "submitted": applied ? L10n.text("Настройки сохранены", "Settings saved") : L10n.text("Ожидаем обновления с Mac", "Waiting for the Mac update")
        case "rejected": L10n.text("Настройки не применены: чат занят или данные изменились. Закрой и снова открой настройки.", "Settings not applied: the chat is busy or has changed. Close and reopen settings.")
        default: L10n.text("Результат неизвестен. Проверь настройки на Mac; автоматического повтора нет.", "Outcome unknown. Check settings on your Mac; no automatic retry.")
        }
    }
}

struct MobileNewChatView: View {
    @ObservedObject var model: MobileModel
    let created: (RemoteCommand) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.mobilePalette) private var palette
    @State private var selection = ""
    @State private var original: URL?
    @State private var choosingFile = false
    @State private var fileError: String?
    @State private var message = ""
    @State private var options = RemoteChatOptions(model: "")
    @FocusState private var writing: Bool
    @ScaledMetric(relativeTo: .body) private var actionSize: CGFloat = 32
    private static let lastProjectKey = "mobileLastNewChatProject"

    private var choices: [(id: String, device: RemoteDevice, project: RemoteProject)] {
        model.devices.flatMap { device in device.snapshot.projects.map { (device.id + ":" + $0.id, device, $0) } }
    }
    private var choice: (id: String, device: RemoteDevice, project: RemoteProject)? { choices.first { $0.id == selection } }
    private var sending: Bool { choice.map { model.isSending(MobileModel.creationKey(device: $0.device.id, project: $0.project.id)) } ?? false }
    private var multipleMacs: Bool { model.devices.count > 1 }

    var body: some View {
        let current = choice
        let settings = current?.project.settings
        let models = current?.project.newChatModels ?? current?.project.models ?? []
        let selectedModel = models.first { $0.id == options.model }
        let provider = MobileProviderKind.resolve(agent: selectedModel?.agent, modelID: selectedModel?.id ?? options.model, modelName: selectedModel?.name)
        let key = current.map { MobileModel.creationKey(device: $0.device.id, project: $0.project.id) }
        let pending = current.flatMap { model.creationReceipt(device: $0.device.id, project: $0.project.id) }
        let canSend = current.map { c in
            c.project.canCreateChat == true
            && (c.project.settings == nil || (c.project.settings?.canEdit == true && !options.model.isEmpty))
            && !sending
            && pending == nil
            && (original != nil || !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } ?? false

        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    Spacer(minLength: 28)

                    VStack(spacing: 10) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(palette.surface)
                                .frame(width: 52, height: 52)
                                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
                            if let provider {
                                MobileProviderIcon(provider: provider, size: 22, tinted: true)
                            } else {
                                Image(systemName: "bubble.left.and.text.bubble.right")
                                    .font(.title3.weight(.medium))
                                    .foregroundStyle(palette.accentDeep)
                            }
                        }
                        .accessibilityHidden(true)

                        Text(current?.project.name ?? L10n.text("Новый чат", "New chat"))
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(palette.ink)
                            .multilineTextAlignment(.center)

                        if let agent = selectedModel?.agentTitle {
                            Text(L10n.text("Агент: \(agent)", "Agent: \(agent)"))
                                .font(.footnote)
                                .foregroundStyle(palette.muted)
                                .accessibilityIdentifier("chat-agent")
                        }
                    }

                    if let settings, let roles = settings.roles, !roles.isEmpty,
                       let chosen = roles.firstIndex(where: { $0.id == options.role }),
                       let projectIndex = roles.firstIndex(where: { $0.id == settings.projectRole }),
                       chosen > projectIndex {
                        Label(L10n.text("Эта роль шире роли проекта. Она действует только для этого чата.",
                                        "This role is wider than the project's role. It applies to this chat only."),
                              systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(palette.attentionInk)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(palette.attentionWash, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(palette.attentionBorder, lineWidth: 1))
                            .accessibilityIdentifier("chat-role-wider")
                    }

                    if let current, current.project.canCreateChat != true {
                        Label(L10n.text("Обнови и открой Switchboard на Mac, подключи агента и включи мобильный доступ.",
                                        "Update and open Switchboard on your Mac, connect an agent and enable mobile access."),
                              systemImage: "desktopcomputer")
                            .font(.footnote)
                            .foregroundStyle(palette.muted)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
                    } else if pending != nil {
                        Label(L10n.text("Новый чат в этом проекте ещё не подтверждён. Разберись с ним, прежде чем создавать следующий.",
                                        "A new chat in this project is still unconfirmed. Resolve it before creating another one."),
                              systemImage: "exclamationmark.circle")
                            .font(.footnote)
                            .foregroundStyle(palette.attentionInk)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(palette.attentionWash, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(palette.attentionBorder, lineWidth: 1))
                    }

                    if let key, model.chatErrors[key] != nil {
                        MobileDeliveryNotice(model: model, key: key, receipt: nil)
                    }
                    if let pending {
                        MobileDeliveryNotice(model: model, key: MobileChatKey(pending), receipt: pending)
                    }
                }
                .padding(.horizontal, 20)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .onTapGesture { writing = false }
            .background(palette.canvas)
            .toolbarBackground(palette.canvas, for: .navigationBar)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                newChatComposer(current: current, settings: settings, models: models, selectedModel: selectedModel, provider: provider, canSend: canSend)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("Отмена", "Cancel")) { dismiss() }.disabled(sending)
                }
                ToolbarItem(placement: .principal) {
                    projectMenu(current: current)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if writing {
                        Button { writing = false } label: { Image(systemName: "keyboard.chevron.compact.down") }
                            .accessibilityLabel(L10n.text("Скрыть клавиатуру", "Hide keyboard"))
                    }
                }
            }
            .interactiveDismissDisabled(sending)
            .fileImporter(isPresented: $choosingFile, allowedContentTypes: ["aac", "m4a", "mp3", "jpg", "png", "webp"].compactMap { UTType(filenameExtension: $0) }) { result in
                do { original = try result.get(); fileError = nil }
                catch { fileError = L10n.text("Не удалось открыть файл.", "Could not open the file.") }
            }
            .onAppear {
                if selection.isEmpty {
                    let remembered = UserDefaults.standard.string(forKey: Self.lastProjectKey)
                    if let remembered, choices.contains(where: { $0.id == remembered && $0.project.canCreateChat == true }) {
                        selection = remembered
                    } else {
                        selection = choices.first(where: { $0.project.canCreateChat == true })?.id ?? choices.first?.id ?? ""
                    }
                }
                if let current = choice, current.project.canCreateChat == true,
                   model.creationReceipt(device: current.device.id, project: current.project.id) == nil {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { writing = true }
                }
            }
            .onChange(of: selection) { _, newValue in
                original = nil
                fileError = nil
                options = choice?.project.settings?.options ?? RemoteChatOptions(model: "")
                if !newValue.isEmpty {
                    UserDefaults.standard.set(newValue, forKey: Self.lastProjectKey)
                }
            }
        }
    }

    private func projectMenu(current: (id: String, device: RemoteDevice, project: RemoteProject)?) -> some View {
        Menu {
            ForEach(choices, id: \.id) { item in
                Button {
                    selection = item.id
                } label: {
                    let label = multipleMacs ? item.project.name + " · " + item.device.name : item.project.name
                    if item.id == selection {
                        Label(label, systemImage: "checkmark")
                    } else {
                        Text(label)
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "folder").imageScale(.small).foregroundStyle(palette.muted)
                Text(current?.project.name ?? L10n.text("Проект", "Project"))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                if choices.count > 1 {
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(palette.muted)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(palette.subtle, in: Capsule())
            .overlay(Capsule().strokeBorder(palette.border, lineWidth: 1))
        }
        .disabled(sending || choices.count <= 1)
        .accessibilityIdentifier("new-chat-project")
    }

    private func newChatComposer(
        current: (id: String, device: RemoteDevice, project: RemoteProject)?,
        settings: RemoteChatSettings?,
        models: [RemoteModelOption],
        selectedModel: RemoteModelOption?,
        provider: MobileProviderKind?,
        canSend: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let fileError {
                Text(fileError).font(.caption).foregroundStyle(palette.problem).padding(.horizontal, 4)
            }
            VStack(alignment: .leading, spacing: 6) {
                if let original {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.fill").imageScale(.small).foregroundStyle(palette.accentDeep)
                        Text(original.lastPathComponent).font(.caption.weight(.medium)).foregroundStyle(palette.ink).lineLimit(1)
                        Button { self.original = nil } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(palette.muted)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L10n.text("Убрать файл", "Remove file"))
                    }
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(palette.subtle, in: Capsule())
                    .overlay(Capsule().strokeBorder(palette.border, lineWidth: 1))
                    .padding(.horizontal, 12).padding(.top, 10)
                }

                TextField(L10n.text("Что нужно сделать?", "What would you like to do?"), text: $message, axis: .vertical)
                    .lineLimit(1...6)
                    .focused($writing)
                    .foregroundStyle(palette.ink)
                    .padding(.horizontal, 14)
                    .padding(.top, original == nil ? 12 : 4)
                    .padding(.bottom, 2)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("new-chat-message")

                HStack(alignment: .center, spacing: 4) {
                    if current?.project.attachmentVersion == 1 {
                        Button { choosingFile = true } label: {
                            Image(systemName: "paperclip").font(.subheadline.weight(.medium))
                                .foregroundStyle(palette.muted)
                                .frame(width: actionSize, height: actionSize)
                                .background(palette.subtle, in: Circle())
                                .frame(minWidth: 38, minHeight: 40).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(sending)
                        .accessibilityLabel(L10n.text("Выбрать из Файлов", "Choose from Files"))
                    }

                    if let settings {
                        ScrollView(.horizontal) {
                            HStack(spacing: 6) {
                                roleOrAccessMenu(settings: settings)
                                modelMenu(models: models, selectedModel: selectedModel, provider: provider, canEdit: settings.canEdit)
                                effortMenu(selectedModel: selectedModel, canEdit: settings.canEdit)
                            }
                        }
                        .scrollIndicators(.hidden)
                    }

                    Spacer(minLength: 2)

                    Button {
                        guard let current else { return }
                        Task {
                            var outbound = options
                            if outbound.effort == selectedModel?.defaultEffort { outbound.effort = nil }
                            if let command = await model.createChat(device: current.device, project: current.project, text: message,
                                options: current.project.settings == nil ? nil : outbound, original: original) {
                                writing = false
                                created(command)
                            }
                        }
                    } label: {
                        Group {
                            if sending {
                                ProgressView().tint(palette.primaryActionForeground)
                            } else {
                                Image(systemName: "arrow.up").font(.subheadline.weight(.bold))
                                    .foregroundStyle(canSend ? palette.primaryActionForeground : palette.muted)
                            }
                        }
                        .frame(width: actionSize, height: actionSize)
                        .background(canSend || sending ? palette.primaryAction : palette.subtle, in: Circle())
                        .frame(minWidth: 40, minHeight: 40).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                    .accessibilityLabel(L10n.text("Создать и отправить", "Create and send"))
                    .accessibilityIdentifier("create-chat")
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 6)
            }
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(writing ? palette.accentRing : palette.borderStrong, lineWidth: 1))
            .shadow(color: palette.isDark ? .clear : palette.shadow, radius: 4, y: 1)
        }
        .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 8)
        .background(palette.canvas)
        .overlay(alignment: .top) { Divider().overlay(palette.border) }
    }

    @ViewBuilder private func roleOrAccessMenu(settings: RemoteChatSettings) -> some View {
        let roles = settings.roles ?? []
        let locked = sending || !settings.canEdit
        if !roles.isEmpty {
            let roleID = options.role ?? settings.projectRole
            let roleName = roles.first { $0.id == roleID }?.name ?? L10n.text("Роль", "Role")
            let selectedAddOns = options.addOns ?? settings.projectAddOns ?? []
            let activeAddOns = (settings.addOns ?? []).filter { selectedAddOns.contains($0.id) }
            let addOnChoices = settings.addOnChoices(selected: selectedAddOns, granted: nil)
            let access = options.access ?? settings.projectAccess
            Menu {
                Section(L10n.text("Роль", "Role")) {
                    let projectName = roles.first { $0.id == settings.projectRole }?.name
                    Button {
                        options.role = nil
                        options.access = options.role == settings.options.role ? settings.options.access : nil
                    } label: {
                        let title = projectName.map { $0 + " · " + L10n.text("по умолчанию", "default") } ?? L10n.text("По умолчанию проекта", "Project default")
                        if options.role == nil { Label(title, systemImage: "checkmark") } else { Text(title) }
                    }
                    ForEach(roles) { role in
                        Button {
                            options.role = role.id
                            options.access = options.role == settings.options.role ? settings.options.access : nil
                        } label: {
                            if options.role == role.id { Label(role.name, systemImage: "checkmark") } else { Text(role.name) }
                        }
                    }
                }
                if !addOnChoices.isEmpty {
                    Section(L10n.text("Дополнения", "Add-ons")) {
                        ForEach(addOnChoices) { choice in
                            Button {
                                let next = settings.addOns(selectedAddOns, setting: choice.id, on: !choice.isOn, granted: nil)
                                options.addOns = Set(next) == Set(settings.projectAddOns ?? []) ? nil : next
                            } label: {
                                if choice.isOn {
                                    Label(choice.option.name, systemImage: "checkmark")
                                } else {
                                    Text(choice.option.name)
                                }
                            }
                            .disabled(!choice.isOn && !choice.canTurnOn)
                        }
                    }
                }
            } label: {
                ComposerChip(icon: access == .fullAccess ? "lock.open" : "lock", text: roleName,
                             badges: activeAddOns.map { $0.symbol ?? "puzzlepiece.extension" })
            }
            .disabled(locked)
            .accessibilityIdentifier("chat-role")
        } else {
            let access = options.access ?? settings.projectAccess
            Menu {
                Button {
                    options.access = nil
                } label: {
                    let title = L10n.text("По умолчанию проекта", "Project default") + ": " + settings.projectAccess.title
                    if options.access == nil { Label(title, systemImage: "checkmark") } else { Text(title) }
                }
                ForEach(RemoteAccessMode.allCases, id: \.self) { mode in
                    Button {
                        options.access = mode
                    } label: {
                        if options.access == mode { Label(mode.title, systemImage: "checkmark") } else { Text(mode.title) }
                    }
                }
            } label: {
                ComposerChip(icon: access == .fullAccess ? "lock.open" : "lock", text: access.title)
            }
            .disabled(locked)
            .accessibilityIdentifier("chat-access")
        }
    }

    private func modelMenu(models: [RemoteModelOption], selectedModel: RemoteModelOption?, provider: MobileProviderKind?, canEdit: Bool) -> some View {
        let agents = models.reduce(into: [String]()) { if !$0.contains($1.agentTitle) { $0.append($1.agentTitle) } }
        let label = selectedModel?.name ?? (options.model.isEmpty ? L10n.text("Модель", "Model") : options.model)
        return Menu {
            if models.contains(where: { $0.agent != nil }) {
                ForEach(agents, id: \.self) { agent in
                    Section(agent) {
                        ForEach(models.filter { $0.agentTitle == agent }) { item in
                            Button {
                                selectNewChatModel(item)
                            } label: {
                                if options.model == item.id { Label(item.name, systemImage: "checkmark") } else { Text(item.name) }
                            }
                        }
                    }
                }
            } else {
                ForEach(models) { item in
                    Button {
                        selectNewChatModel(item)
                    } label: {
                        if options.model == item.id { Label(item.name, systemImage: "checkmark") } else { Text(item.name) }
                    }
                }
            }
        } label: {
            ComposerChip(icon: "cpu", provider: provider, text: label)
        }
        .disabled(sending || !canEdit || models.isEmpty)
        .accessibilityIdentifier("chat-model")
    }

    private func selectNewChatModel(_ item: RemoteModelOption) {
        options.model = item.id
        let efforts = item.efforts ?? []
        if efforts.isEmpty {
            options.effort = nil
        } else if let current = options.effort, !efforts.contains(current) {
            options.effort = item.defaultEffort ?? efforts.first
        }
    }

    @ViewBuilder private func effortMenu(selectedModel: RemoteModelOption?, canEdit: Bool) -> some View {
        if let efforts = selectedModel?.efforts, !efforts.isEmpty {
            let current = (options.effort.flatMap { efforts.contains($0) ? $0 : nil })
                ?? selectedModel?.defaultEffort
                ?? efforts[0]
            Menu {
                Section(L10n.text("Рассуждение", "Reasoning")) {
                    ForEach(efforts, id: \.self) { level in
                        Button {
                            options.effort = level
                        } label: {
                            let title = AgentConfigOption.effortName(level)
                            if current == level { Label(title, systemImage: "checkmark") } else { Text(title) }
                        }
                    }
                }
            } label: {
                ComposerChip(icon: "brain", text: AgentConfigOption.effortName(current))
            }
            .disabled(sending || !canEdit)
            .accessibilityIdentifier("chat-effort")
        }
    }
}
