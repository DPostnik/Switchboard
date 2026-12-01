import AVFoundation
import ContextCore
import ContextTranscript
import SwiftUI

/// Microphone audio for a dictation: 16 kHz mono PCM16, one frame per tap buffer (about 100 ms).
@MainActor final class DictationCapture {
    struct Unavailable: Error {}
    private let engine = AVAudioEngine()
    private var observer: (any NSObjectProtocol)?
    private var running = false

    /// `onFrame` runs on an audio thread. `onInterruption`: the input device changed, so the capture cannot go on.
    func start(onFrame: @escaping @Sendable (Data) -> Void, onInterruption: @escaping @MainActor () -> Void) throws {
        let input = engine.inputNode, format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0,
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: format, to: target) else { throw Unavailable() }
        input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate / 10), format: format,
                         block: Self.tap(converter: converter, target: target, ratio: 16_000 / format.sampleRate, onFrame: onFrame))
        engine.prepare()
        do { try engine.start() } catch { input.removeTap(onBus: 0); throw error }
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { _ in
            MainActor.assumeIsolated { onInterruption() }
        }
        running = true
    }

    /// Made outside the main actor: the tap runs on an audio thread.
    private nonisolated static func tap(converter: AVAudioConverter, target: AVAudioFormat, ratio: Double,
                                        onFrame: @escaping @Sendable (Data) -> Void) -> AVAudioNodeTapBlock {
        { buffer, _ in
            guard let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32) else { return }
            nonisolated(unsafe) var source: AVAudioPCMBuffer? = buffer
            _ = converter.convert(to: converted, error: nil) { _, status in
                status.pointee = source == nil ? .noDataNow : .haveData
                defer { source = nil }
                return source
            }
            guard converted.frameLength > 0, let samples = converted.int16ChannelData else { return }
            onFrame(Data(bytes: samples[0], count: Int(converted.frameLength) * 2))
        }
    }

    func stop() {
        guard running else { return }
        running = false
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine.inputNode.removeTap(onBus: 0); engine.stop()
    }
}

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

/// The composer's microphone button: press to dictate, press again to stop. A write to the composer that did not
/// come from the editor (a send, another chat's draft) ends the dictation.
struct DictationControl: View {
    @ObservedObject var controller: DictationController
    @ObservedObject var composer: ComposerState
    let project: String?
    let branch: String?

    var body: some View {
        let recording = controller.phase == .recording, waiting = controller.phase == .starting || controller.phase == .finishing
        Button { controller.toggle(project: project, branch: branch) } label: {
            Image(systemName: recording ? "mic.fill" : "mic")
                .font(.ui(size: 14))
                .frame(width: .ui(32), height: .ui(32))
                .foregroundStyle(recording ? Color.white : Color.secondary)
                .background(recording ? DeskPalette.problem : Color.clear, in: Circle())
                .opacity(waiting ? 0.5 : 1)
        }.buttonStyle(RoundControlStyle())
            .keyboardShortcut("d", modifiers: [.command, .shift])
            .disabled(waiting)
            .help(recording ? L10n.text("Остановить диктовку · ⇧⌘D", "Stop dictation · ⇧⌘D") : L10n.text("Диктовать · ⇧⌘D", "Dictate · ⇧⌘D"))
            .accessibilityLabel(recording ? L10n.text("Остановить диктовку", "Stop dictation") : L10n.text("Диктовать", "Dictate"))
            .onChange(of: composer.revision) { _, _ in controller.cancel() }
    }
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
