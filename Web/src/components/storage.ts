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

/** One store for all unsent texts. It keeps the name from when it held only new-chat drafts, so those survive the update. */
const draftsKey = 'switchboard.newChatDrafts'
/** In-memory fallback when `localStorage` is unavailable (e.g. private mode or quota errors). */
const draftFallback = new Map<string, string>()

function readDraftMap(): Record<string, string> | null {
  try {
    const raw = localStorage.getItem(draftsKey)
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

/** Reads the unsent composer text of a chat (`chatKey`) or of a project's new chat (`creationKey`). */
export function readDraft(key: string): string {
  if (!key) return ''
  // Prefer the in-memory fallback when a recent write failed (e.g. quota exceeded while reads still work).
  if (draftFallback.has(key)) return draftFallback.get(key)!
  const map = readDraftMap()
  return map?.[key] ?? ''
}

/** Persists the unsent composer text of a key; an empty value removes it. */
export function writeDraft(key: string, value: string): void {
  if (!key) return
  const map = readDraftMap()
  if (!map) {
    if (value === '') draftFallback.delete(key)
    else draftFallback.set(key, value)
    return
  }
  if (value === '') delete map[key]
  else map[key] = value
  try {
    if (Object.keys(map).length === 0) localStorage.removeItem(draftsKey)
    else localStorage.setItem(draftsKey, JSON.stringify(map))
    draftFallback.delete(key)
  } catch {
    // Keep even empty strings in fallback so they shadow an older value still in localStorage.
    draftFallback.set(key, value)
  }
}

/** Removes all persisted and in-memory drafts (for example, on sign-out). */
export function clearDrafts(): void {
  draftFallback.clear()
  try {
    localStorage.removeItem(draftsKey)
  } catch {
    // Nothing was stored in private mode.
  }
}

export const readNewChatDraft = (key: string): string => readDraft(key)
export const writeNewChatDraft = (key: string, value: string): void => writeDraft(key, value)
export const clearNewChatDrafts = (): void => clearDrafts()

/** A message on its way whose text is still in the draft, so that a later confirmation, also after a reload, clears it. */
export interface SentDraft { id: string; text: string }

const sentKey = (key: string) => 'sent:' + key

export function readSentDraft(key: string): SentDraft | null {
  try {
    const value = JSON.parse(readDraft(sentKey(key)) || 'null') as Partial<SentDraft> | null
    return typeof value?.id === 'string' && typeof value.text === 'string' ? { id: value.id, text: value.text } : null
  } catch {
    return null
  }
}

export function writeSentDraft(key: string, value: SentDraft | null): void {
  writeDraft(sentKey(key), value ? JSON.stringify(value) : '')
}
