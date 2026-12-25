import AppCore
import AppTranscript
import SwiftUI

/// Settings: which editor files open in.
struct EditorPreferenceSettings: View {
    @AppStorage(ExternalEditors.preferenceKey) private var saved = ""
    var body: some View {
        AppSettingsCard(L10n.text("Редактор кода", "Code editor")) {
            AppLabeledSelect(
                title: L10n.text("Открывать файлы в", "Open files in"),
                selection: Binding(
                    get: { EditorLauncher.preferred?.id ?? ExternalEditors.systemID },
                    set: { saved = $0 }),
                options: EditorLauncher.installed.map { AppSelectOption(value: $0.id, title: $0.title) }
                    + [AppSelectOption(value: ExternalEditors.systemID, title: L10n.text("Программа по умолчанию", "Default app"))]
            )
            Text(L10n.text("Открывает файлы из чата, дерева файлов и предпросмотра сразу на нужной строке.",
                           "Opens files from chats, the file tree, and previews directly at the right line."))
                .font(.ui(.caption)).foregroundStyle(.secondary)
        }
        .onAppear { EditorLauncher.refresh() }
        .id(saved)
    }
}
