// @vitest-environment happy-dom
import { describe, expect, it } from 'vitest'
import { s } from '../i18n/strings'
import { collectInlineImageIndices, imageRefHash, renderMarkdown, type ChatLinkRender, type InlineImageLookup } from './markdown'

const mac = 'switchboard-chat:8730D1AB-25C4-4835-897B-A22A3CC707A5'
const web = 'switchboard-chat:web:1d41b3cb-0b14-4da5-888f-bf0e8a300fb2'
const id = (reference: string) => reference.slice('switchboard-chat:'.length)
const inline: ChatLinkRender = { inline: true, label: () => 'Open', disabled: (value) => value !== id(mac) && value !== id(web) }

function targets(text: string, links: ChatLinkRender | null = inline): string[] {
  const root = document.createElement('div')
  root.innerHTML = renderMarkdown(text, links)
  expect(root.querySelector('button button')).toBeNull()
  return [...root.querySelectorAll<HTMLElement>('button[data-restore]')].map((node) => node.dataset.restore!)
}

describe('chat references in messages', () => {
  it('opens listed chats from prose, inline code and Markdown links', () => {
    expect(targets(`${mac}\nsee (${web}).`)).toEqual([id(mac), id(web)])
    expect(targets(`- \`${mac}\``)).toEqual([id(mac)])
    expect(targets(`[Plan](${mac}) and [\`${mac}\`](${mac})`)).toEqual([id(mac), id(mac)])
  })

  it('keeps unlisted, malformed and fenced references as text', () => {
    const unlisted = mac.replace('8730D1AB', '00000000')
    expect(targets(`${unlisted} \`${unlisted}\` [x](${unlisted}) switchboard-chat:<UUID> x${mac}`)).toEqual([])
    expect(targets('```\n' + mac + '\n```')).toEqual([])
    expect(targets(mac, null)).toEqual([])
    expect(renderMarkdown(mac, null)).toContain(mac)
  })

  it.each(['', 'mobile:', 'web:'])('renders %s references as buttons in chats and archive search', (prefix) => {
    const value = prefix + '1d41b3cb-0b14-4da5-888f-bf0e8a300fb2'
    const link = 'switchboard-chat:' + value
    for (const links of [{ inline: true, label: () => 'Open', disabled: () => false }, { label: () => 'Open', disabled: () => false }] as ChatLinkRender[]) {
      for (const text of [link, `\`${link}\``, `[x](${link})`, `[x](switchboard-chat:${encodeURIComponent(value)})`]) {
        for (const mark of ['', ...'.,;:!?)]»—']) {
          expect(targets(text + mark, links)).toEqual([value])
          const root = document.createElement('div')
          root.innerHTML = renderMarkdown(text + mark, links)
          if (links.inline) expect(['x', link]).toContain(root.querySelector('button')!.textContent)
          expect(root.textContent!.trim().endsWith(mark)).toBe(true)
        }
      }
    }
  })

  it('says why an unlisted reference is not clickable', () => {
    const missing = 'switchboard-chat:mobile:00000000-0b14-4da5-888f-bf0e8a300fb2'
    for (const text of [missing, `\`${missing}\``, `[x](${missing})`]) {
      const html = renderMarkdown(text, inline)
      expect(html).toContain(`title="${s('chatLinkUnavailable')}"`)
      expect(html).not.toContain('<button')
    }
  })

  it('keeps == comparisons and ==text== literal in markdown', () => {
    const sample = 'autoAdvanceEnabled==true, approvedSteps[stepKey]==nil and ==text=='
    const rendered = renderMarkdown(sample, null)
    expect(rendered).toContain('autoAdvanceEnabled==true')
    expect(rendered).toContain('approvedSteps[stepKey]==nil')
    expect(rendered).toContain('==text==')
    expect(rendered).not.toContain('<mark')
  })

  it('computes normalized FNV-1a ref hashes matching Swift RemoteMessageImage.refHash', () => {
    expect(imageRefHash('')).toBe('cbf29ce484222325')
    expect(imageRefHash('  </a/b%20c.png> ')).toBe(imageRefHash('/a/b c.png'))
  })

  it('renders host-delivered local inline images and image file links safely without raw img tags', () => {
    const first = '/Users/me/project/docs/01-overview.png'
    const second = 'file:///Users/me/project/docs/02-sidebar.png'
    const lookup: InlineImageLookup = {
      match(href) {
        const hash = imageRefHash(href)
        if (hash === imageRefHash(first)) return { index: 0, name: '01-overview.png' }
        if (hash === imageRefHash(second)) return { index: 1, name: '02-sidebar.png' }
        return null
      },
    }
    const md = [
      `![Overview caption](${first})`,
      `See [Sidebar file](${second}) and ![Remote](https://example.com/pic.png) and ![Unknown](/other/missing.png).`,
    ].join('\n\n')
    const html = renderMarkdown(md, null, lookup)
    // DOMPurify still forbids <img> tags in sanitized HTML.
    expect(html).not.toContain('<img')
    expect(html).toContain('data-inline-image="0"')
    expect(html).toContain('data-inline-image-slot="0"')
    expect(html).toContain('Overview caption')
    expect(html).toContain('class="md-image-link" data-inline-image="1"')
    expect(html).toContain('https://example.com/pic.png')
    expect(html).toContain('Unknown')
    expect([...collectInlineImageIndices(html)]).toEqual([0])
  })
})
