import { store, stored } from './components/storage'

const storageKey = 'switchboard.remarq'

type RemarqModule = typeof import('web-remarq')

let loadedModule: RemarqModule | null = null
let generation = 0
const listeners = new Set<() => void>()

function notify(): void {
  for (const listener of listeners) listener()
}

function clearRemarqParam(): void {
  if (typeof location === 'undefined' || typeof history === 'undefined') return
  const params = new URLSearchParams(location.search)
  if (!params.has('remarq')) return
  params.delete('remarq')
  const query = params.toString()
  const next = `${location.pathname}${query ? `?${query}` : ''}${location.hash}`
  history.replaceState(history.state, '', next)
}

/** Current persisted browser preference (off by default). */
export function isRemarqEnabled(): boolean {
  return stored(storageKey) === '1'
}

/** Subscribe to changes made through `setRemarqEnabled` or `remarqEnabled`. */
export function subscribeRemarq(listener: () => void): () => void {
  listeners.add(listener)
  return () => { listeners.delete(listener) }
}

/** `?remarq=1` turns design feedback on in this browser until `?remarq=0` or the Settings switch. */
export function remarqEnabled(search: string): boolean {
  const param = new URLSearchParams(search).get('remarq')
  if (param === '1' || param === '0') {
    store(storageKey, param)
    notify()
  }
  return (param ?? stored(storageKey)) === '1'
}

async function mountRemarq(currentGeneration: number): Promise<void> {
  const mod = loadedModule ?? await import('web-remarq')
  loadedModule = mod
  if (currentGeneration !== generation || !isRemarqEnabled()) return
  mod.WebRemarq.init({
    theme: document.documentElement.style.colorScheme === 'dark' ? 'dark' : 'light',
    // The owner dictates in Russian in either interface language.
    speech: new mod.WebSpeechAdapter('ru-RU'),
  })
  // At its default place the toolbar covers the composer's send and dictation buttons.
  document.querySelector<HTMLElement>('.remarq-toolbar')?.style.setProperty('bottom', '200px')
}

/** Toggle WebRemarq on or off in this browser, keeping the URL parameter in sync. */
export async function setRemarqEnabled(enabled: boolean): Promise<void> {
  store(storageKey, enabled ? '1' : '0')
  clearRemarqParam()
  const currentGeneration = ++generation
  notify()
  if (enabled) {
    await mountRemarq(currentGeneration)
  } else {
    loadedModule?.WebRemarq.destroy()
  }
}

/** Marks stay in this browser's localStorage until the user copies them.
 *  shortcut: owner's design review of the web client, delete with the `web-remarq` package when Daniil ends the review. */
export async function startRemarq(): Promise<void> {
  if (!remarqEnabled(location.search)) return
  const currentGeneration = ++generation
  await mountRemarq(currentGeneration)
}
