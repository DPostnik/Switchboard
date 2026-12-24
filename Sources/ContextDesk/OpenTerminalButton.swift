import ContextCore
import ContextTranscript
import SwiftUI

/// Opens a terminal window in the chat's working folder (its worktree, if it has one), in the terminal chosen last time;
/// with several terminals installed, the submenu picks another one.
struct OpenTerminalMenu: View {
    let folder: String

    var body: some View {
        let installed = EditorLauncher.installedTerminals
        let label = Label(L10n.text("Терминал", "Terminal"), systemImage: "apple.terminal")
        if installed.count > 1 {
            Menu {
                ForEach(installed, id: \.terminal.id) { found in
                    Button(EditorLauncher.openTitle(found.terminal.title)) { EditorLauncher.openTerminal(folder, terminal: found) }
                }
            } label: { label } primaryAction: { EditorLauncher.openTerminal(folder) }
        } else {
            Button { EditorLauncher.openTerminal(folder) } label: { label }.disabled(installed.isEmpty)
        }
    }
}

/// View menu: the open chat's project files and terminal. The shortcuts live here because a closed "⋯" menu has none.
struct ChatFolderCommands: View {
    let model: DeskModel
    @ObservedObject var menu: AppMenuState

    var body: some View {
        Group {
            Button(L10n.text("Файлы проекта", "Project Files")) { if folder != nil { model.navigation.filesToggle.send() } }
                .keyboardShortcut("e", modifiers: [.command, .shift])
            Button(L10n.text("Терминал в папке чата", "Terminal in the Chat’s Folder")) { if let folder { EditorLauncher.openTerminal(folder) } }
                .keyboardShortcut("t", modifiers: [.command, .control])
        }.disabled(!menu.hasProject)
    }
    private var folder: String? { model.showingPage ? nil : model.selectedWorkingDirectory }
}
