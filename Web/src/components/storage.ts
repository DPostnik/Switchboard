/** Small per-browser preferences; private mode keeps them for the page only. */
export function stored(key: string): string {
  try {
    return localStorage.getItem(key) ?? ''
  } catch {
    return ''
  }
}

export function store(key: string, value: string): void {
  try {
    localStorage.setItem(key, value)
  } catch {
    // Not persisted in private mode.
  }
}

const newChatDraftsKey = 'switchboard.newChatDrafts'
/** In-memory fallback when `localStorage` is unavailable (e.g. private mode or quota errors). */
const newChatDraftFallback = new Map<string, string>()

function readNewChatDraftMap(): Record<string, string> | null {
  try {
    const raw = localStorage.getItem(newChatDraftsKey)
    if (!raw) return {}
    const parsed = JSON.parse(raw) as unknown
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return {}
    const map: Record<string, string> = {}
    for (const [k, v] of Object.entries(parsed)) {
      if (typeof v === 'string' && v !== '') map[k] = v
    }
    return map
  } catch {
    return null
  }
}

/** Reads the unsent new-chat composer draft for a project key (`creationKey(deviceID, projectID)`). */
export function readNewChatDraft(key: string): string {
  if (!key) return ''
  // Prefer the in-memory fallback when a recent write failed (e.g. quota exceeded while reads still work).
  if (newChatDraftFallback.has(key)) return newChatDraftFallback.get(key)!
  const map = readNewChatDraftMap()
  return map?.[key] ?? ''
}

/** Persists or clears the unsent new-chat composer draft for a project key. */
export function writeNewChatDraft(key: string, value: string): void {
  if (!key) return
  const map = readNewChatDraftMap()
  if (!map) {
    if (value === '') newChatDraftFallback.delete(key)
    else newChatDraftFallback.set(key, value)
    return
  }
  if (value === '') delete map[key]
  else map[key] = value
  try {
    if (Object.keys(map).length === 0) localStorage.removeItem(newChatDraftsKey)
    else localStorage.setItem(newChatDraftsKey, JSON.stringify(map))
    newChatDraftFallback.delete(key)
  } catch {
    // Keep even empty strings in fallback so they shadow an older value still in localStorage.
    newChatDraftFallback.set(key, value)
  }
}

/** Removes all persisted and in-memory new-chat drafts (for example, on sign-out). */
export function clearNewChatDrafts(): void {
  newChatDraftFallback.clear()
  try {
    localStorage.removeItem(newChatDraftsKey)
  } catch {
    // Nothing was stored in private mode.
  }
}
