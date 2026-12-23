// @vitest-environment happy-dom
// @vitest-environment-options { "settings": { "disableCSSFileLoading": true, "disableJavaScriptFileLoading": true, "handleDisabledFileLoadingAsSuccess": true } }
import { describe, expect, it } from 'vitest'
import { isLatestWeb, webBuild } from './version'

function html(script: string, style: string, commit = 'aaaaaaaa'): string {
  return `<html><head><meta name="switchboard-build" content="1.2.0" data-commit="${commit}" data-built="2026-12-23T10:00:00.000Z">
    <script type="module" crossorigin src="/assets/${script}.js"></script><link rel="stylesheet" href="/assets/${style}.css"></head><body></body></html>`
}
const page = (source: string) => new DOMParser().parseFromString(source, 'text/html')

describe('web version', () => {
  it('reads the build stamp and tolerates its absence', () => {
    expect(webBuild(page(html('a', 'b')))).toEqual({ version: '1.2.0', commit: 'aaaaaaaa', builtAt: '2026-12-23T10:00:00.000Z' })
    expect(webBuild(page('<html></html>'))).toBeNull()
  })

  it('compares the deployed assets, not the commit', () => {
    const loaded = page(html('a', 'b'))
    expect(isLatestWeb(html('a', 'b', 'bbbbbbbb'), loaded)).toBe(true)
    expect(isLatestWeb(html('a2', 'b'), loaded)).toBe(false)
    expect(isLatestWeb(html('a', 'b2'), loaded)).toBe(false)
  })

  it('does not report a page without scripts as the latest version', () => {
    expect(() => isLatestWeb('<html><body>Login required</body></html>', page(html('a', 'b')))).toThrow()
  })
})
