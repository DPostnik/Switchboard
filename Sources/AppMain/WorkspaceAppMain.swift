import AppUI

@main enum WorkspaceAppMain {
    @MainActor static func main() async { await AppEntry.main() }
}
