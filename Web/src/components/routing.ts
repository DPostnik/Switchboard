/** `none` is the address without a hash: the landing screen, which shows Overview. */
export type View = { kind: 'none' } | { kind: 'chat'; id: string } | { kind: 'new' } | { kind: 'search' } | { kind: 'overview' } | { kind: 'limits' } | { kind: 'settings' }

export interface HistoryLike {
  readonly state: unknown
  pushState(data: unknown, unused: string, url?: string | URL | null): void
  replaceState(data: unknown, unused: string, url?: string | URL | null): void
  back(): void
}

export interface LocationLike {
  readonly pathname: string
  readonly search: string
  readonly hash: string
}

const ROOT_STATE = { switchboard: 'root' } as const
const VIEW_STATE = { switchboard: 'view' } as const

function isViewState(state: unknown): boolean {
  return typeof state === 'object' && state !== null && (state as { switchboard?: unknown }).switchboard === 'view'
}

function baseURL(loc: LocationLike): string {
  return loc.pathname + loc.search
}

export function parseHash(hash: string): View {
  if (hash === '#/new') return { kind: 'new' }
  if (hash === '#/search') return { kind: 'search' }
  // `#/attention` is the page's address before Overview; open tabs and bookmarks still use it.
  if (hash === '#/overview' || hash === '#/attention') return { kind: 'overview' }
  if (hash === '#/limits') return { kind: 'limits' }
  if (hash === '#/settings') return { kind: 'settings' }
  if (hash.startsWith('#/chat/')) {
    try {
      const id = decodeURIComponent(hash.slice('#/chat/'.length))
      if (id) return { kind: 'chat', id }
    } catch {
      // Malformed link: show nothing selected.
    }
  }
  return { kind: 'none' }
}

export function hashOf(view: View): string {
  switch (view.kind) {
    case 'chat': return '#/chat/' + encodeURIComponent(view.id)
    case 'new': return '#/new'
    case 'search': return '#/search'
    case 'overview': return '#/overview'
    case 'limits': return '#/limits'
    case 'settings': return '#/settings'
    default: return ''
  }
}

/**
 * Keeps browser history at most one level deep (`root -> current view`) so a mobile
 * back swipe from any view returns straight to the main menu instead of stepping
 * through previously opened chats.
 */
export function ensureRootHistoryEntry(hist: HistoryLike, loc: LocationLike): void {
  const current = parseHash(loc.hash)
  const base = baseURL(loc)
  if (current.kind === 'none') {
    if (loc.hash || isViewState(hist.state)) hist.replaceState(ROOT_STATE, '', base)
    return
  }
  if (isViewState(hist.state)) return
  hist.replaceState(ROOT_STATE, '', base)
  hist.pushState(VIEW_STATE, '', base + hashOf(current))
}

export function navigateToView(next: View, hist: HistoryLike, loc: LocationLike): void {
  const current = parseHash(loc.hash)
  const base = baseURL(loc)
  const hash = hashOf(next)
  if (!hash) {
    if (current.kind !== 'none' && isViewState(hist.state)) hist.back()
    else if (loc.hash || isViewState(hist.state)) hist.replaceState(ROOT_STATE, '', base)
    return
  }
  if (current.kind === 'none') {
    hist.pushState(VIEW_STATE, '', base + hash)
  } else if (hashOf(current) !== hash || !isViewState(hist.state)) {
    hist.replaceState(VIEW_STATE, '', base + hash)
  }
}
