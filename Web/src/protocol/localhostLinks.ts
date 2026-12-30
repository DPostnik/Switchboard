// `http://localhost:<port>` in an agent's answer means the Mac the agent runs on, not the Mac of the reader.

export interface LocalhostTarget {
  protocol: 'http:' | 'https:'
  port: number
  /** Path with query and fragment; starts with `/`. */
  path: string
}

export interface LocalhostLookup {
  /** The port on the reader's Mac that leads to this port of the host, or null while nothing forwards it. */
  localPort(remotePort: number): number | null
}

const hosts = new Set(['localhost', '127.0.0.1', '0.0.0.0', '[::1]'])
/** The Mac never forwards system ports. */
const minimumPort = 1024

export function parseLocalhostURL(href: string): LocalhostTarget | null {
  if (!/^https?:\/\//i.test(href.trim())) return null
  let url: URL
  try {
    url = new URL(href.trim())
  } catch {
    return null
  }
  const port = Number(url.port)
  if (!hosts.has(url.hostname) || port < minimumPort || url.username || url.password) return null
  return { protocol: url.protocol as LocalhostTarget['protocol'], port, path: url.pathname + url.search + url.hash }
}

/** Always `localhost`: the bridge listens on both loopback addresses. */
export function localhostURL(target: LocalhostTarget, localPort: number): string {
  return `${target.protocol}//localhost:${localPort}${target.path}`
}

/** Lets a message without such links keep its cached render. */
export function mentionsLocalhost(text: string): boolean {
  return /https?:\/\/(?:localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1\]):\d/i.test(text)
}
