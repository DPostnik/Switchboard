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

/// Runs a check on the size a view reports for the proposals the split view makes.
private struct SizeProbe: Layout {
    /// Layout of a hosted view runs on the main thread, where the check was made.
    nonisolated(unsafe) let check: (LayoutSubview) -> Void
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { check(subviews[0]); return CGSize(width: 600, height: 600) }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {}
}

@MainActor private func probe(_ view: some View, _ check: @escaping (LayoutSubview) -> Void) {
    var ran = false
    let host = NSHostingView(rootView: SizeProbe(check: { ran = true; check($0) }) { view })
    host.frame = NSRect(x: 0, y: 0, width: 600, height: 600)
    host.layoutSubtreeIfNeeded()
    #expect(ran)
}

private let wrappingText = String(repeating: "A long line that wraps at every letter in a column without width. ", count: 40)

@Test @MainActor func splitColumnTakesTheOfferedSizeAndNoMore() {
    probe(SplitColumn(minimumHeight: 320) { Text(wrappingText).fixedSize(horizontal: false, vertical: true) }) { column in
        #expect(column.sizeThatFits(ProposedViewSize(width: 0, height: nil)) == CGSize(width: 0, height: 320))
        #expect(column.sizeThatFits(.zero) == CGSize(width: 0, height: 320))
        #expect(column.sizeThatFits(ProposedViewSize(width: 500, height: 700)) == CGSize(width: 500, height: 700))
        #expect(column.sizeThatFits(.infinity) == CGSize(width: CGFloat.infinity, height: .infinity))
    }
    probe(SplitColumn { Text(wrappingText) }) { #expect($0.sizeThatFits(ProposedViewSize(width: 0, height: nil)).height == 0) }
}

@Test @MainActor func cappedViewsTakeTheirOwnHeightUpToTheCap() {
    let zeroWidth = [ProposedViewSize.zero, ProposedViewSize(width: 0, height: nil)], offer = ProposedViewSize(width: 400, height: nil)
    func check(_ capped: some View, _ short: some View) {
        probe(capped) { view in
            for proposal in zeroWidth { #expect(view.sizeThatFits(proposal).height == 0) }
            #expect(view.sizeThatFits(offer).height == 150)
            // Must stay inflexible under a VStack's zero/small height probe so a sibling ScrollView cannot crush it.
            #expect(view.sizeThatFits(ProposedViewSize(width: 400, height: 0)).height == 150)
            #expect(view.sizeThatFits(ProposedViewSize(width: 400, height: 80)).height == 150)
        }
        probe(short) { #expect($0.sizeThatFits(offer).height == 40) }
    }
    check(CappedHeightLayout(maxHeight: 150) { Text(wrappingText).fixedSize(horizontal: false, vertical: true) },
          CappedHeightLayout(maxHeight: 150) { Color.clear.frame(height: 40) })
    check(BoundedVerticalScroll(maxHeight: 150) { Text(wrappingText) }, BoundedVerticalScroll(maxHeight: 150) { Color.clear.frame(height: 40) })
}

/// Counts how often its content is measured; it has the given height at any width.
private struct CountingLayout: Layout {
    final class Counter: @unchecked Sendable { var calls = 0 }
    let counter: Counter
    let height: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        counter.calls += 1
        return CGSize(width: proposal.width ?? 100, height: height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {}
}

@Test @MainActor func cappedViewsMeasureOncePerWidthAndFollowTheirContent() {
    let heights: [CGFloat?] = [nil, 0, 10, 80, 150, 400, .infinity]
    let counter = CountingLayout.Counter()
    probe(CappedHeightLayout(maxHeight: 150) { CountingLayout(counter: counter, height: 90) { Color.clear } }) { view in
        counter.calls = 0
        for height in heights { #expect(view.sizeThatFits(ProposedViewSize(width: 410, height: height)) == CGSize(width: 410, height: 90)) }
        #expect(counter.calls <= 1)
    }
    probe(BoundedVerticalScroll(maxHeight: 150) { Text(wrappingText) }) { view in
        for width in [400, 300, 400] as [CGFloat] {
            for height in heights { #expect(view.sizeThatFits(ProposedViewSize(width: width, height: height)).height == 150) }
        }
    }
    // The cached size must not outlive a change of the content or of the cap.
    func column(_ height: CGFloat, cap: CGFloat) -> some View {
        VStack(spacing: 0) {
            BoundedVerticalScroll(maxHeight: cap) { Color.clear.frame(height: height) }
            CappedHeightLayout(maxHeight: cap) { Color.clear.frame(height: height) }
        }.frame(width: 400)
    }
    let host = NSHostingView(rootView: column(40, cap: 150))
    for (height, cap, expected) in [(40, 150, 80), (90, 150, 180), (500, 150, 300), (500, 200, 400), (40, 200, 80)] as [(CGFloat, CGFloat, CGFloat)] {
        host.rootView = column(height, cap: cap)
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height == expected, "content \(height), cap \(cap)")
    }
}

@Test @MainActor func chatPaneKeepsTheFieldAndAPartOfTheConversation() {
    /// Frames of the five slots, from the top edge, for the given natural heights.
    func frames(top: CGFloat = 0, cards: CGFloat = 0, strips: CGFloat = 0, bottom: CGFloat = 150, in height: CGFloat = 600) -> [Int: CGRect] {
        var found: [Int: CGRect] = [:]
        func slot(_ index: Int, _ natural: CGFloat?) -> some View {
            Color.clear.frame(minHeight: 0, idealHeight: natural, maxHeight: natural ?? .infinity)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("pane")) } action: { found[index] = $0 }
        }
        let host = NSHostingView(rootView: ChatPaneLayout { slot(0, top); slot(1, nil); slot(2, cards); slot(3, strips); slot(4, bottom) }
            .frame(width: 600, height: height).coordinateSpace(.named("pane")))
        host.frame = NSRect(x: 0, y: 0, width: 600, height: height)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        return found
    }
    func close(_ value: CGFloat?, _ expected: CGFloat) -> Bool { value.map { abs($0 - expected) < 1 } ?? false }

    let empty = frames()
    #expect(close(empty[1]?.height, 450) && close(empty[2]?.height, 0) && close(empty[4]?.minY, 450), "\(empty)")
    let card = frames(cards: 100)
    #expect(close(card[1]?.height, 350) && close(card[2]?.height, 100), "\(card)")
    let tall = frames(cards: 5000)
    #expect(close(tall[1]?.height, 126) && close(tall[2]?.height, 324) && close(tall[4]?.minY, 450) && close(tall[4]?.maxY, 600), "\(tall)")
    let all = frames(top: 5000, cards: 5000, strips: 5000, bottom: 5000)
    #expect(close(all[4]?.height, 330) && close(all[0]?.height, 67.5) && close(all[3]?.maxY, 270) && close(all[4]?.maxY, 600), "\(all)")
    #expect(close(all[1]?.height, 60), "\(all)")

    probe(ChatPaneLayout { ForEach(0..<5, id: \.self) { _ in Text(wrappingText) } }) {
        #expect($0.sizeThatFits(ProposedViewSize(width: 0, height: nil)) == .zero)
    }
}

/// Finds panes of split views and inspectors without `SplitColumn`. It fails closed: a pane it cannot read counts as unwrapped.
struct SplitPaneScanner {
    private let code: [UInt8]

    init(_ source: String) { code = Self.blanked(Array(source.utf8)) }

    /// The containers with a bare pane, as `HSplitView:<line>`.
    func violations() -> [String] {
        var found: [String] = []
        for name in ["NavigationSplitView", "HSplitView", "VSplitView", ".inspector"] {
            for start in occurrences(of: name) {
                var next = skipSpace(start + name.utf8.count)
                guard next < code.count, code[next] == UInt8(ascii: "{") || code[next] == UInt8(ascii: "(") else { continue }
                if code[next] == UInt8(ascii: "(") { next = skipSpace(end(of: next)) }
                var panes: [Range<Int>] = []
                while next < code.count, code[next] == UInt8(ascii: "{") {
                    let close = end(of: next)
                    panes.append(next + 1..<close - 1)
                    // `detail: { … }` after the first closure.
                    var label = skipSpace(close)
                    let word = label
                    while label < code.count, Self.isWord(code[label]) { label += 1 }
                    guard label > word, label < code.count, code[label] == UInt8(ascii: ":") else { break }
                    next = skipSpace(label + 1)
                }
                var wrapped = !panes.isEmpty && panes.allSatisfy { isWrapped($0) }
                if name == ".inspector" { wrapped = wrapped && baseIsWrapped(at: start) }
                if !wrapped { found.append("\(name):\(code[..<start].count { $0 == UInt8(ascii: "\n") } + 1)") }
            }
        }
        return found
    }

    /// Every statement of a pane starts with `SplitColumn`, or names a property of the same file whose body does.
    private func isWrapped(_ body: Range<Int>, depth: Int = 0) -> Bool {
        let views = statements(in: body)
        return !views.isEmpty && views.allSatisfy { statement in
            let name = word(at: statement.lowerBound)
            if name == "SplitColumn" { return true }
            guard depth < 3, !name.isEmpty else { return false }
            let bodies = occurrences(of: "var " + name).compactMap { start -> Range<Int>? in
                guard let open = code[start...].firstIndex(where: { $0 == UInt8(ascii: "{") || $0 == UInt8(ascii: "=") }), code[open] == UInt8(ascii: "{") else { return nil }
                return open + 1..<end(of: open) - 1
            }
            return !bodies.isEmpty && bodies.allSatisfy { isWrapped($0, depth: depth + 1) }
        }
    }

    /// The view `.inspector` is attached to: the statement around it in the nearest block.
    private func baseIsWrapped(at position: Int) -> Bool {
        var depth = 0, open = position - 1
        while open >= 0 {
            if ")]}".utf8.contains(code[open]) { depth += 1 }
            if "([{".utf8.contains(code[open]) { if depth == 0 { break }; depth -= 1 }
            open -= 1
        }
        guard open >= 0, code[open] == UInt8(ascii: "{") else { return false }
        return statements(in: open + 1..<end(of: open) - 1).last { $0.lowerBound <= position }.map { isWrapped($0) } ?? false
    }

    /// The view expressions of a block: each starts on its own line, and a line that starts with `.` continues the one above.
    private func statements(in body: Range<Int>) -> [Range<Int>] {
        var starts: [Int] = [], depth = 0, fresh = true
        for index in body {
            let byte = code[index]
            if depth == 0, byte == UInt8(ascii: "\n") || byte == UInt8(ascii: ";") { fresh = true; continue }
            if byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\n") { continue }
            if fresh, depth == 0, byte != UInt8(ascii: ".") { starts.append(index) }
            fresh = false
            if "([{".utf8.contains(byte) { depth += 1 }
            if ")]}".utf8.contains(byte) { depth -= 1 }
        }
        return starts.enumerated().compactMap { offset, start in
            let end = offset + 1 < starts.count ? starts[offset + 1] : body.upperBound
            switch word(at: start) {
            case "let": return nil
            case "return": return skipSpace(start + 6)..<end
            default: return start..<end
            }
        }
    }

    func occurrences(of name: String) -> [Int] {
        let name = Array(name.utf8)
        return code.indices.filter { start in
            code[start] == name[0] && code[start...].starts(with: name)
                && (name[0] == UInt8(ascii: ".") || start == 0 || !Self.isWord(code[start - 1]))
                && (start + name.count == code.count || !Self.isWord(code[start + name.count]))
        }
    }
    private func word(at start: Int) -> String { String(decoding: code[start...].prefix { Self.isWord($0) }, as: UTF8.self) }
    private func skipSpace(_ start: Int) -> Int { code[min(start, code.count)...].firstIndex { $0 != UInt8(ascii: " ") && $0 != UInt8(ascii: "\n") } ?? code.count }
    /// The index after the bracket that closes the one at `open`.
    private func end(of open: Int) -> Int {
        var depth = 0
        for index in open..<code.count {
            if "([{".utf8.contains(code[index]) { depth += 1 }
            if ")]}".utf8.contains(code[index]) { depth -= 1; if depth == 0 { return index + 1 } }
        }
        return code.count
    }
    private static func isWord(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: "_") || (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }

    /// Comments and string literals become spaces, so a bracket or a name in them does not count.
    private static func blanked(_ source: [UInt8]) -> [UInt8] {
        var code = source, index = 0
        let quote = UInt8(ascii: "\""), hash = UInt8(ascii: "#"), newline = UInt8(ascii: "\n")
        func at(_ position: Int, _ text: [UInt8]) -> Bool { source[min(position, source.count)...].starts(with: text) }
        func blank(to end: Int) {
            while index < min(end, source.count) { if source[index] != newline { code[index] = UInt8(ascii: " ") }; index += 1 }
        }
        func string(hashes: Int) {
            let marks = [UInt8](repeating: hash, count: hashes)
            let delimiter = [UInt8](repeating: quote, count: at(index + hashes, [quote, quote, quote]) ? 3 : 1)
            blank(to: index + hashes + delimiter.count)
            while index < source.count, !at(index, delimiter + marks) {
                if at(index, [UInt8(ascii: "\\")] + marks) {
                    blank(to: index + 1 + hashes)
                    guard at(index, [UInt8(ascii: "(")]) else { blank(to: index + 1); continue }
                    // An interpolation has its own strings and brackets.
                    var depth = 0
                    repeat {
                        if at(index, [quote]) { string(hashes: 0); continue }
                        if at(index, [UInt8(ascii: "(")]) { depth += 1 }
                        if at(index, [UInt8(ascii: ")")]) { depth -= 1 }
                        blank(to: index + 1)
                    } while depth > 0 && index < source.count
                } else { blank(to: index + 1) }
            }
            blank(to: index + delimiter.count + hashes)
        }
        let slash = UInt8(ascii: "/"), star = UInt8(ascii: "*")
        while index < source.count {
            // Most bytes start nothing; comparing slices at each one took seconds in a debug build.
            guard source[index] == slash || source[index] == quote || source[index] == hash else { index += 1; continue }
            if at(index, [slash, slash]) {
                blank(to: source[index...].firstIndex(of: newline) ?? source.count)
            } else if at(index, [slash, star]) {
                var depth = 0
                repeat {
                    if at(index, [slash, star]) { depth += 1; blank(to: index + 2) }
                    else if at(index, [star, slash]) { depth -= 1; blank(to: index + 2) }
                    else { blank(to: index + 1) }
                } while depth > 0 && index < source.count
            } else if source[index] == quote {
                string(hashes: 0)
            } else if source[index] == hash {
                let hashes = source[index...].prefix { $0 == hash }.count
                if at(index + hashes, [quote]) { string(hashes: hashes) } else { index += hashes }
            } else { index += 1 }
        }
        return code
    }
}

@Test func splitColumnScannerFindsPlantedViolations() {
    let planted = [
        "HSplitView {\n    SplitColumn { a }\n    b.frame(minWidth: 1)\n}",
        "VSplitView { a }",
        "HSplitView {\n    if shown { SplitColumn { a } }\n}",
        "HSplitView(content: { SplitColumn { a } })",
        "NavigationSplitView(columnVisibility: $shown) {\n    SplitColumn { a }\n} detail: {\n    b\n}",
        "NavigationSplitView { sidebar } detail: { SplitColumn { b } }\nvar sidebar: some View {\n    VStack { a }\n}",
        "var body: some View {\n    SplitColumn { a }\n        .inspector(isPresented: $shown) { b }\n}",
        "var body: some View {\n    VStack { a }\n        .inspector(isPresented: $shown) { SplitColumn { b } }\n}",
        "HSplitView { // SplitColumn\n    Text(\"SplitColumn { \\(a ? \"}\" : \"{\")\")\n}",
    ]
    for source in planted { #expect(SplitPaneScanner(source).violations().count == 1, "\(source)") }
    let clean = [
        "HSplitView {\n    SplitColumn { a }\n        .frame(minWidth: 1)\n    SplitColumn {\n        b\n    }.frame(minWidth: 2)\n}",
        "NavigationSplitView(columnVisibility: $shown) {\n    // The sidebar.\n    sidebar.toolbar(removing: .sidebarToggle)\n} detail: { SplitColumn(minimumHeight: 1) { b } }\nprivate var sidebar: some View {\n    SplitColumn { a }.background(c)\n}",
        "var body: some View {\n    let width = 1\n    return SplitColumn { Text(\"}\") }\n        .overlay { c }\n        .inspector(isPresented: Binding(get: { shown }, set: { shown = $0 })) {\n        SplitColumn { b }.inspectorColumnWidth(width)\n    }\n}",
        "// HSplitView { a }\nlet text = #\"HSplitView { a \"b\" }\"#\nvar shown: NavigationSplitViewVisibility = .all",
        "a.inspectorColumnWidth(520)",
    ]
    for source in clean { #expect(SplitPaneScanner(source).violations().isEmpty, "\(source)") }
}

/// The window grew past the screen each time a new pane measured its text at zero width; see `SplitColumn`.
@Test func noUnwrappedSplitOrInspectorPanes() throws {
    let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
    var offenders: [String] = [], containers = 0
    for module in ["AppUI", "AppTranscript"] {
        let files = FileManager.default.enumerator(at: sources.appendingPathComponent(module), includingPropertiesForKeys: nil)
        while let file = files?.nextObject() as? URL {
            guard file.pathExtension == "swift" else { continue }
            let source = try String(contentsOf: file, encoding: .utf8)
            guard ["SplitView", ".inspector"].contains(where: source.contains) else { continue }
            containers += 1
            offenders += SplitPaneScanner(source).violations().map { "\(file.lastPathComponent) \($0)" }
        }
    }
    #expect(containers >= 5)
    #expect(offenders.isEmpty, "Wrap every pane in SplitColumn: \(offenders)")
}

/// `ViewThatFits` builds every candidate, and around a view with `@State` it can make a layout cycle that freezes the app.
/// Add a file here only after a review of its candidates.
@Test func noUnreviewedViewThatFitsInAppUI() throws {
    let reviewed: Set<String> = ["ActionView.swift", "ArchiveView.swift", "ChatFilesView.swift", "ComposerAttachmentsBar.swift",
                                 "GitBranchViews.swift", "OverviewQuestionRow.swift"]
    #expect(SplitPaneScanner("// ViewThatFits(in: .vertical) {}\n/* ViewThatFits { a } */").occurrences(of: "ViewThatFits").isEmpty)
    #expect(SplitPaneScanner("ViewThatFits(in: .vertical) { a }\nViewThatFits { b }").occurrences(of: "ViewThatFits").count == 2)
    let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/AppUI")
    var used: Set<String> = []
    let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
    while let file = files?.nextObject() as? URL {
        guard file.pathExtension == "swift" else { continue }
        let source = try String(contentsOf: file, encoding: .utf8)
        guard source.contains("ViewThatFits"), !SplitPaneScanner(source).occurrences(of: "ViewThatFits").isEmpty else { continue }
        used.insert(file.lastPathComponent)
    }
    #expect(used.subtracting(reviewed).isEmpty, "Review ViewThatFits before adding it here: \(used.subtracting(reviewed).sorted())")
    #expect(reviewed.subtracting(used).isEmpty, "Remove files that no longer use ViewThatFits: \(reviewed.subtracting(used).sorted())")
}
