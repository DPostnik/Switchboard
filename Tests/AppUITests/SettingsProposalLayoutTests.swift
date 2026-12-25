import AgentContract
import AppKit
import AppCore
import SwiftUI
import Testing
@testable import AppUI

/// Exercise SwiftUI's minimum-size proposal, which a normal wide card snapshot misses.
private struct ProposalWarningLayoutProbe: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let minimum = subviews[0].sizeThatFits(.zero)
        #expect(minimum.height < 100, "The warning must not impose a tall minimum on both split-view columns")
        let readable = subviews[0].sizeThatFits(ProposedViewSize(width: 600, height: nil))
        #expect(readable.height > 0)
        #expect(readable.height < 200)
        return readable
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

/// Probes `ActionView` with both zero-width minimum proposals that `NavigationSplitView` issues.
private struct ActionCardLayoutProbe: Layout {
    let label: String
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let zero = subviews[0].sizeThatFits(.zero)
        #expect(zero.height < 260, "\(label): zero proposal height \(zero.height) must stay bounded")
        let narrowUnbounded = subviews[0].sizeThatFits(ProposedViewSize(width: 0, height: nil))
        #expect(narrowUnbounded.height < 460, "\(label): zero-width height \(narrowUnbounded.height) must stay bounded")
        let readable = subviews[0].sizeThatFits(ProposedViewSize(width: 600, height: nil))
        #expect(readable.height > 0 && readable.height < 520, "\(label): readable height \(readable.height) out of range")
        return readable
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

@Suite(.serialized) @MainActor
struct SettingsProposalLayoutTests {
    // The language is passed to the view, never switched for the process: tests run in parallel in one process and
    // other suites (the Claude adapter's localized launch arguments) read the process language at the same time.
    @Test func boundaryWarningsAcceptTheSplitViewMinimumHeight() {
        for language in [AppLanguage.russian, .english] {
            for effect in [SettingsProposalBoundaryNote.Effect.noExtraAccess(set: nil), .leavesBoundary(set: nil)] {
                let notes = [SettingsProposalBoundaryNote(projectID: UUID(), command: "scripts/chat-lookup.sh",
                                                         provider: "Claude", effect: effect)]
                let text = SettingsProposalBoundarySummary.text(notes, language: language) ?? ""
                #expect(text.hasPrefix(language == .russian ? "Внимание:" : "Warning:"))
                let host = NSHostingView(rootView: ProposalWarningLayoutProbe {
                    SettingsProposalBoundarySummary(notes: notes, language: language)
                })
                host.frame = NSRect(x: 0, y: 0, width: 600, height: 200)
                host.layoutSubtreeIfNeeded()
                #expect(host.fittingSize.height > 0)
            }
        }
    }

    @Test func actionViewBoundsHeightUnderSplitViewMinimumSizeProbes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("action-layout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("state.sqlite")),
                              capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
                              summaryResources: nil, summaryHome: root,
                              jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
        let project = Project(path: root.path)
        let session = AgentSessionReference(connection: AgentIntegrationFactory.antigravityProfile.connection, nativeID: "layout-session")
        let chat = Chat(session: session, projectID: project.id, title: "Layout", model: "")
        model.state.projects = [project]
        model.state.chats = [chat]
        model.state.chats[0].roleID = AgentRoleID.developer

        let longCommand = "python3 scripts/verify-project.py wait --title \"Wave 0A-2: Fix perf probe sandbox cache paths and post-cleanup WorkspaceModel init\" && "
            + "python3 scripts/verify-project.py publish 37c775f1d7444507a294965233ddd6ac --message \"Wave 0A-2: Fix perf probe sandbox cache paths and post-cleanup WorkspaceModel init\" "
            + "--expected-remote-base 4acdcd4651000117a92e7409c16516aec4547151 && git fetch origin && git reset --hard origin/main && git rev-parse --short HEAD && git status --short"
        let longText = String(repeating: "A very long action description with path /Users/example/project/file.swift. ", count: 12)
        let field = AgentInteraction.Field(id: "q1", text: longText, options: [
            .init(label: "Option one", description: longText)
        ], secret: false, required: true)
        let cases: [(String, AgentInteraction)] = [
            ("approval", AgentInteraction(id: UUID(), session: session, turn: "t1", kind: .approval(canAllow: true),
                                          reason: longCommand, details: longCommand, command: longCommand, workingDirectory: root.path)),
            ("form", AgentInteraction(id: UUID(), session: session, turn: "t1", kind: .form(message: longText, fields: [field]),
                                      reason: nil, details: longText)),
            ("link", AgentInteraction(id: UUID(), session: session, turn: "t1", kind: .link(message: longText, url: URL(string: "https://example.com")!),
                                      reason: nil, details: longText)),
            ("unsupported", AgentInteraction(id: UUID(), session: session, turn: "t1", kind: .unsupported(message: longText),
                                             reason: nil, details: longText)),
            ("questions", AgentInteraction(id: UUID(), session: session, turn: "t1", kind: .questions([field]),
                                           reason: nil, details: longText))
        ]
        for (label, interaction) in cases {
            let action = PendingAction(interaction: interaction, threadID: chat.id)
            let host = NSHostingView(rootView: ActionCardLayoutProbe(label: label) {
                ActionView(action: action, model: model)
            })
            host.frame = NSRect(x: 0, y: 0, width: 600, height: 600)
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize.height > 0)
        }
        await model.shutdown()
    }
}

/// Swift Testing runs the whole test target in parallel in one process, and the app language is process-global
/// (`L10n`). A test that switches it changes the strings other tests build at the same moment, for example the Claude
/// adapter's localized launch arguments, which then no longer match a warm process. Pass `language:` instead.
/// Two forms switch it: the `use` function of `L10n`, and the language preference in the argument domain, which `L10n` reads once on
/// first use and SwiftUI's `@AppStorage` reads on every render.
/// A file may switch the language only when listed here with a reason and an isolation that excludes every other test.
private let languageSwitchAllowed: [String: String] = [
    // Opt-in render probes of whole app views (`WorkspaceView`, `JobEditor`) that read the process language in many places.
    // Each is disabled unless its own environment variable is set, and is run alone with `--filter`,
    // so no other test shares the process.
    "ClaudeModelSelectorTests.swift": "opt-in render probe, run alone",
    "ProjectVisibilityTests.swift": "opt-in render probe, run alone",
    "JobSchedulerTests.swift": "opt-in render probe, run alone",
    "WorkspaceModeTests.swift": "opt-in render probe, run alone via SWITCHBOARD_OVERVIEW_CAPTURE",
    "OverviewTests.swift": "opt-in render probe, run alone via SWITCHBOARD_OVERVIEW_CAPTURE",
    "PublicDemoCaptureTests.swift": "opt-in demo capture, run alone via SWITCHBOARD_PUBLIC_CAPTURE=1",
]

/// Whether a test source switches the process language, in either form. Split so that string literals in this file
/// do not match themselves.
func switchesProcessLanguage(_ source: String) -> Bool {
    let compact = source.filter { !$0.isWhitespace }
    return compact.contains("L10n" + ".use(")
        || (compact.contains("setVolatile" + "Domain(") && compact.contains("AppLanguage" + ".preferenceKey"))
        || compact.contains("\"interface" + "Language\"")
}

@Test func languageSwitchScannerFindsPlantedViolations() {
    let use = "L10n" + ".use(.english)"
    let spacedUse = "L10n" + " . use ( .russian )"
    let domain = "UserDefaults.standard.setVolatile" + "Domain([AppLanguage" + ".preferenceKey: \"en\"], forName: UserDefaults.argumentDomain)"
    let literal = "defaults.set(\"ru\", forKey: \"interface" + "Language\")"
    for planted in [use, spacedUse, domain, literal] { #expect(switchesProcessLanguage("func f() {\n    \(planted)\n}"), "\(planted)") }
    for clean in ["L10n.text(\"a\", \"b\", language: .english)", "let language = L10n.language", "SettingsProposalBoundarySummary(notes: [], language: .russian)"] {
        #expect(!switchesProcessLanguage(clean), "\(clean)")
    }
}

@Test func noTestSwitchesTheProcessLanguage() throws {
    let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    var offenders: [String] = [], found: Set<String> = []
    var scanned = 0
    let files = FileManager.default.enumerator(at: tests, includingPropertiesForKeys: nil)
    while let file = files?.nextObject() as? URL {
        guard file.pathExtension == "swift" else { continue }
        scanned += 1
        guard switchesProcessLanguage(try String(contentsOf: file, encoding: .utf8)) else { continue }
        found.insert(file.lastPathComponent)
        if languageSwitchAllowed[file.lastPathComponent] == nil { offenders.append(file.lastPathComponent) }
    }
    #expect(scanned > 10)
    #expect(offenders.isEmpty, "Pass the language as a parameter instead of switching it for the process: \(offenders.sorted())")
    // A stale exception would silently allow a future switch in that file.
    #expect(Set(languageSwitchAllowed.keys).subtracting(found).isEmpty, "Remove exceptions that no longer switch: \(Set(languageSwitchAllowed.keys).subtracting(found).sorted())")
}
