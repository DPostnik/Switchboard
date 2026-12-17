import { describe, expect, it } from 'vitest'
import {
  MAX_VOICE_BASE64_LENGTH,
  PCM16_FRAME_SAMPLES,
  Pcm16Resampler,
  appendDictatedText,
  bytesToBase64,
  dictationChannelName,
  parseVoicePacket,
} from './dictation'

const DEVICE = '11111111-1111-4111-8111-111111111111'
const SESSION = '22222222-2222-4222-8222-222222222222'

describe('dictation protocol', () => {
  it('builds lowercase dictation channel name', () => {
    expect(dictationChannelName('AbCd-1234')).toBe('dictation:abcd-1234')
  })

  it('parses valid voice packets and normalizes UUIDs', () => {
    expect(parseVoicePacket({
      device: DEVICE.toUpperCase(),
      chat: 'chat-1',
      id: SESSION.toUpperCase(),
      kind: 'partial',
      words: 'привет',
    })).toEqual({
      device: DEVICE,
      chat: 'chat-1',
      id: SESSION,
      kind: 'partial',
      words: 'привет',
    })

    expect(parseVoicePacket({
      device: DEVICE,
      chat: 'chat-1',
      id: SESSION,
      kind: 'ended',
      error: 'Microphone unavailable',
    })).toEqual({
      device: DEVICE,
      chat: 'chat-1',
      id: SESSION,
      kind: 'ended',
      error: 'Microphone unavailable',
    })
  })

  it('rejects malformed or unknown voice packets', () => {
    expect(parseVoicePacket(null)).toBeNull()
    expect(parseVoicePacket({ device: 'bad', chat: 'c', id: SESSION, kind: 'ready' })).toBeNull()
    expect(parseVoicePacket({ device: DEVICE, chat: '', id: SESSION, kind: 'ready' })).toBeNull()
    expect(parseVoicePacket({ device: DEVICE, chat: 'c', id: 'bad', kind: 'ready' })).toBeNull()
    expect(parseVoicePacket({ device: DEVICE, chat: 'c', id: SESSION, kind: 'audio' })).toBeNull()
  })

  it('appends dictated text with smart spacing', () => {
    expect(appendDictatedText('', 'hello world')).toBe('hello world')
    expect(appendDictatedText('Hello', 'world')).toBe('Hello world')
    expect(appendDictatedText('Hello ', 'world')).toBe('Hello world')
    expect(appendDictatedText('Line 1\n', 'Line 2')).toBe('Line 1\nLine 2')
    expect(appendDictatedText('Hello', '   ')).toBe('Hello')
  })
})

describe('Pcm16Resampler', () => {
  it('encodes 16 kHz PCM16 LE frames directly and flushes remainder', () => {
    const resampler = new Pcm16Resampler(16_000, 4)
    const input = new Float32Array([0, 1, -1, 0.5, -0.5, 2])
    const frames = resampler.push(input)
    expect(frames).toHaveLength(1)
    const view = new DataView(frames[0].buffer)
    expect(view.getInt16(0, true)).toBe(0)
    expect(view.getInt16(2, true)).toBe(32767)
    expect(view.getInt16(4, true)).toBe(-32768)
    expect(view.getInt16(6, true)).toBe(16384)

    const tail = resampler.flush()
    expect(tail).not.toBeNull()
    expect(tail!.byteLength).toBe(4)
    const tailView = new DataView(tail!.buffer)
    expect(tailView.getInt16(0, true)).toBe(-16384)
    expect(tailView.getInt16(2, true)).toBe(32767) // clamped from 2.0
    expect(resampler.flush()).toBeNull()
  })

  it('downsamples 48 kHz to 16 kHz in 100 ms frames within base64 limits', () => {
    const resampler = new Pcm16Resampler(48_000)
    // 4800 samples at 48 kHz = 100 ms = 1600 samples at 16 kHz = 1 full frame.
    const chunk = new Float32Array(4800).fill(0.25)
    const frames = resampler.push(chunk)
    expect(frames).toHaveLength(1)
    expect(frames[0].byteLength).toBe(PCM16_FRAME_SAMPLES * 2)
    expect(frames[0].byteLength % 2).toBe(0)
    const b64 = bytesToBase64(frames[0])
    expect(b64.length).toBeLessThanOrEqual(MAX_VOICE_BASE64_LENGTH)
    const view = new DataView(frames[0].buffer)
    expect(view.getInt16(0, true)).toBe(Math.round(0.25 * 0x7fff))
  })

  it('maintains phase continuity across irregular 44.1 kHz chunks', () => {
    const resampler = new Pcm16Resampler(44_100, 100)
    // Feed 1 second (44100 samples) in small 128-sample AudioWorklet quanta.
    let totalBytes = 0
    for (let offset = 0; offset < 44_100; offset += 128) {
      const size = Math.min(128, 44_100 - offset)
      const chunk = new Float32Array(size).fill(0.5)
      for (const frame of resampler.push(chunk)) totalBytes += frame.byteLength
    }
    const tail = resampler.flush()
    if (tail) totalBytes += tail.byteLength
    // Expect 16000 samples * 2 bytes = 32000 bytes (within 1 sample rounding).
    expect(Math.abs(totalBytes - 32_000)).toBeLessThanOrEqual(2)
  })
})
