import { describe, expect, it } from 'vitest'
import { parseThemePreference, resolveTheme, THEMES } from './theme'

describe('theme', () => {
  it('parses known theme preferences and falls back to system', () => {
    expect(parseThemePreference('swiss-zinc')).toBe('swiss-zinc')
    expect(parseThemePreference('nordic-mist')).toBe('nordic-mist')
    expect(parseThemePreference('midnight-slate')).toBe('midnight-slate')
    expect(parseThemePreference('system')).toBe('system')
    expect(parseThemePreference('dark')).toBe('midnight-slate')
    expect(parseThemePreference('light')).toBe('swiss-zinc')
    expect(parseThemePreference('unknown')).toBe('system')
    expect(parseThemePreference(null)).toBe('system')
  })

  it('resolves system preference to Swiss Zinc (light) or Midnight Slate (dark)', () => {
    expect(resolveTheme('system', false)).toBe('swiss-zinc')
    expect(resolveTheme('system', true)).toBe('midnight-slate')
    expect(resolveTheme('nordic-mist', true)).toBe('nordic-mist')
    expect(resolveTheme('midnight-slate', false)).toBe('midnight-slate')
  })

  it('matches the three native Mac themes with three swatches each', () => {
    expect(THEMES.map((item) => item.id)).toEqual(['swiss-zinc', 'nordic-mist', 'midnight-slate'])
    for (const item of THEMES) {
      expect(item.swatches).toHaveLength(3)
      expect(item.themeColor).toMatch(/^#[0-9a-f]{6}$/i)
    }
  })
})
