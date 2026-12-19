import Foundation
import SwiftUI
import ContextCore
import ContextTranscript

/// Manages pinned binary CLI installations (`BinaryArchiveInstaller`) for Settings → Accounts.
/// Runs only on explicit user action (Install, Update, Remove); makes no background or registry requests.
@MainActor final class AgentCatalogController: ObservableObject {
    enum Operation: Equatable { case installing, removing }
    struct Message: Equatable { let text: String; let isError: Bool }

    @Published private(set) var records: [String: AgentInstallRecord] = [:]
    @Published private(set) var operations: [String: Operation] = [:]
    @Published private(set) var messages: [String: Message] = [:]

    let installer: BinaryArchiveInstaller

    init(directory: URL = Locations.agentsHome, installer: BinaryArchiveInstaller? = nil) {
        self.installer = installer ?? BinaryArchiveInstaller(directory: directory)
    }

    /// Loads local install records from `<agents>/<id>/installed.json` without any network access.
    func load() async {
        await reloadRecords()
    }

    func reloadRecords() async {
        let list = await installer.records()
        records = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
    }

    /// Installs (or updates to) the pinned verified binary archive. Reports the outcome once; never retries.
    @discardableResult
    func install(_ link: AgentCatalogLink) async -> AgentInstallRecord? {
        guard operations[link.id] == nil else { return nil }
        operations[link.id] = .installing; messages[link.id] = nil
        defer { operations[link.id] = nil }
        do {
            let record = try await installer.install(id: link.id, name: link.name, version: link.version,
                                                     binary: link.binary, checkEnvironment: link.checkEnvironment)
            messages[link.id] = Message(text: L10n.text("Установлена версия \(record.version).", "Installed version \(record.version)."), isError: false)
            await reloadRecords()
            return record
        } catch {
            messages[link.id] = Message(text: error.localizedDescription, isError: true)
            await reloadRecords()
            return nil
        }
    }

    @discardableResult
    func remove(_ id: String) async -> Bool {
        guard operations[id] == nil else { return false }
        operations[id] = .removing; messages[id] = nil
        defer { operations[id] = nil }
        do {
            try await installer.remove(id)
            messages[id] = Message(text: L10n.text("Удалено из папки Switchboard.", "Removed from Switchboard's folder."), isError: false)
        } catch { messages[id] = Message(text: error.localizedDescription, isError: true) }
        await reloadRecords()
        return records[id] == nil
    }
}

extension DeskModel {
    /// Installs or updates the agent's pinned CLI archive, then connects it again (a running shared engine restarts
    /// only when the app is idle, as for every reconnect).
    func installCatalogAgent(_ id: AgentConnectionID) async {
        guard let link = profile(id)?.installation?.catalog else { return }
        guard await agentCatalog.install(link) != nil else { return }
        refreshInstallations()
        if agentState(id).installed { await connect(id) }
    }

    /// Stops the agent and removes its Switchboard-managed CLI install.
    func removeCatalogAgent(_ id: AgentConnectionID) async {
        guard let link = profile(id)?.installation?.catalog, !anyBusy else { return }
        let wasConnected = agentState(id).connected
        await stopAgent(id)
        await agentCatalog.remove(link.id)
        refreshInstallations()
        if wasConnected && agentState(id).installed { await connect(id) }
    }
}

/// Install, pinned-version update, and remove controls for one app-managed agent in Settings → Accounts.
struct AgentCatalogInstallRows: View {
    @ObservedObject var model: DeskModel
    @ObservedObject var catalog: AgentCatalogController
    let id: AgentConnectionID
    let link: AgentCatalogLink
    let productName: String

    var body: some View {
        let operation = catalog.operations[link.id]
        let record = catalog.records[link.id]
        let installed = model.agentState(id).installed
        if !installed {
            Button(L10n.text("Установить \(productName)", "Install \(productName)")) { Task { await model.installCatalogAgent(id) } }
                .buttonStyle(DeskButtonStyle(kind: .primary, compact: true))
                .disabled(operation != nil || model.anyBusy)
        } else if let record, record.version != link.version {
            Button(L10n.text("Обновить до \(link.version)", "Update to \(link.version)")) { Task { await model.installCatalogAgent(id) } }
                .buttonStyle(DeskButtonStyle(kind: .primary, compact: true))
                .disabled(operation != nil || model.anyBusy)
        }
        if let operation {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(operation == .installing ? L10n.text("Установка… (может занять несколько минут)", "Installing… (may take a few minutes)")
                     : L10n.text("Удаление…", "Removing…")).font(.ui(.caption)).foregroundStyle(.secondary)
            }
        } else if let message = catalog.messages[link.id] {
            Label(message.text, systemImage: message.isError ? "exclamationmark.triangle" : "checkmark.circle")
                .font(.ui(.caption)).foregroundStyle(message.isError ? AnyShapeStyle(DeskPalette.problem) : AnyShapeStyle(.secondary)).textSelection(.enabled)
        }
        if let record {
            DisclosureGroup(L10n.text("Управление установкой · \(record.version)", "Installation details · \(record.version)")) {
                VStack(alignment: .leading, spacing: .ui(6)) {
                    LabeledContent(L10n.text("Установлено приложением", "Installed by Switchboard"), value: record.version)
                    if record.checksum == .unverified {
                        Text(L10n.text("Контрольная сумма архива не проверялась.", "The archive checksum was not verified."))
                            .font(.ui(.caption)).foregroundStyle(.secondary)
                    }
                    Button(L10n.text("Удалить \(productName)", "Remove \(productName)"), role: .destructive) { Task { await model.removeCatalogAgent(id) } }
                        .buttonStyle(DeskButtonStyle(compact: true))
                        .foregroundStyle(DeskPalette.problem)
                        .disabled(operation != nil || model.anyBusy)
                }
                .padding(.top, .ui(6))
            }
            .font(.ui(.caption))
            .foregroundStyle(.secondary)
        }
    }
}
