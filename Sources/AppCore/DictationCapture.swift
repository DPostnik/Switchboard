import AVFoundation

/// Microphone audio for a dictation: 16 kHz mono PCM16, one frame per tap buffer (about 100 ms).
@MainActor public final class DictationCapture {
    public struct Unavailable: Error, Equatable { public init() {} }
    private let hasInputDevice: () -> Bool
    private var engine: AVAudioEngine?
    private var observer: (any NSObjectProtocol)?
    private var running = false

    public init(hasInputDevice: @escaping () -> Bool = { AVCaptureDevice.default(for: .audio) != nil }) {
        self.hasInputDevice = hasInputDevice
    }

    public var isInputAvailable: Bool { hasInputDevice() }

    /// `AVAudioInputNode.outputFormat(forBus: 0)` can report a synthetic 2 ch / 44.1 kHz format when no hardware input
    /// exists (for example on a Mac Studio without a microphone), while `inputFormat(forBus: 0)` reports 0 ch / 0 Hz;
    /// installing a tap then throws an uncaught Objective-C `NSException` that corrupts Swift concurrency TLS.
    public static func isUsableInput(hardwareFormat: AVAudioFormat, outputFormat: AVAudioFormat) -> Bool {
        hardwareFormat.sampleRate > 0 && hardwareFormat.channelCount > 0
            && outputFormat.sampleRate > 0 && outputFormat.channelCount > 0
    }

    /// `onFrame` runs on an audio thread. `onInterruption`: the input device changed, so the capture cannot go on.
    public func start(onFrame: @escaping @Sendable (Data) -> Void, onInterruption: @escaping @MainActor () -> Void) throws {
        stop()
        guard hasInputDevice() else { throw Unavailable() }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let hardwareFormat = input.inputFormat(forBus: 0)
        let format = input.outputFormat(forBus: 0)
        guard Self.isUsableInput(hardwareFormat: hardwareFormat, outputFormat: format),
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: format, to: target) else { throw Unavailable() }
        // Passing `nil` lets AVAudioEngine use the input bus's actual format instead of throwing an ObjC format-mismatch exception.
        input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate / 10), format: nil,
                         block: Self.tap(converter: converter, target: target, ratio: 16_000 / format.sampleRate, onFrame: onFrame))
        engine.prepare()
        do { try engine.start() } catch {
            input.removeTap(onBus: 0)
            engine.stop()
            throw error
        }
        self.engine = engine
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { _ in
            MainActor.assumeIsolated { onInterruption() }
        }
        running = true
    }

    /// Made outside the main actor: the tap runs on an audio thread.
    private nonisolated static func tap(converter: AVAudioConverter, target: AVAudioFormat, ratio: Double,
                                        onFrame: @escaping @Sendable (Data) -> Void) -> AVAudioNodeTapBlock {
        { buffer, _ in
            let activeConverter: AVAudioConverter
            let activeRatio: Double
            if buffer.format == converter.inputFormat {
                activeConverter = converter
                activeRatio = ratio
            } else if buffer.format.sampleRate > 0, let fallback = AVAudioConverter(from: buffer.format, to: target) {
                activeConverter = fallback
                activeRatio = 16_000 / buffer.format.sampleRate
            } else {
                return
            }
            guard let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(buffer.frameLength) * activeRatio) + 32) else { return }
            nonisolated(unsafe) var source: AVAudioPCMBuffer? = buffer
            _ = activeConverter.convert(to: converted, error: nil) { _, status in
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
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            self.engine = nil
        }
    }
}
