import { describe, expect, it } from 'vitest'
import { limits } from './commands'
import { displayPastedTexts, encodePastedText, expandPastedTexts, hasPastedTexts, largePasteBytes, largePasteThresholdBytes, pastedTextName, withPastedTexts } from './pastedText'

describe('large pasted text', () => {
  it('counts UTF-8 bytes and keeps a text whose block could not fit a message', () => {
    expect(largePasteBytes('a'.repeat(largePasteThresholdBytes))).toBeNull()
    expect(largePasteBytes('я'.repeat(largePasteThresholdBytes / 2 + 1))?.length).toBe(largePasteThresholdBytes + 2)
    expect(largePasteBytes('a'.repeat(limits.textBytes - 1))).toBeNull()
  })

  it('names pastes of the same second apart', () => {
    const date = new Date(2026, 11, 25, 9, 5, 7)
    const first = pastedTextName([], date)
    expect(first).toBe('Pasted text 2026-12-25 at 09.05.07.txt')
    expect(pastedTextName([first], date)).toBe('Pasted text 2026-12-25 at 09.05.07 2.txt')
  })

  it('encodes a block the Mac can check and restores the text', async () => {
    const block = await encodePastedText('a.txt', new TextEncoder().encode('Привет'))
    // The same block is decoded by `largePastesFromTheWebBecomeInboxFiles` in MobileActionTests.swift.
    expect(block).toMatch(/^\[switchboard-pasted-text v1 name="a\.txt" bytes=12 sha256=[0-9a-f]{64}\]\n0J\/RgNC40LLQtdGC\n\[\/switchboard-pasted-text\]$/)
    const message = withPastedTexts('Look', [block, block])
    expect(hasPastedTexts(message)).toBe(true)
    expect(displayPastedTexts(message)).toBe('Look\n\n[a.txt]\n\n[a.txt]')
    expect(expandPastedTexts(message)).toBe('Look\n\nПривет\n\nПривет')
    expect(withPastedTexts('  ', [block])).toBe(block)
    expect(hasPastedTexts('[switchboard-pasted-text v1 name="a.txt"')).toBe(false)
  })
})
