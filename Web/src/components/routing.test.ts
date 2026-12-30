import { describe, expect, it } from 'vitest'
import { ensureRootHistoryEntry, hashOf, navigateToView, parseHash, type HistoryLike, type LocationLike } from './routing'

interface Entry {
  state: unknown
  url: string
}

function createBrowser(initialURL = '/', initialState: unknown = null) {
  const entries: Entry[] = [{ state: initialState, url: initialURL }]
  let index = 0

  const parsed = () => new URL(entries[index].url, 'https://switchboard.example')

  const location: LocationLike = {
    get pathname() { return parsed().pathname },
    get search() { return parsed().search },
    get hash() { return parsed().hash },
  }

  const history: HistoryLike = {
    get state() { return entries[index].state },
    pushState(state, _unused, url) {
      entries.splice(index + 1)
      entries.push({ state, url: String(url ?? entries[index].url) })
      index = entries.length - 1
    },
    replaceState(state, _unused, url) {
      entries[index] = { state, url: String(url ?? entries[index].url) }
    },
    back() {
      if (index > 0) index -= 1
    },
  }

  return {
    entries,
    location,
    history,
    index: () => index,
    view: () => parseHash(location.hash),
  }
}

describe('routing', () => {
  it('parses and formats view hashes', () => {
    expect(parseHash('')).toEqual({ kind: 'none' })
    expect(parseHash('#/new')).toEqual({ kind: 'new' })
    expect(parseHash('#/search')).toEqual({ kind: 'search' })
    expect(parseHash('#/overview')).toEqual({ kind: 'overview' })
    expect(parseHash('#/attention')).toEqual({ kind: 'overview' })
    expect(parseHash('#/limits')).toEqual({ kind: 'limits' })
    expect(hashOf({ kind: 'limits' })).toBe('#/limits')
    expect(parseHash('#/settings')).toEqual({ kind: 'settings' })
    expect(hashOf({ kind: 'settings' })).toBe('#/settings')
    expect(parseHash('#/chat/abc%20123')).toEqual({ kind: 'chat', id: 'abc 123' })
    expect(parseHash('#/chat/')).toEqual({ kind: 'none' })
    expect(parseHash('#/chat/%E0%A4%A')).toEqual({ kind: 'none' })

    expect(hashOf({ kind: 'none' })).toBe('')
    expect(hashOf({ kind: 'new' })).toBe('#/new')
    expect(hashOf({ kind: 'search' })).toBe('#/search')
    expect(hashOf({ kind: 'overview' })).toBe('#/overview')
    expect(hashOf({ kind: 'chat', id: 'abc 123' })).toBe('#/chat/abc%20123')
  })

  it('keeps the archive list and one archived chat apart', () => {
    for (const view of [{ kind: 'archive' }, { kind: 'archive', id: 'web:a/b' }] as const) expect(parseHash(hashOf(view))).toEqual(view)
    expect(hashOf({ kind: 'archive', id: 'web:a/b' })).toBe('#/archive/web%3Aa%2Fb')
    expect(parseHash('#/archive/%')).toEqual({ kind: 'none' })
  })

  it('replaces between views so one back navigation returns to the main menu', () => {
    const browser = createBrowser('/')
    ensureRootHistoryEntry(browser.history, browser.location)

    navigateToView({ kind: 'chat', id: 'chat-1' }, browser.history, browser.location)
    navigateToView({ kind: 'chat', id: 'chat-2' }, browser.history, browser.location)
    navigateToView({ kind: 'new' }, browser.history, browser.location)
    navigateToView({ kind: 'search' }, browser.history, browser.location)
    navigateToView({ kind: 'chat', id: 'chat-3' }, browser.history, browser.location)

    expect(browser.entries.map((entry) => entry.url)).toEqual(['/', '/#/chat/chat-3'])
    expect(browser.view()).toEqual({ kind: 'chat', id: 'chat-3' })

    browser.history.back()
    expect(browser.view()).toEqual({ kind: 'none' })
    expect(browser.location.hash).toBe('')
  })

  it('seeds a root entry on direct deep-link entry and is idempotent on reload', () => {
    const browser = createBrowser('/?preview=1#/chat/chat-9')
    ensureRootHistoryEntry(browser.history, browser.location)
    // Calling again simulates React StrictMode or reloading the same history entry.
    ensureRootHistoryEntry(browser.history, browser.location)

    expect(browser.entries.map((entry) => entry.url)).toEqual(['/?preview=1', '/?preview=1#/chat/chat-9'])

    browser.history.back()
    expect(browser.view()).toEqual({ kind: 'none' })
    expect(browser.location.search).toBe('?preview=1')
  })

  it('returns to the existing root entry when navigating to none from a view', () => {
    const browser = createBrowser('/')
    ensureRootHistoryEntry(browser.history, browser.location)

    navigateToView({ kind: 'new' }, browser.history, browser.location)
    expect(browser.entries.map((entry) => entry.url)).toEqual(['/', '/#/new'])

    navigateToView({ kind: 'none' }, browser.history, browser.location)
    expect(browser.index()).toBe(0)
    expect(browser.view()).toEqual({ kind: 'none' })

    navigateToView({ kind: 'chat', id: 'chat-4' }, browser.history, browser.location)
    expect(browser.entries.map((entry) => entry.url)).toEqual(['/', '/#/chat/chat-4'])
  })
})
