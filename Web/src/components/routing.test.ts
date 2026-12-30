import { describe, expect, it } from 'vitest'
import { ensureRootHistoryEntry, hashOf, historyLimit, navigateDesktop, navigateToView, parseHash, startDesktopHistory, syncDesktopHistory, type HistoryLike, type LocationLike } from './routing'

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
    forward() { if (index < entries.length - 1) index += 1 },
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

  it('keeps the list of routines and one routine apart', () => {
    for (const view of [{ kind: 'routines' }, { kind: 'routines', id: '5b1f2c1e-0000-4000-8000-000000000001' }] as const) expect(parseHash(hashOf(view))).toEqual(view)
    expect(hashOf({ kind: 'routines', id: 'j-1' })).toBe('#/routines/j-1')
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

  it('steps back and forward through every page of a wide window', () => {
    const browser = createBrowser('/?preview=1')
    let stack = startDesktopHistory(browser.history, browser.location)
    const go = (id: string) => { stack = navigateDesktop({ kind: 'chat', id }, stack, browser.history, browser.location) }
    const sync = () => { stack = syncDesktopHistory(stack, browser.history, browser.location) }
    stack = navigateDesktop({ kind: 'overview' }, stack, browser.history, browser.location)
    expect(stack).toEqual({ first: 0, current: 0, top: 0 })
    go('a'); go('b'); go('b')
    expect(browser.entries.map((entry) => entry.url)).toEqual(['/?preview=1#/overview', '/?preview=1#/chat/a', '/?preview=1#/chat/b'])

    browser.history.back(); sync()
    expect(browser.view()).toEqual({ kind: 'chat', id: 'a' })
    expect(stack).toEqual({ first: 0, current: 1, top: 2 })
    browser.forward(); sync()
    expect(stack).toEqual({ first: 0, current: 2, top: 2 })
    browser.history.back(); sync()
    go('c')
    expect(stack).toEqual({ first: 0, current: 2, top: 2 })
    expect(browser.view()).toEqual({ kind: 'chat', id: 'c' })
    // A reload keeps the place; an address typed by the user is one more step.
    expect(startDesktopHistory(browser.history, browser.location).current).toBe(2)
    browser.history.pushState(null, '', '/?preview=1#/new'); sync()
    expect(stack).toEqual({ first: 0, current: 3, top: 3 })
  })

  it('limits the steps of a wide window', () => {
    const browser = createBrowser('/')
    let stack = startDesktopHistory(browser.history, browser.location)
    for (let index = 0; index < 150; index += 1) stack = navigateDesktop({ kind: 'chat', id: String(index) }, stack, browser.history, browser.location)
    expect(stack.current - stack.first + 1).toBe(historyLimit)
  })

  it('goes back to the main menu after a wide window becomes narrow', () => {
    const browser = createBrowser('/')
    let stack = startDesktopHistory(browser.history, browser.location)
    for (const id of ['a', 'b']) stack = navigateDesktop({ kind: 'chat', id }, stack, browser.history, browser.location)
    ensureRootHistoryEntry(browser.history, browser.location)
    navigateToView({ kind: 'chat', id: 'c' }, browser.history, browser.location)
    browser.history.back()
    expect(browser.view()).toEqual({ kind: 'none' })
  })
})
