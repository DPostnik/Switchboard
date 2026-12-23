export interface WebBuild { version: string; commit: string; builtAt: string }

/** The build that this page was loaded from; `vite.config.ts` writes the tag into `index.html`. */
export function webBuild(doc: Document = document): WebBuild | null {
  const meta = doc.querySelector<HTMLMetaElement>('meta[name="switchboard-build"]')
  return meta ? { version: meta.content, commit: meta.dataset.commit ?? '', builtAt: meta.dataset.built ?? '' } : null
}

function assets(doc: Document): string[] {
  return [...doc.querySelectorAll('script[type="module"][src], link[rel="stylesheet"][href]')]
    .map((element) => element.getAttribute('src') ?? element.getAttribute('href') ?? '')
}

/** True when the loaded page uses the same hashed scripts and styles as `serverHTML`. */
export function isLatestWeb(serverHTML: string, doc: Document = document): boolean {
  const deployed = assets(new DOMParser().parseFromString(serverHTML, 'text/html'))
  if (deployed.length === 0) throw new Error('The server page has no scripts')
  const loaded = new Set(assets(doc))
  return deployed.every((asset) => loaded.has(asset))
}

/** Asks the server past every cache. Rejects when the server is not reachable. */
export async function checkLatestWeb(): Promise<boolean> {
  const response = await fetch(location.pathname + location.search, { cache: 'no-store' })
  if (!response.ok) throw new Error(`HTTP ${response.status}`)
  return isLatestWeb(await response.text())
}
