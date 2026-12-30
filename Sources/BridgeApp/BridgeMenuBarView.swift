import AppKit
import BridgeCore
import SwiftUI
import SwitchboardShared

struct BridgeMenuBarView: View {
    @Bindable var model: BridgeModel
    @State private var address = ""
    @State private var code = ""
    @State private var port = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if let port = model.portToApprove { approval(port) }
            if let message = model.message { Text(message).font(.callout).fixedSize(horizontal: false, vertical: true) }
            switch model.status.state {
            case .unpaired: pairing
            case .authRevoked: pairing
            case .connected, .reconnecting: ports
            case .connecting, .challengeFailed, .updateRequired: EmptyView()
            }
            Divider()
            footer
        }
        .padding(12)
        .frame(width: 340)
        .onAppear { model.refreshLoginItem() }
        // `L10n` is not observable, so another language builds the texts again.
        .id(model.language)
    }

    // MARK: connection

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: "Switchboard Bridge").font(.headline)
                Spacer()
                if model.isBusy { ProgressView().controlSize(.small) }
                if model.status.state != .connected, model.status.state != .connecting {
                    Button(L10n.text("Повторить", "Retry")) { model.retry() }.disabled(model.isBusy)
                }
            }
            Text(stateText).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if model.status.refusals.values.contains(.tunnelLimit) {
                Label(L10n.text("Слишком много соединений: Mac Studio отклоняет новые. Закрой лишние вкладки.",
                                "Too many connections: the Mac Studio refuses new ones. Close some tabs."), systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var stateText: String {
        let host = model.status.server?.host ?? ""
        return switch model.status.state {
        case .unpaired: L10n.text("Не спарен с Mac Studio", "Not paired with a Mac Studio")
        case .connecting: L10n.text("Подключение к \(host)…", "Connecting to \(host)…")
        case .connected: L10n.text("Подключён к \(host)", "Connected to \(host)")
        case .reconnecting: L10n.text("Нет связи с \(host). Подключение повторяется.", "No connection to \(host). Trying again.")
        case .challengeFailed: L10n.text("\(host) не подтвердил спаривание. Порты закрыты.", "\(host) did not prove the pairing. The ports are closed.")
        case .authRevoked: L10n.text("Mac Studio отклонил спаривание. Проверь время на этом Mac или спарь его заново.",
                                     "The Mac Studio refused the pairing. Check the clock of this Mac or pair it again.")
        case .updateRequired(let version): BridgeModel.text(version)
        }
    }

    private var pairing: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField(L10n.text("Адрес Mac Studio", "Mac Studio address"), text: $address, prompt: Text(verbatim: "mac-studio.example.ts.net"))
            TextField(L10n.text("Код спаривания", "Pairing code"), text: $code, prompt: Text(L10n.text("Код спаривания", "Pairing code")))
                .onSubmit(pair)
            Text(L10n.text("Код: Switchboard на Mac Studio → Настройки → Direct Tailscale.", "Code: Switchboard on the Mac Studio → Settings → Direct Tailscale."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button(L10n.text("Спарить", "Pair"), action: pair).disabled(model.isBusy || address.isEmpty || code.isEmpty)
        }
        .textFieldStyle(.roundedBorder)
    }
    private func pair() {
        model.pair(address: address, code: code)
        code = ""
    }

    // MARK: ports

    private var ports: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.status.mappings.isEmpty {
                Text(L10n.text("Нет запущенных dev-серверов", "No dev servers are running")).font(.callout).foregroundStyle(.secondary)
            } else {
                ViewThatFits(in: .vertical) {
                    portList
                    ScrollView { portList }
                }
                .frame(maxHeight: 320)
            }
            HStack {
                TextField(L10n.text("Порт Mac Studio", "Mac Studio port"), text: $port, prompt: Text(L10n.text("Порт Mac Studio", "Mac Studio port")))
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(openPort)
                Button(L10n.text("Открыть", "Open"), action: openPort).disabled(model.isBusy || UInt16(port) == nil)
            }
        }
    }
    private func openPort() {
        guard let number = UInt16(port) else { return }
        model.open(number)
        port = ""
    }

    private var portList: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(model.status.mappings, id: \.remotePort) { mapping in
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: title(mapping)).monospacedDigit()
                        if let detail = detail(mapping) {
                            Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer()
                    Button(L10n.text("Открыть", "Open")) { model.open(mapping.remotePort) }.disabled(model.isBusy)
                    if mapping.status != .capQueued { actions(mapping) }
                }
            }
        }
    }

    private func actions(_ mapping: DirectBridgePortMapping) -> some View {
        Menu {
            Toggle(L10n.text("Освободить порт \(String(mapping.remotePort)) (другой порт)", "Release Port \(String(mapping.remotePort)) (Use Fallback)"),
                   isOn: Binding(get: { isReleased(mapping) }, set: { model.setReleased(mapping.remotePort, $0) }))
            Button(L10n.text("Закрыть порт", "Stop Forwarding")) { model.stopForwarding(mapping.remotePort) }
        } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel(L10n.text("Действия с портом \(String(mapping.remotePort))", "Actions for port \(String(mapping.remotePort))"))
    }

    /// A replacement without a conflict is the user's own choice.
    private func isReleased(_ mapping: DirectBridgePortMapping) -> Bool { mapping.status == .fallback && mapping.conflictOwner == nil }

    private func title(_ mapping: DirectBridgePortMapping) -> String {
        mapping.status == .fallback ? ":\(mapping.remotePort) → :\(mapping.localPort)" : ":\(mapping.remotePort)"
    }

    private func detail(_ mapping: DirectBridgePortMapping) -> String? {
        switch model.status.refusals[mapping.remotePort] {
        case .portRefused: return L10n.text("Сервер на Mac Studio не отвечает", "The server on the Mac Studio does not answer")
        case .portDenied: return L10n.text("Mac Studio не открывает этот порт", "The Mac Studio does not open this port")
        case .approvalRequired: return L10n.text("Нужно подтверждение: нажми «Открыть»", "Needs your confirmation: click Open")
        case .tunnelLimit, nil: break
        }
        switch mapping.status {
        case .exact: return nil
        case .capQueued: return L10n.text("В очереди: открыто максимум портов", "Queued: the maximum number of ports is open")
        case .error: return L10n.text("Не удалось занять локальный порт", "No local port could be opened")
        case .fallback:
            return isReleased(mapping) ? L10n.text("Порт освобождён тобой", "You released this port")
                : L10n.text("Порт занят: \(BridgeModel.owner(of: mapping))", "In use by \(BridgeModel.owner(of: mapping))")
        }
    }

    private func approval(_ port: UInt16) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.text("Порт \(String(port)) открыл не агент. Открыть его на этом Mac?", "No agent started port \(String(port)). Open it on this Mac?"))
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(L10n.text("Открыть порт", "Open Port")) { model.approve(port) }
                Button(L10n.text("Отмена", "Cancel")) { model.cancelApproval() }
            }
        }
        .padding(8)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(L10n.text("Запускать при входе", "Launch at Login"),
                   isOn: Binding(get: { model.loginItem == .enabled }, set: { model.setLaunchAtLogin($0) }))
            if model.loginItem == .requiresApproval {
                Text(L10n.text("Разреши Switchboard Bridge в Системных настройках → Объекты входа.", "Allow Switchboard Bridge in System Settings → Login Items."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Picker(L10n.text("Терминал", "Terminal"), selection: $model.terminal) {
                ForEach(model.terminals, id: \.self) { Text(verbatim: $0.name).tag($0) }
            }
            Picker(L10n.text("Язык", "Language"), selection: $model.language) {
                ForEach(AppLanguage.allCases, id: \.self) { Text(verbatim: $0.nativeName).tag($0) }
            }
            HStack {
                Text(verbatim: "\(model.version.version) (\(model.version.build))").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if model.status.server != nil {
                    Button(L10n.text("Удалить спаривание", "Unpair")) { model.forget() }.disabled(model.isBusy)
                }
                Button(L10n.text("Завершить", "Quit")) { NSApplication.shared.terminate(nil) }.keyboardShortcut("q")
            }
        }
    }
}

/// A link asked for a pairing. Any page can do that, so the window shows the address and waits for the user.
struct BridgePairConfirmation: View {
    let model: BridgeModel
    let proposal: BridgeModel.PairingProposal

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.text("Спарить этот Mac с Mac Studio?", "Pair this Mac with the Mac Studio?")).font(.headline)
            Text(verbatim: proposal.address.origin).monospaced().textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Text(L10n.text("Запрос пришёл по ссылке. Подтверди, только если это твой Mac Studio.", "The request came from a link. Confirm it only if this is your Mac Studio."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if model.status.server != nil {
                Text(L10n.text("Новое спаривание заменит текущее.", "The new pairing replaces the current one."))
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(L10n.text("Отмена", "Cancel"), role: .cancel) { model.closeProposal() }.keyboardShortcut(.cancelAction)
                // No Return shortcut: the window can appear while the user types.
                Button(L10n.text("Спарить", "Pair")) { model.confirmProposal() }.disabled(model.isBusy)
            }
        }
        .padding(16)
        .frame(width: 380)
    }
}
