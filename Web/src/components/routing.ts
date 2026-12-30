/** `none` is the address without a hash: the landing screen, which shows Overview. */
export type View = { kind: 'none' } | { kind: 'chat'; id: string } | { kind: 'new' } | { kind: 'search' } | { kind: 'overview' } | { kind: 'limits' } | { kind: 'settings' }
  | { kind: 'project-settings'; id: string }
  /** The list of archived chats, or one of them with an `id`. */
  | { kind: 'archive'; id?: string }
  /** The list of routines, or one of them with an `id`. */
  | { kind: 'routines'; id?: string }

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
  if (hash === '#/archive') return { kind: 'archive' }
  if (hash === '#/routines') return { kind: 'routines' }
  for (const kind of ['chat', 'archive', 'routines', 'project-settings'] as const) {
    const prefix = `#/${kind}/`
    if (!hash.startsWith(prefix)) continue
    try {
      const id = decodeURIComponent(hash.slice(prefix.length))
      if (id) return { kind, id }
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
    case 'project-settings': return '#/project-settings/' + encodeURIComponent(view.id)
    case 'archive': return view.id ? '#/archive/' + encodeURIComponent(view.id) : '#/archive'
    case 'routines': return view.id ? '#/routines/' + encodeURIComponent(view.id) : '#/routines'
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

/** Steps of the Back and Forward buttons of a wide window. */
export const historyLimit = 100

/** Places in the browser history, counted from the entry that opened the site. */
export interface HistoryStack {
  /** The oldest entry the Back button reaches. */
  readonly first: number
  readonly current: number
  readonly top: number
}

interface DesktopState { switchboard: 'desktop'; position: number }
const desktopState = (position: number): DesktopState => ({ switchboard: 'desktop', position })

/** The place of a history entry; null for one that this site did not write, such as a link or an edited address. */
function positionOf(state: unknown): number | null {
  const { switchboard, position } = (state ?? {}) as Partial<{ switchboard: unknown; position: unknown }>
  if (switchboard === 'desktop' && typeof position === 'number') return position
  // Entries of a narrow window: the current view lies on its root.
  return switchboard === 'view' ? 1 : switchboard === 'root' ? 0 : null
}

function pushed(stack: HistoryStack): HistoryStack {
  const current = stack.current + 1
  return { first: Math.max(stack.first, current - historyLimit + 1), current, top: current }
}

/** Starts the history of a wide window at the current entry. Entries after it are unknown until the browser goes to them. */
export function startDesktopHistory(hist: HistoryLike, loc: LocationLike): HistoryStack {
  const current = positionOf(hist.state) ?? 0
  hist.replaceState(desktopState(current), '', baseURL(loc) + loc.hash)
  return { first: Math.max(0, current - historyLimit + 1), current, top: current }
}

/** Follows the browser to another entry. */
export function syncDesktopHistory(stack: HistoryStack, hist: HistoryLike, loc: LocationLike): HistoryStack {
  const position = positionOf(hist.state)
  if (position === null) {
    const next = pushed(stack)
    hist.replaceState(desktopState(next.current), '', baseURL(loc) + loc.hash)
    return next
  }
  return position === stack.current ? stack : { first: Math.min(stack.first, position), current: position, top: Math.max(stack.top, position) }
}

/** Both addresses of the landing page are one step. */
const pageOf = (view: View): string => hashOf(view.kind === 'none' ? { kind: 'overview' } : view)

export function navigateDesktop(next: View, stack: HistoryStack, hist: HistoryLike, loc: LocationLike): HistoryStack {
  const url = baseURL(loc) + hashOf(next)
  if (pageOf(parseHash(loc.hash)) === pageOf(next)) {
    hist.replaceState(desktopState(stack.current), '', url)
    return stack
  }
  const value = pushed(stack)
  hist.pushState(desktopState(value.current), '', url)
  return value
}
