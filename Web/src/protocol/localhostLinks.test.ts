// @vitest-environment happy-dom
import { beforeEach, describe, expect, it } from 'vitest'
import { renderMarkdown } from '../components/markdown'
import { setLanguage } from '../i18n'
import { localhostURL, mentionsLocalhost, parseLocalhostURL, type LocalhostLookup } from './localhostLinks'

const lookup: LocalhostLookup = { localPort: (port) => ({ 3000: 3000, 5173: 45_173 })[port] ?? null }
const render = (text: string, pages: LocalhostLookup | null = lookup) => {
  const root = document.createElement('div')
  root.innerHTML = renderMarkdown(text, null, null, pages)
  return root
}

beforeEach(() => setLanguage('en'))

describe('localhost links', () => {
  it('takes only pages of this machine with a port that can be forwarded', () => {
    expect(parseLocalhostURL('http://localhost:3000')).toEqual({ protocol: 'http:', port: 3000, path: '/' })
    expect(parseLocalhostURL('https://127.0.0.1:8443/a%20b?x=1#y')).toEqual({ protocol: 'https:', port: 8443, path: '/a%20b?x=1#y' })
    expect(parseLocalhostURL('http://[::1]:5173/')?.port).toBe(5173)
    expect(parseLocalhostURL('http://0.0.0.0:5173/')?.port).toBe(5173)
    for (const href of ['http://localhost', 'http://localhost:80/', 'http://localhost:631/', 'http://localhost.evil.com:3000', 'http://localhost:3000@evil.com/',
      'http://me@localhost:3000', 'http://example.com:3000', 'javascript:alert(1)', 'ftp://localhost:3000', '/localhost:3000', 'http://localhost:99999']) {
      expect(parseLocalhostURL(href), href).toBeNull()
    }
    expect(localhostURL({ protocol: 'http:', port: 3000, path: '/a?b#c' }, 43_000)).toBe('http://localhost:43000/a?b#c')
    expect([mentionsLocalhost('see http://127.0.0.1:3000'), mentionsLocalhost('localhost is up'), mentionsLocalhost('http://localhost/')]).toEqual([true, false, false])
  })

  it('links a forwarded page to its port here, also in inline code', () => {
    const root = render('Open http://127.0.0.1:5173/a?b=1 or [the app](http://localhost:3000) or `http://localhost:5173`.')
    expect([...root.querySelectorAll('a')].map((link) => link.getAttribute('href'))).toEqual(['http://localhost:45173/a?b=1', 'http://localhost:3000/', 'http://localhost:45173/'])
    expect(root.textContent).toContain('http://127.0.0.1:5173/a?b=1')
  })

  it('makes a button of a page that is not forwarded, and leaves other links alone', () => {
    const root = render('[page](http://localhost:9000/x?"y) and https://example.com and [`http://localhost:3000`](https://example.com/z)')
    const button = root.querySelector('button')!
    expect(button.dataset.bridgeOpen).toContain('http://localhost:9000/x')
    expect(button.textContent).toBe('page')
    expect([...root.querySelectorAll('a')].map((link) => link.getAttribute('href'))).toEqual(['https://example.com', 'https://example.com/z'])
    expect(root.querySelector('a a, a button')).toBeNull()
  })

  // DOMPurify does nothing in happy-dom: `e2e/direct-remote.spec.ts` checks `target`, `rel` and links of other apps.
  it('changes nothing without a bridge context', () => {
    const root = render('[a](http://localhost:3000/) `http://localhost:3000`', null)
    expect(root.querySelector('a')!.getAttribute('href')).toBe('http://localhost:3000/')
    expect(root.querySelectorAll('a, button')).toHaveLength(1)
  })
})
