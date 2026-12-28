import { store, stored } from './components/storage'

const storageKey = 'switchboard.remarq'

/** `?remarq=1` turns design feedback on in this browser until `?remarq=0`. */
export function remarqEnabled(search: string): boolean {
  const param = new URLSearchParams(search).get('remarq')
  if (param === '1' || param === '0') store(storageKey, param)
  return (param ?? stored(storageKey)) === '1'
}

/** Marks stay in this browser's localStorage until the user copies them.
 *  shortcut: owner's design review of the web client, delete with the `web-remarq` package when Daniil ends the review. */
export async function startRemarq(): Promise<void> {
  if (!remarqEnabled(location.search)) return
  const { WebRemarq, WebSpeechAdapter } = await import('web-remarq')
  WebRemarq.init({
    theme: document.documentElement.style.colorScheme === 'dark' ? 'dark' : 'light',
    // The owner dictates in Russian in either interface language.
    speech: new WebSpeechAdapter('ru-RU'),
  })
  // At its default place the toolbar covers the composer's send and dictation buttons.
  document.querySelector<HTMLElement>('.remarq-toolbar')?.style.setProperty('bottom', '200px')
}
