import SwiftUI

struct MobileChatDestination: Hashable { let device: String; let chat: String }

/// One row of a chat list section.
struct MobileChatEntry: Identifiable {
    let device: RemoteDevice
    let chat: RemoteChat
    let project: RemoteProject?
    var id: String { device.id + ":" + chat.id }
}

/// The signed-in home: connection line, "Needs you" and "Working" across all Macs and projects, then projects.
/// A chat in a top group is still listed in its project: the groups are shortcuts, the projects stay complete.
struct MobileChatList: View {
    @ObservedObject var model: MobileModel
    @Binding var search: String
    @Environment(\.mobilePalette) private var palette

    var body: some View {
        let multipleMacs = model.devices.count > 1
        let entries = model.devices.flatMap { device in
            device.snapshot.chats.map { chat in MobileChatEntry(device: device, chat: chat, project: device.snapshot.projects.first { $0.id == chat.project }) }
        }
        let needsYou = entries.filter { $0.chat.waitingRequests > 0 || model.receipt(MobileChatKey(device: $0.device.id, chat: $0.chat.id)) != nil }
        let working = entries.filter { $0.chat.running && !needsYou.map(\.id).contains($0.id) }
        let creations = model.pendingCreations
        List {
            if !model.devices.isEmpty {
                Section {
                } header: {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(model.devices) { device in
                            VStack(alignment: .leading, spacing: 0) {
                                ConnectionStatus(model: model, device: device, showsName: multipleMacs)
                                MacUnreachableNotice(model: model, device: device)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
                        }
                    }
                    .textCase(nil)
                    .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 4, trailing: 0))
                }
            }
            // Search lists matches in their projects only, so a result never appears twice.
            if search.isEmpty {
                if !needsYou.isEmpty || !creations.isEmpty {
                    MobileChatSection(id: "needs-you", title: L10n.text("Ждут тебя", "Needs you"), systemImage: "hand.raised.fill", tint: palette.attention,
                                      entries: needsYou, search: "", rowPrefix: "needs-row-", showsProject: true, showsMac: multipleMacs,
                                      extraCount: creations.count, model: model) {
                        ForEach(creations, id: \.id) { command in
                            NavigationLink(value: MobileChatDestination(device: command.device, chat: command.chat)) {
                                MobilePendingCreationRow(command: command, project: model.devices.first { $0.id.lowercased() == command.device.lowercased() }?
                                    .snapshot.projects.first { $0.id.lowercased() == command.project.lowercased() }?.name)
                            }
                            .listRowBackground(palette.surface)
                            .listRowSeparatorTint(palette.border)
                            .accessibilityIdentifier("creation-row-" + command.id)
                        }
                    }
                }
                if !working.isEmpty {
                    MobileChatSection(id: "working", title: L10n.text("Работают", "Working"), systemImage: "circle.dotted", tint: palette.accentDeep,
                                      entries: working, search: "", rowPrefix: "working-row-", showsProject: true, showsMac: multipleMacs, model: model)
                }
            }
            ForEach(model.devices) { device in
                ForEach(device.snapshot.projects) { project in
                    let projectEntries = entries.filter { $0.device.id == device.id && $0.chat.project == project.id }
                    if !projectEntries.isEmpty {
                        MobileChatSection(id: device.id + ":" + project.id,
                                          title: multipleMacs ? project.name + " · " + device.name : project.name,
                                          entries: projectEntries,
                                          search: search, rowPrefix: "chat-row-", disclosureID: project.id, model: model)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(palette.sidebar)
        .overlay {
            if model.devices.isEmpty {
                ContentUnavailableView(L10n.text("Подключи Mac", "Connect your Mac"), systemImage: "desktopcomputer",
                    description: Text(L10n.text("В настройках Switchboard на Mac выбери проекты и включи мобильный доступ.", "Select projects and enable mobile access in Switchboard settings on your Mac.")))
            } else if !search.isEmpty && !entries.contains(where: { $0.chat.title.localizedCaseInsensitiveContains(search) }) {
                ContentUnavailableView.search(text: search)
            } else if search.isEmpty && model.devices.allSatisfy({ $0.snapshot.projects.isEmpty }) {
                ContentUnavailableView(L10n.text("Нет проектов", "No projects"), systemImage: "folder",
                    description: Text(L10n.text("Выбери проекты для телефона в настройках проекта на Mac → Телефон.", "Choose projects for the phone in each project's settings on your Mac → Phone.")))
            } else if search.isEmpty && entries.isEmpty && creations.isEmpty {
                ContentUnavailableView(L10n.text("Пока нет чатов", "No chats yet"), systemImage: "bubble.left.and.bubble.right",
                    description: Text(L10n.text("Нажми на кнопку нового чата сверху, чтобы начать разговор.", "Tap the new chat button above to start a conversation.")))
            }
        }
    }
}

/// A titled group of chats. Disclosure only changes presentation: five rows, then five more per tap.
/// The shared snapshot and live updates stay intact.
struct MobileChatSection<Extra: View>: View {
    let id: String
    let title: String
    var systemImage: String?
    var tint: Color?
    let entries: [MobileChatEntry]
    let search: String
    let rowPrefix: String
    /// Accessibility identifiers of the disclosure controls; projects keep their project ID.
    var disclosureID: String?
    var showsProject = false
    var showsMac = false
    /// Rows added by `extra`, counted in the header.
    var extraCount = 0
    @ObservedObject var model: MobileModel
    @ViewBuilder var extra: () -> Extra
    @State private var visibleCount = 5
    @Environment(\.mobilePalette) private var palette
    private let pageSize = 5

    var body: some View {
        let matches = search.isEmpty ? entries : entries.filter { $0.chat.title.localizedCaseInsensitiveContains(search) }
        let limit = search.isEmpty ? visibleCount : matches.count
        let remaining = max(0, matches.count - limit)
        let hiddenApprovals = matches.dropFirst(limit).filter { $0.chat.waitingRequests > 0 }.count
        let controls = disclosureID ?? id
        if !matches.isEmpty || search.isEmpty {
            Section {
                ForEach(matches.prefix(limit)) { entry in
                    NavigationLink(value: MobileChatDestination(device: entry.device.id, chat: entry.chat.id)) {
                        ChatRow(entry: entry, showsProject: showsProject, showsMac: showsMac,
                                unconfirmed: model.receipt(MobileChatKey(device: entry.device.id, chat: entry.chat.id)) != nil,
                                theme: palette.theme).equatable()
                    }
                    .listRowBackground(palette.surface)
                    .listRowSeparatorTint(palette.border)
                    .accessibilityIdentifier(rowPrefix + entry.chat.id)
                }
                extra()
                if matches.isEmpty {
                    Text(L10n.text("Пока нет чатов", "No chats yet"))
                        .foregroundStyle(palette.muted)
                        .listRowBackground(palette.surface)
                }
                if remaining > 0 {
                    Button {
                        visibleCount += pageSize
                    } label: {
                        HStack {
                            Label(L10n.text("Показать ещё", "Show more"), systemImage: "chevron.down")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(palette.accentDeep)
                            Spacer()
                            Text(L10n.text("Осталось: \(remaining)", "Remaining: \(remaining)"))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(palette.muted)
                                .monospacedDigit()
                        }
                    }
                    .listRowBackground(palette.surface)
                    .listRowSeparatorTint(palette.border)
                    .accessibilityIdentifier("more-chats-" + controls)
                }
                if search.isEmpty && visibleCount > pageSize && entries.count > pageSize {
                    Button {
                        visibleCount = pageSize
                    } label: {
                        Label(L10n.text("Свернуть", "Show fewer"), systemImage: "chevron.up")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(palette.muted)
                    }
                    .listRowBackground(palette.surface)
                    .listRowSeparatorTint(palette.border)
                    .accessibilityIdentifier("fewer-chats-" + controls)
                }
            } header: {
                HStack(spacing: 6) {
                    if let systemImage {
                        Image(systemName: systemImage)
                            .foregroundStyle(tint ?? palette.muted)
                            .accessibilityHidden(true)
                    }
                    Text(title)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(palette.inkSoft)
                        .lineLimit(2)
                    Spacer()
                    let count = matches.count + extraCount
                    Text(count.formatted())
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(palette.muted)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(palette.subtle, in: Capsule())
                        .accessibilityLabel(L10n.text("Чатов: \(count)", "Chats: \(count)"))
                }
                .textCase(nil)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
            } footer: {
                if disclosureID != nil && hiddenApprovals > 0 {
                    Label(L10n.text("Скрытые чаты ждут ответа: \(hiddenApprovals)", "Hidden chats needing your attention: \(hiddenApprovals)"),
                          systemImage: "hand.raised")
                        .foregroundStyle(palette.attention)
                        .accessibilityIdentifier("hidden-approvals-" + controls)
                }
            }
        }
    }
}

extension MobileChatSection where Extra == EmptyView {
    init(id: String, title: String, systemImage: String? = nil, tint: Color? = nil, entries: [MobileChatEntry], search: String,
         rowPrefix: String, disclosureID: String? = nil, showsProject: Bool = false, showsMac: Bool = false, model: MobileModel) {
        self.init(id: id, title: title, systemImage: systemImage, tint: tint, entries: entries, search: search, rowPrefix: rowPrefix,
                  disclosureID: disclosureID, showsProject: showsProject, showsMac: showsMac, model: model, extra: { EmptyView() })
    }
}

/// Row equality compares only what is displayed, so unrelated snapshot changes skip rebuilding it.
struct ChatRow: View, Equatable {
    let title: String
    let preview: String?
    let running: Bool
    let activity: String?
    let runningSince: String?
    let approvals: Int
    /// Pending questions and forms.
    let questions: Int
    let readOnly: Bool
    let unconfirmed: Bool
    /// Project (and Mac) name in cross-project groups.
    let context: String?
    let agent: String?
    let provider: MobileProviderKind?
    let theme: AppTheme

    init(entry: MobileChatEntry, showsProject: Bool, showsMac: Bool, unconfirmed: Bool, theme: AppTheme) {
        let chat = entry.chat
        title = chat.title; preview = chat.messages.last.map { MarkdownInline.plain($0.text) }
        running = chat.running; activity = chat.activity; runningSince = chat.runningSince
        approvals = chat.approvals.count; questions = chat.interactions?.count ?? 0; readOnly = chat.readOnly == true
        self.unconfirmed = unconfirmed
        let names = [showsProject ? entry.project?.name : nil, showsMac ? entry.device.name : nil].compactMap { $0 }
        context = names.isEmpty ? nil : names.joined(separator: " · ")
        agent = chat.agentTitle(in: entry.project)
        provider = chat.providerKind(in: entry.project)
        self.theme = theme
    }

    var body: some View {
        let palette = MobilePalette.palette(for: theme)
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(palette.ink)
                    .lineLimit(2)
                Text(preview ?? L10n.text("Пока нет сообщений", "No messages yet"))
                    .font(.subheadline)
                    .foregroundStyle(palette.muted)
                    .lineLimit(2)
                statusLine(palette: palette).padding(.top, 2)
            }
            Spacer(minLength: 0)
            // One quiet status mark: amber when an answer is needed, a spinner while working.
            if approvals + questions > 0 || unconfirmed {
                Circle().fill(palette.attention).frame(width: 9, height: 9).padding(.top, 6).accessibilityHidden(true)
            } else if running {
                ProgressView().controlSize(.small).tint(palette.accentDeep).padding(.top, 2).accessibilityHidden(true)
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func statusLine(palette: MobilePalette) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if approvals + questions > 1 {
                RowStatus(text: L10n.text("Ждут ответа: \(approvals + questions)", "Waiting for you: \(approvals + questions)"), systemImage: "hand.raised.fill")
                    .foregroundStyle(palette.attention)
            } else if approvals > 0 {
                RowStatus(text: L10n.text("Нужен ответ", "Needs your attention"), systemImage: "hand.raised.fill")
                    .foregroundStyle(palette.attention)
            } else if questions > 0 {
                RowStatus(text: L10n.text("Агент задал вопрос", "The agent asks a question"), systemImage: "questionmark.bubble.fill")
                    .foregroundStyle(palette.attention)
            } else if unconfirmed {
                RowStatus(text: L10n.text("Доставка не подтверждена", "Delivery unconfirmed"), systemImage: "questionmark.circle")
                    .foregroundStyle(palette.attention)
            } else if running {
                HStack(spacing: 6) {
                    Text(activity ?? L10n.text("Работает", "Working")).lineLimit(1).truncationMode(.middle)
                    if let start = runningSince.flatMap({ ISO8601DateFormatter().date(from: $0) }) {
                        Text(start, style: .timer).monospacedDigit().foregroundStyle(palette.muted)
                    }
                }.foregroundStyle(palette.accentDeep)
            }
            if readOnly {
                RowStatus(text: L10n.text("Только чтение", "Read-only"), systemImage: "lock")
                    .foregroundStyle(palette.muted).accessibilityIdentifier("read-only-badge")
            }
            if context != nil || agent != nil {
                HStack(spacing: 5) {
                    if let context {
                        Text(context).lineLimit(1)
                    }
                    if context != nil && agent != nil {
                        Text("·")
                    }
                    if let provider {
                        MobileProviderIcon(provider: provider, size: 11, tinted: true)
                    }
                    if let agent {
                        Text(agent).lineLimit(1)
                    }
                }
                .foregroundStyle(palette.muted.opacity(0.85))
            }
        }
        .font(.caption.weight(.medium))
    }
}

/// A new chat whose first command is unconfirmed; the Mac has not published it yet.
struct MobilePendingCreationRow: View {
    let command: RemoteCommand
    let project: String?
    @Environment(\.mobilePalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(L10n.text("Новый чат", "New chat"))
                .font(.body.weight(.semibold))
                .foregroundStyle(palette.ink)
            Text(command.text)
                .font(.subheadline)
                .foregroundStyle(palette.muted)
                .lineLimit(2)
            RowStatus(text: L10n.text("Доставка не подтверждена", "Delivery unconfirmed"), systemImage: "questionmark.circle")
                .font(.caption.weight(.medium)).foregroundStyle(palette.attention)
            if let project {
                Text(project).font(.caption.weight(.medium)).foregroundStyle(palette.muted.opacity(0.85))
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}

/// A compact icon and text for row status lines; `Label` spaces them too widely at caption size.
struct RowStatus: View {
    let text: String
    let systemImage: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Image(systemName: systemImage).imageScale(.small).accessibilityHidden(true)
            // Wraps at large text sizes instead of cutting the status short.
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }
}

extension RemoteChat {
    /// Approvals, questions and forms waiting for the user: what puts a chat under "Needs you".
    var waitingRequests: Int { approvals.count + (interactions?.count ?? 0) }
}
