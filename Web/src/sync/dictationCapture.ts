// Browser microphone capture: 16 kHz mono PCM16 LE frames (~100 ms each),
// mirroring Sources/ContextCore/DictationCapture.swift.
import { Pcm16Resampler } from '../protocol/dictation'

export type DictationCaptureErrorCode =
  | 'unsupported'
  | 'permissionDenied'
  | 'noMicrophone'
  | 'micUnavailable'
  | 'micFailed'

export class DictationCaptureError extends Error {
  readonly code: DictationCaptureErrorCode
  constructor(code: DictationCaptureErrorCode, message?: string) {
    super(message ?? code)
    this.code = code
  }
}

const workletSource = `
class SwitchboardDictationProcessor extends AudioWorkletProcessor {
  process(inputs) {
    const channel = inputs[0]?.[0];
    if (channel && channel.length > 0) {
      const copy = new Float32Array(channel);
      this.port.postMessage(copy.buffer, [copy.buffer]);
    }
    return true;
  }
}
registerProcessor('switchboard-dictation-processor', SwitchboardDictationProcessor);
`

type WebkitWindow = Window & { webkitAudioContext?: typeof AudioContext }

function createAudioContext(): AudioContext | null {
  if (typeof window === 'undefined') return null
  const Ctor = window.AudioContext ?? (window as WebkitWindow).webkitAudioContext
  if (!Ctor) return null
  return new Ctor()
}

function classifyMediaError(error: unknown): DictationCaptureError {
  if (error instanceof DictationCaptureError) return error
  const name = (error as { name?: string } | null)?.name ?? ''
  if (name === 'NotAllowedError' || name === 'PermissionDeniedError' || name === 'SecurityError') {
    return new DictationCaptureError('permissionDenied')
  }
  if (name === 'NotFoundError' || name === 'DevicesNotFoundError') {
    return new DictationCaptureError('noMicrophone')
  }
  if (name === 'NotReadableError' || name === 'TrackStartError' || name === 'AbortError') {
    return new DictationCaptureError('micUnavailable')
  }
  return new DictationCaptureError('micFailed', error instanceof Error ? error.message : undefined)
}

export class DictationCapture {
  private context: AudioContext | null = null
  private stream: MediaStream | null = null
  private source: MediaStreamAudioSourceNode | null = null
  private processor: AudioNode | null = null
  private sink: GainNode | null = null
  private resampler: Pcm16Resampler | null = null
  private workletURL: string | null = null
  private closed = false

  /**
   * Must be called inside the user click/tap gesture so Safari unlocks AudioContext
   * and the browser prompts for microphone permission before contacting the Mac.
   */
  async prepare(onInterrupted: () => void): Promise<void> {
    if (typeof navigator === 'undefined' || !navigator.mediaDevices?.getUserMedia) {
      throw new DictationCaptureError('unsupported')
    }
    const context = createAudioContext()
    if (!context) throw new DictationCaptureError('unsupported')
    this.context = context
    try {
      if (context.state === 'suspended') void context.resume().catch(() => {})
      const stream = await navigator.mediaDevices.getUserMedia({
        audio: {
          channelCount: 1,
          echoCancellation: true,
          noiseSuppression: true,
          autoGainControl: true,
        },
      })
      if (this.closed) {
        for (const track of stream.getTracks()) track.stop()
        return
      }
      this.stream = stream
      for (const track of stream.getAudioTracks()) {
        track.onended = () => {
          if (!this.closed) onInterrupted()
        }
      }
    } catch (error) {
      this.stop()
      throw classifyMediaError(error)
    }
  }

  /** Starts streaming ~100 ms 16 kHz mono PCM16 LE frames once the Mac signals `ready`. */
  async start(onFrame: (bytes: Uint8Array) => void): Promise<void> {
    if (this.closed || !this.context || !this.stream) {
      throw new DictationCaptureError('micUnavailable')
    }
    const context = this.context
    if (context.state === 'suspended') {
      try {
        await context.resume()
      } catch {
        throw new DictationCaptureError('micUnavailable')
      }
    }
    if (this.closed) return

    const resampler = new Pcm16Resampler(context.sampleRate)
    this.resampler = resampler

    const source = context.createMediaStreamSource(this.stream)
    const sink = context.createGain()
    sink.gain.value = 0
    this.source = source
    this.sink = sink

    const handleChunk = (samples: Float32Array) => {
      if (this.closed) return
      for (const frame of resampler.push(samples)) onFrame(frame)
    }

    if (context.audioWorklet && typeof AudioWorkletNode !== 'undefined') {
      try {
        const blob = new Blob([workletSource], { type: 'application/javascript' })
        const url = URL.createObjectURL(blob)
        this.workletURL = url
        await context.audioWorklet.addModule(url)
        if (this.closed) return
        const node = new AudioWorkletNode(context, 'switchboard-dictation-processor', {
          numberOfInputs: 1,
          numberOfOutputs: 1,
          channelCount: 1,
        })
        node.port.onmessage = (event: MessageEvent<ArrayBuffer>) => {
          if (event.data instanceof ArrayBuffer) handleChunk(new Float32Array(event.data))
        }
        source.connect(node)
        node.connect(sink)
        sink.connect(context.destination)
        this.processor = node
        return
      } catch {
        // Fall through to ScriptProcessorNode if AudioWorklet is blocked or unsupported.
        this.revokeWorkletURL()
      }
    }

    if (this.closed) return
    const legacy = context.createScriptProcessor(4096, 1, 1)
    legacy.onaudioprocess = (event: AudioProcessingEvent) => {
      const channel = event.inputBuffer.getChannelData(0)
      if (channel.length > 0) handleChunk(channel)
    }
    source.connect(legacy)
    legacy.connect(sink)
    sink.connect(context.destination)
    this.processor = legacy
  }

  /** Stops capture and releases the microphone. Passes any remaining buffered audio to `onFlush` when provided. */
  stop(onFlush?: (bytes: Uint8Array) => void): void {
    if (this.closed) return
    this.closed = true
    if (onFlush && this.resampler) {
      const tail = this.resampler.flush()
      if (tail && tail.byteLength > 0) onFlush(tail)
    }
    this.resampler = null
    if (this.processor) {
      if ('port' in this.processor) (this.processor as AudioWorkletNode).port.onmessage = null
      if ('onaudioprocess' in this.processor) (this.processor as ScriptProcessorNode).onaudioprocess = null
      try { this.processor.disconnect() } catch {}
      this.processor = null
    }
    if (this.source) {
      try { this.source.disconnect() } catch {}
      this.source = null
    }
    if (this.sink) {
      try { this.sink.disconnect() } catch {}
      this.sink = null
    }
    if (this.stream) {
      for (const track of this.stream.getTracks()) {
        track.onended = null
        track.stop()
      }
      this.stream = null
    }
    if (this.context) {
      void this.context.close().catch(() => {})
      this.context = null
    }
    this.revokeWorkletURL()
  }

  private revokeWorkletURL(): void {
    if (this.workletURL) {
      URL.revokeObjectURL(this.workletURL)
      this.workletURL = null
    }
  }
}
