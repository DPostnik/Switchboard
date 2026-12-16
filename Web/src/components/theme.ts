import { useCallback, useEffect, useState } from 'react'
import { store, stored } from './storage'

export type ThemeId = 'swiss-zinc' | 'nordic-mist' | 'midnight-slate'
export type ThemePreference = 'system' | ThemeId

export interface ThemeMeta {
  id: ThemeId
  title: string
  summaryKey: 'themeSwissZincSummary' | 'themeNordicMistSummary' | 'themeMidnightSlateSummary'
  isDark: boolean
  themeColor: string
  /** Three representative swatches (canvas, sidebar, primary action), matching AppTheme.previewSwatches. */
  swatches: readonly [string, string, string]
}

export const themeStorageKey = 'switchboard.theme'

export const THEMES: readonly ThemeMeta[] = [
  {
    id: 'swiss-zinc',
    title: 'Swiss Zinc',
    summaryKey: 'themeSwissZincSummary',
    isDark: false,
    themeColor: '#fcfcfd',
    swatches: ['#fcfcfd', '#f4f4f6', '#18181b'],
  },
  {
    id: 'nordic-mist',
    title: 'Nordic Mist',
    summaryKey: 'themeNordicMistSummary',
    isDark: false,
    themeColor: '#fcfdff',
    swatches: ['#fcfdff', '#f1f4f9', '#4358d6'],
  },
  {
    id: 'midnight-slate',
    title: 'Midnight Slate',
    summaryKey: 'themeMidnightSlateSummary',
    isDark: true,
    themeColor: '#0d0f14',
    swatches: ['#0d0f14', '#12151d', '#5e6ad2'],
  },
] as const

const themeById: Record<ThemeId, ThemeMeta> = {
  'swiss-zinc': THEMES[0],
  'nordic-mist': THEMES[1],
  'midnight-slate': THEMES[2],
}

export function themeMeta(id: ThemeId): ThemeMeta {
  return themeById[id]
}

/** Parses stored or URL-provided theme values; unknown values fall back to `'system'`. */
export function parseThemePreference(raw: string | null | undefined): ThemePreference {
  switch (raw) {
    case 'swiss-zinc':
    case 'nordic-mist':
    case 'midnight-slate':
    case 'system':
      return raw
    case 'dark':
      return 'midnight-slate'
    case 'light':
      return 'swiss-zinc'
    default:
      return 'system'
  }
}

export function resolveTheme(preference: ThemePreference, prefersDark: boolean): ThemeId {
  if (preference === 'system') return prefersDark ? 'midnight-slate' : 'swiss-zinc'
  return preference
}

export function readStoredTheme(): ThemePreference {
  return parseThemePreference(stored(themeStorageKey))
}

export function applyTheme(resolved: ThemeId): void {
  if (typeof document === 'undefined') return
  const meta = themeById[resolved]
  document.documentElement.dataset.theme = resolved
  document.documentElement.style.colorScheme = meta.isDark ? 'dark' : 'light'
  document.documentElement.style.backgroundColor = meta.themeColor
  const colorMeta = document.querySelector<HTMLMetaElement>('meta[name="theme-color"]')
  if (colorMeta) colorMeta.content = meta.themeColor
}

function systemPrefersDark(): boolean {
  return typeof matchMedia === 'function' && matchMedia('(prefers-color-scheme: dark)').matches
}

export interface ThemeController {
  preference: ThemePreference
  resolved: ThemeId
  isDark: boolean
  setPreference: (next: ThemePreference) => void
}

export function useTheme(initialOverride?: ThemePreference | null): ThemeController {
  const [preference, setPrefState] = useState<ThemePreference>(() => initialOverride ?? readStoredTheme())
  const [prefersDark, setPrefersDark] = useState<boolean>(systemPrefersDark)

  useEffect(() => {
    if (typeof matchMedia !== 'function') return
    const query = matchMedia('(prefers-color-scheme: dark)')
    setPrefersDark(query.matches)
    const onChange = (event: MediaQueryListEvent) => setPrefersDark(event.matches)
    query.addEventListener('change', onChange)
    return () => query.removeEventListener('change', onChange)
  }, [])

  const resolved = resolveTheme(preference, prefersDark)

  useEffect(() => {
    applyTheme(resolved)
  }, [resolved])

  const setPreference = useCallback((next: ThemePreference) => {
    setPrefState(next)
    if (!initialOverride) store(themeStorageKey, next)
  }, [initialOverride])

  return { preference, resolved, isDark: themeById[resolved].isDark, setPreference }
}
