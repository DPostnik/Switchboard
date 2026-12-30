import AppKit
import BridgeCore
import SwiftUI
import SwitchboardShared

@main struct BridgeAppMain: App {
    private let version = BridgeVersionInfo.current()

    var body: some Scene {
        MenuBarExtra("Switchboard Bridge", systemImage: "point.3.connected.trianglepath.dotted") {
            Text(verbatim: "Switchboard Bridge \(version.version) (\(version.build))")
            Text(L10n.text("Версия протокола: \(version.protocolVersion)", "Protocol version: \(version.protocolVersion)"))
            Divider()
            Button(L10n.text("Завершить Switchboard Bridge", "Quit Switchboard Bridge")) { NSApplication.shared.terminate(nil) }
                .keyboardShortcut("q")
        }
    }
}
