import SwiftUI

/// Shared wording for command states.
enum MobileText {
    /// The status of a command, worded for its kind where "submitted" means something more specific.
    static func command(_ status: String, kind: String) -> String {
        if kind == "restart" && status == "rejected" {
            return L10n.text("Mac отклонил перезапуск: обнови Switchboard на Mac", "The Mac rejected the restart: update Switchboard on the Mac")
        }
        guard status == "submitted" else { return command(status) }
        switch kind {
        case "queue": return L10n.text("Добавлено в очередь на Mac", "Added to the queue on the Mac")
        case "interrupt": return L10n.text("Ход прерван, сообщение отправлено следом", "Turn interrupted, message sent next")
        case "answer": return L10n.text("Ответ передан агенту", "Answer sent to the agent")
        case "restart": return L10n.text("Mac принял перезапуск: Switchboard перезапускается, когда все чаты свободны", "The Mac accepted the restart: Switchboard restarts once every chat is idle")
        default: return command(status)
        }
    }
    static func command(_ status: String) -> String {
        switch status {
        case "pending": L10n.text("Ожидает Mac", "Waiting for Mac")
        case "claimed": L10n.text("Получено Mac", "Received by Mac")
        case "submitted": L10n.text("Передано агенту", "Submitted to agent")
        case "stop_requested": L10n.text("Остановка запрошена", "Stop requested")
        case "rejected": L10n.text("Команда отклонена: чат недоступен, занят или запрос устарел", "Command rejected: chat unavailable, busy or request stale")
        default: L10n.text("Результат неизвестен · проверь Mac", "Outcome unknown · check your Mac")
        }
    }
}

extension RemoteChat {
    /// The agent running this chat, when the snapshot shows it: newer hosts publish it (`agent`); on older hosts
    /// Codex chats carry settings with a model of a known agent and read-only records come from Claude scheduled runs.
    /// Otherwise unknown.
    func agentTitle(in project: RemoteProject?) -> String? {
        if let agent { return RemoteModelOption.knownAgents.contains(agent) ? RemoteModelOption.agentTitle(agent) : nil }
        if readOnly == true { return "Claude" }
        guard let model = settings?.options.model else { return nil }
        let known = (project?.newChatModels ?? []) + (project?.models ?? [])
        return known.first { $0.id == model }?.agentTitle ?? "Codex"
    }

    func providerKind(in project: RemoteProject?) -> MobileProviderKind? {
        if let agent { return MobileProviderKind.resolve(agent: agent) }
        if readOnly == true { return .claude }
        guard let model = settings?.options.model else { return nil }
        let known = (project?.newChatModels ?? []) + (project?.models ?? [])
        if let option = known.first(where: { $0.id == model }) {
            return MobileProviderKind.resolve(agent: option.agent, modelID: option.id, modelName: option.name)
        }
        return MobileProviderKind.resolve(modelID: model)
    }

    var runningStart: Date? {
        guard running, let runningSince else { return nil }
        return ISO8601DateFormatter().date(from: runningSince)
    }
}

/// One line about the server and one Mac: shown at the top of the chat list and, when not connected, in a chat.
struct ConnectionStatus: View {
    @ObservedObject var model: MobileModel
    let device: RemoteDevice
    var showsName = false
    @Environment(\.mobilePalette) private var palette

    var body: some View {
        let server = model.connectionState == .connected
        let host = server && model.onlineMacs.contains(device.id.lowercased())
        let text = server ? (host ? L10n.text("Mac на связи", "Mac connected") : L10n.text("Mac недоступен", "Mac unavailable")) : model.connectionState.text
        HStack(spacing: 8) {
            Circle().fill(host ? palette.positive : palette.attention).frame(width: 8, height: 8).accessibilityHidden(true)
            Text(showsName ? device.name + " · " + text : text)
                .fontWeight(.medium)
                .foregroundStyle(palette.ink)
            Spacer(minLength: 8)
            if let date = ISO8601DateFormatter().date(from: device.seen) {
                Text(date, style: .relative).foregroundStyle(palette.muted).monospacedDigit()
                    .accessibilityLabel(L10n.text("Последнее обновление данных", "Last data update") + ": " + date.formatted(.relative(presentation: .named).locale(L10n.locale)))
            }
        }
        .font(.footnote)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("connection-status")
    }
}

/// Explains a Mac that is absent while the server is connected, after the absence has lasted a few seconds:
/// Presence drops briefly on every reconnect of either side. Commands stay queued in the cloud meanwhile.
struct MacUnreachableNotice: View {
    @ObservedObject var model: MobileModel
    let device: RemoteDevice
    @State private var shown = false
    @Environment(\.mobilePalette) private var palette
    static let grace: Duration = .seconds(5)

    var body: some View {
        let absent = model.connectionState == .connected && !model.onlineMacs.contains(device.id.lowercased())
        VStack(alignment: .leading, spacing: 4) {
            if absent && shown {
                Label(L10n.text("Нет связи с Mac", "Cannot reach the Mac"), systemImage: "exclamationmark.triangle")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(palette.attentionInk)
                Text(L10n.text("Switchboard на Mac не отвечает: Mac спит или выключен, приложение закрыто, мобильный доступ выключен или у Mac нет сети. Новые команды подождут в облаке, и Mac обработает их, когда вернётся.",
                               "Switchboard on the Mac is not responding: the Mac is asleep or off, the app is closed, mobile access is off, or the Mac has no network. New commands wait in the cloud, and the Mac handles them when it is back."))
                    .foregroundStyle(palette.inkSoft).fixedSize(horizontal: false, vertical: true)
            }
        }
        // Spacing lives here, so a hidden notice takes no room in its parent.
        .padding(absent && shown ? 10 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(absent && shown ? palette.attentionWash : .clear, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(absent && shown ? palette.attentionBorder : .clear, lineWidth: 1))
        .padding(.top, absent && shown ? 8 : 0)
        .font(.footnote)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("mac-unreachable")
        .task(id: absent) {
            shown = false
            guard absent else { return }
            try? await Task.sleep(for: Self.grace)
            if !Task.isCancelled { shown = true }
        }
    }
}

/// Errors and the delivery receipt of one chat (or of new chats in one project), with the next step.
/// An unconfirmed command blocks only this chat; nothing is resent automatically.
struct MobileDeliveryNotice: View {
    @ObservedObject var model: MobileModel
    let key: MobileChatKey
    /// The receipt to explain; nil shows only errors.
    let receipt: RemoteCommand?
    @Environment(\.mobilePalette) private var palette

    var body: some View {
        let error = model.chatErrors[key]
        if error != nil || receipt != nil {
            VStack(alignment: .leading, spacing: 10) {
                if let error {
                    Label(error, systemImage: "exclamationmark.circle").foregroundStyle(palette.problemInk)
                        .accessibilityIdentifier("chat-error")
                }
                if let receipt {
                    let undelivered = model.isUndelivered(receipt)
                    VStack(alignment: .leading, spacing: 4) {
                        Label(undelivered ? L10n.text("Команды нет в облаке", "The command is not in the cloud")
                                          : L10n.text("Доставка не подтверждена", "Delivery unconfirmed"),
                              systemImage: undelivered ? "icloud.slash" : "questionmark.circle")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.attentionInk)
                        Text(!undelivered
                             ? L10n.text("Новые команды в этом чате ждут проверки. Проверь доставку; повторной отправки без тебя не будет.", "New commands in this chat wait for this check. Check delivery; nothing is resent without you.")
                             : model.canResend(receipt)
                             ? L10n.text("Mac её не получит. Отправь снова или сбрось её — другие чаты не затронуты.", "Your Mac will not receive it. Send it again or discard it; other chats are not affected.")
                             // After a relaunch the phone keeps only the text (photos are never stored), so it cannot resend.
                             : L10n.text("Mac её не получит. Сбрось её и напиши сообщение заново — другие чаты не затронуты.", "Your Mac will not receive it. Discard it and write the message again; other chats are not affected."))
                            .foregroundStyle(palette.inkSoft)
                        if !receipt.text.isEmpty {
                            Text(receipt.text).lineLimit(2).foregroundStyle(palette.muted).italic()
                        }
                    }
                    .accessibilityElement(children: .combine)
                    HStack(spacing: 8) {
                        if undelivered {
                            if model.canResend(receipt) {
                                Button(L10n.text("Отправить снова", "Send again")) { Task { await model.resendUndelivered(receipt) } }
                                    .buttonStyle(.borderedProminent).tint(palette.primaryAction).accessibilityIdentifier("resend-command")
                            }
                            Button(L10n.text("Сбросить", "Discard"), role: .destructive) { model.discardUndelivered(receipt) }
                                .buttonStyle(.bordered).accessibilityIdentifier("discard-command")
                        } else {
                            Button(L10n.text("Проверить доставку", "Check delivery")) { Task { await model.checkDelivery(receipt) } }
                                .buttonStyle(.bordered).tint(palette.attention).accessibilityIdentifier("check-delivery")
                        }
                        if model.isSending(key) { ProgressView().controlSize(.small) }
                    }
                    .controlSize(.small)
                    .disabled(model.isSending(key))
                }
            }
            .font(.footnote)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(receipt != nil ? palette.attentionWash : palette.problemWash,
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(receipt != nil ? palette.attentionBorder : palette.problem.opacity(0.25), lineWidth: 1))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("delivery-notice")
        }
    }
}

/// Account and connection errors that belong to no chat.
struct MobileAccountNotice: View {
    @ObservedObject var model: MobileModel
    @Environment(\.mobilePalette) private var palette

    var body: some View {
        if !model.status.isEmpty {
            Label(model.status, systemImage: "exclamationmark.circle")
                .font(.footnote)
                .foregroundStyle(palette.problemInk)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(palette.problemWash)
                .overlay(alignment: .top) { Divider().overlay(palette.problem.opacity(0.25)) }
                .accessibilityIdentifier("account-notice")
        }
    }
}
