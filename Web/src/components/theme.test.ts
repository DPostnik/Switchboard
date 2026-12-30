import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { describe, expect, it } from 'vitest'
import { mermaidThemeVariables } from './mermaid'
import { parseThemePreference, resolveTheme, THEMES } from './theme'

describe('theme', () => {
  it('parses known theme preferences and falls back to system', () => {
    expect(parseThemePreference('swiss-zinc')).toBe('swiss-zinc')
    expect(parseThemePreference('nordic-mist')).toBe('nordic-mist')
    expect(parseThemePreference('midnight-slate')).toBe('midnight-slate')
    for (const item of THEMES) expect(parseThemePreference(item.id)).toBe(item.id)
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

  it('matches the native Mac themes with three swatches each', () => {
    expect(THEMES.map((item) => item.id)).toEqual(['swiss-zinc', 'nordic-mist', 'dusk-paper', 'midnight-slate', 'forest-dusk', 'one-dark-pro'])
    for (const item of THEMES) {
      expect(item.swatches).toHaveLength(3)
      expect(item.themeColor).toMatch(/^#[0-9a-f]{6}$/i)
    }
  })

  it('every theme reaches the first paint, the offline page, the stylesheet and diagrams', () => {
    const read = (path: string) => readFileSync(resolve(__dirname, '../..', path), 'utf8')
    const index = read('index.html'), offline = read('public/offline.html'), css = read('src/styles.css')
    for (const { id, isDark, themeColor, swatches } of THEMES) {
      expect(index).toContain(`'${id}': '${themeColor}'`)
      expect(offline).toContain(`'${id}': '${swatches[1]}'`)
      expect(css).toContain(`:root[data-theme='${id}'] {\n  --canvas: ${themeColor};`)
      expect(mermaidThemeVariables(id).darkMode).toBe(isDark)
      for (const page of [index, offline]) {
        const darkThemes = /\/\^\(([^)]+)\)\$\/\.test\(theme\)/.exec(page)![1].split('|')
        expect(darkThemes.includes(id)).toBe(isDark)
      }
    }
  })
})
