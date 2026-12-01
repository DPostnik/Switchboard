import AVFoundation

/// Microphone audio for a dictation: 16 kHz mono PCM16, one frame per tap buffer (about 100 ms).
@MainActor public final class DictationCapture {
    public init() {}
    struct Unavailable: Error {}
    private let engine = AVAudioEngine()
    private var observer: (any NSObjectProtocol)?
    private var running = false

    /// `onFrame` runs on an audio thread. `onInterruption`: the input device changed, so the capture cannot go on.
    public func start(onFrame: @escaping @Sendable (Data) -> Void, onInterruption: @escaping @MainActor () -> Void) throws {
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

    public func stop() {
        guard running else { return }
        running = false
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine.inputNode.removeTap(onBus: 0); engine.stop()
    }
}
