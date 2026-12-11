import AVFoundation
import ContextCore
import ContextTranscript
import SwiftUI

/// One dictation into the composer: microphone to the speech service, its words into the editor.
@MainActor final class DictationController: ObservableObject {
    enum Phase { case idle, starting, recording, finishing }
    nonisolated static let enabledKey = "dictationEnabled", languageKey = "dictationLanguage"
    /// The CLI's own limits in tap mode (docs for 2.1.332): 10 minutes in total, 60 seconds without words.
    static let totalLimit: Duration = .seconds(600), silenceLimit: Duration = .seconds(60)

    @Published private(set) var phase = Phase.idle
    @Published private(set) var error: String?
    let text = ComposerDictation()
    private let capture = DictationCapture()
    private var session: (any DictationSession)?
    private var run: Task<Void, Never>?, total: Task<Void, Never>?, silence: Task<Void, Never>?

    var isActive: Bool { phase != .idle }

    init() { text.onEscape = { [weak self] in self?.escape() ?? false } }

    /// Esc: the first one stops the dictation and keeps its text, the next one removes that text.
    private func escape() -> Bool {
        switch phase {
        case .starting: cancel()
        case .recording: stop()
        case .finishing, .idle:
            cancel()
            guard text.removeLast() else { return false }
        }
        return true
    }

    func toggle(project: String?, branch: String?) {
        switch phase {
        case .idle: start(project: project, branch: branch)
        case .recording: stop()
        case .starting, .finishing: break
        }
    }

    private func start(project: String?, branch: String?) {
        error = nil; phase = .starting
        run = Task {
            // A cancelled run must not end the dictation that replaced it.
            @MainActor func finish(_ reason: String?) { if !Task.isCancelled { self.finish(reason) } }
            guard await Self.microphoneAllowed() else {
                return finish(L10n.text("Нет доступа к микрофону. Разреши его для Switchboard: Системные настройки → Конфиденциальность и безопасность → Микрофон.",
                                        "No microphone access. Allow it for Switchboard in System Settings → Privacy & Security → Microphone."))
            }
            let session: any DictationSession
            switch await AgentIntegrationFactory.dictationSession(project: project, branch: branch) {
            case .failure(let failure): return finish(failure.message)
            case .success(let started): session = started
            }
            guard !Task.isCancelled else { return session.cancel() }
            self.session = session
            do {
                try capture.start(onFrame: { session.send(audio: $0) }, onInterruption: { self.stop() })
            } catch {
                session.cancel()
                return finish(L10n.text("Микрофон недоступен. Проверь устройство ввода в настройках звука.", "The microphone is unavailable. Check the input device in Sound settings."))
            }
            text.begin(); phase = .recording
            total = Task { if (try? await Task.sleep(for: Self.totalLimit)) != nil { self.stop() } }
            watchSilence()
            for await event in session.events {
                switch event {
                case .transcript(let words, let final): text.update(words, final: final); watchSilence()
                case .ended(let reason): finish(reason)
                }
            }
            finish(nil)
        }
    }

    /// No more audio; the last words still arrive, then the dictation ends.
    func stop() {
        guard phase == .recording else { return }
        capture.stop(); phase = .finishing
        session?.finish()
    }

    /// Ends at once: the composer's text was replaced or the chat changed.
    func cancel() {
        guard phase != .idle else { return }
        run?.cancel(); session?.cancel()
        finish(nil)
    }

    private func watchSilence() {
        silence?.cancel()
        silence = Task { [weak self] in if (try? await Task.sleep(for: Self.silenceLimit)) != nil { self?.stop() } }
    }

    private func finish(_ reason: String?) {
        guard phase != .idle else { return }
        capture.stop(); text.end()
        total?.cancel(); silence?.cancel()
        session = nil; phase = .idle; error = reason
    }

    private static func microphoneAllowed() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: true
        case .notDetermined: await AVCaptureDevice.requestAccess(for: .audio)
        default: false
        }
    }
}

/// The composer's microphone button (Variant B): a calm round ghost circle at rest with a soft hover fill;
/// while recording, a calm problem-wash circle with a rounded stop square. A write to the composer that did not
/// come from the editor (a send, another chat's draft) ends the dictation.
struct DictationControl: View {
    @ObservedObject var controller: DictationController
    @ObservedObject var composer: ComposerState
    let project: String?
    let branch: String?
    @State private var hovering = false

    var body: some View {
        let recording = controller.phase == .recording, waiting = controller.phase == .starting || controller.phase == .finishing
        Button { controller.toggle(project: project, branch: branch) } label: {
            Image(systemName: recording ? "stop.fill" : "mic")
                .font(recording ? .ui(size: 10.5) : .ui(size: 14))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: .ui(32), height: .ui(32))
                .foregroundStyle(recording ? DeskPalette.problem : (hovering ? DeskPalette.ink : DeskPalette.muted))
                .background(recording ? DeskPalette.problemWash : (hovering ? DeskPalette.subtle : Color.clear), in: Circle())
                .overlay(Circle().strokeBorder(recording ? DeskPalette.problem.opacity(0.24) : Color.clear, lineWidth: 1))
                .opacity(waiting ? 0.5 : 1)
        }.buttonStyle(RoundControlStyle())
            .onHover { hovering = $0 }
            // shortcut: Fn + Space is off at the user's request (2026-12-06); restore
            // `.background(DictationShortcut { controller.toggle(project: project, branch: branch) })`
            // and the help text when the user asks to turn it back on.
            .disabled(waiting)
            .help(recording ? L10n.text("Остановить диктовку · Esc", "Stop dictation · Esc") : L10n.text("Диктовать", "Dictate"))
            .accessibilityLabel(recording ? L10n.text("Остановить диктовку", "Stop dictation") : L10n.text("Диктовать", "Dictate"))
            .onChange(of: composer.revision) { _, _ in controller.cancel() }
    }
}

/// Observe the active composer window because SwiftUI reserves the Fn shortcut modifier for system apps.
private struct DictationShortcut: NSViewRepresentable {
    let toggle: () -> Void

    final class ShortcutView: NSView {
        var toggle: (() -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window, window.isKeyWindow, event.window === window,
                      event.keyCode == 49,
                      event.modifierFlags.intersection([.function, .shift, .command, .control, .option]) == .function
                else { return event }
                if !event.isARepeat { toggle?() }
                return nil
            }
        }
    }

    func makeNSView(context: Context) -> ShortcutView { ShortcutView() }
    func updateNSView(_ view: ShortcutView, context: Context) { view.toggle = toggle }
}

/// What ended a dictation early, below the composer's text.
struct DictationNotice: View {
    @ObservedObject var controller: DictationController
    var body: some View {
        if let error = controller.error {
            Text(error).font(.ui(.caption)).foregroundStyle(DeskPalette.problem)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.top, 6)
                .textSelection(.enabled)
        }
    }
}
