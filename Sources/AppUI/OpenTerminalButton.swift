import AppCore
import AppTranscript
import SwiftUI

/// Opens a terminal window in the chat's working folder (its worktree, if it has one), from the chat's "…" menu. With several
/// terminals installed it is a submenu; ⌃⌘T (`ChatPanelCommands`) uses the one chosen last time.
struct OpenTerminalMenu: View {
    let folder: String

    var body: some View {
        let installed = EditorLauncher.installedTerminals
        let label = Label(L10n.text("Терминал (⌃⌘T)", "Terminal (⌃⌘T)"), systemImage: "apple.terminal")
        if installed.count > 1 {
            Menu {
                ForEach(installed, id: \.terminal.id) { found in
                    Button(EditorLauncher.openTitle(found.terminal.title)) {
                        EditorLauncher.openTerminal(folder, terminal: found)
                    }
                }
            } label: { label }
        } else {
            Button { EditorLauncher.openTerminal(folder) } label: { label }.disabled(installed.isEmpty)
        }
    }
}
