// Remote dictation protocol and 16 kHz mono PCM16 audio encoding, mirroring
// MobileRealtime.swift, MobileRemoteHost.swift and DictationCapture.swift.
import { isUUID } from './commands'

export const PCM16_TARGET_RATE = 16_000
/** 100 ms at 16 kHz = 1600 samples = 3200 bytes (~4268 base64 chars, well below the Mac's 32768-char frame limit). */
export const PCM16_FRAME_SAMPLES = 1600
/** Maximum base64 length accepted by MobileRemoteHost.swift for one audio packet. */
export const MAX_VOICE_BASE64_LENGTH = 32_768
/** Maximum audio sequence number accepted by MobileRemoteHost.swift. */
export const MAX_VOICE_SEQUENCE = 30_000

/** Private Realtime broadcast topic for one owner; supabase-js prefixes `realtime:`. */
export function dictationChannelName(owner: string): string {
  return 'dictation:' + owner.toLowerCase()
}

export type VoiceIncomingKind = 'ready' | 'partial' | 'final' | 'ended'

export interface VoiceIncomingPacket {
  device: string
  chat: string
  id: string
  kind: VoiceIncomingKind
  words?: string
  error?: string
}

const incomingKinds = new Set<string>(['ready', 'partial', 'final', 'ended'])

/** Parses a `voice` broadcast payload from the Mac; malformed or unknown payloads return null. */
export function parseVoicePacket(payload: unknown): VoiceIncomingPacket | null {
  if (!payload || typeof payload !== 'object') return null
  const data = payload as Record<string, unknown>
  const { device, chat, id, kind, words, error } = data
  if (typeof device !== 'string' || !isUUID(device)) return null
  if (typeof chat !== 'string' || chat.length === 0) return null
  if (typeof id !== 'string' || !isUUID(id)) return null
  if (typeof kind !== 'string' || !incomingKinds.has(kind)) return null
  const packet: VoiceIncomingPacket = {
    device: device.toLowerCase(),
    chat,
    id: id.toLowerCase(),
    kind: kind as VoiceIncomingKind,
  }
  if (typeof words === 'string') packet.words = words
  if (typeof error === 'string') packet.error = error
  return packet
}

/** Appends a finalized dictation phrase to a draft with smart spacing, matching MobileModel.swift. */
export function appendDictatedText(previous: string, words: string): string {
  const trimmed = words.trim()
  if (!trimmed) return previous
  if (!previous || /\s$/.test(previous)) return previous + trimmed
  return previous + ' ' + trimmed
}

/** Encodes raw bytes to base64 without overflowing the JS call stack. */
export function bytesToBase64(bytes: Uint8Array): string {
  let binary = ''
  const chunk = 0x8000
  for (let i = 0; i < bytes.length; i += chunk) {
    binary += String.fromCharCode(...bytes.subarray(i, i + chunk))
  }
  return btoa(binary)
}

function floatToInt16(sample: number): number {
  const clamped = sample < -1 ? -1 : sample > 1 ? 1 : sample
  const scaled = clamped < 0 ? Math.round(clamped * 0x8000) : Math.round(clamped * 0x7fff)
  return scaled < -32768 ? -32768 : scaled > 32767 ? 32767 : scaled
}

function encodeInt16LE(samples: Int16Array, count: number): Uint8Array {
  const bytes = new Uint8Array(count * 2)
  const view = new DataView(bytes.buffer)
  for (let i = 0; i < count; i += 1) view.setInt16(i * 2, samples[i], true)
  return bytes
}

/**
 * Stateful streaming resampler from an arbitrary AudioContext sample rate to 16 kHz mono PCM16 LE,
 * emitting fixed-size frames (~100 ms each) suitable for MobileRemoteHost.swift.
 */
export class Pcm16Resampler {
  private readonly ratio: number
  private readonly frameSamples: number
  private tail: Float32Array = new Float32Array(0)
  private pos = 0
  private out: Int16Array
  private outLen = 0

  constructor(sourceSampleRate: number, frameSamples = PCM16_FRAME_SAMPLES) {
    if (!Number.isFinite(sourceSampleRate) || sourceSampleRate <= 0) {
      throw new RangeError('Invalid source sample rate')
    }
    this.ratio = sourceSampleRate / PCM16_TARGET_RATE
    this.frameSamples = frameSamples
    this.out = new Int16Array(frameSamples)
  }

  push(chunk: Float32Array): Uint8Array[] {
    if (chunk.length === 0) return []
    const frames: Uint8Array[] = []

    if (this.ratio === 1) {
      for (let i = 0; i < chunk.length; i += 1) {
        this.pushSample(floatToInt16(chunk[i]), frames)
      }
      return frames
    }

    const input = new Float32Array(this.tail.length + chunk.length)
    input.set(this.tail, 0)
    input.set(chunk, this.tail.length)

    if (this.ratio > 1) {
      // Box-average downsampling over [pos, pos + ratio) prevents high-frequency aliasing in speech.
      while (this.pos + this.ratio <= input.length) {
        const start = this.pos
        const end = start + this.ratio
        const first = Math.floor(start)
        const last = Math.ceil(end) - 1
        let sum = 0
        for (let i = first; i <= last; i += 1) {
          const lo = i < start ? start : i
          const hi = i + 1 > end ? end : i + 1
          sum += input[i] * (hi - lo)
        }
        this.pushSample(floatToInt16(sum / this.ratio), frames)
        this.pos = end
      }
      const consumed = Math.floor(this.pos)
      this.tail = input.slice(consumed)
      this.pos -= consumed
    } else {
      // Linear interpolation when upsampling from a <16 kHz microphone.
      while (this.pos + 1 < input.length) {
        const idx = Math.floor(this.pos)
        const frac = this.pos - idx
        const value = input[idx] * (1 - frac) + input[idx + 1] * frac
        this.pushSample(floatToInt16(value), frames)
        this.pos += this.ratio
      }
      const consumed = Math.floor(this.pos)
      this.tail = input.slice(consumed)
      this.pos -= consumed
    }

    return frames
  }

  /** Emits any remaining buffered samples as a final even-byte-length PCM16 LE frame. */
  flush(): Uint8Array | null {
    this.tail = new Float32Array(0)
    this.pos = 0
    if (this.outLen === 0) return null
    const bytes = encodeInt16LE(this.out, this.outLen)
    this.outLen = 0
    return bytes
  }

  private pushSample(sample: number, frames: Uint8Array[]): void {
    this.out[this.outLen] = sample
    this.outLen += 1
    if (this.outLen >= this.frameSamples) {
      frames.push(encodeInt16LE(this.out, this.frameSamples))
      this.outLen = 0
    }
  }
}
