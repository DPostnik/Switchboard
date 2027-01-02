// @vitest-environment happy-dom
import DOMPurify from 'dompurify'
import { describe, expect, it, vi } from 'vitest'
import { s } from '../i18n/strings'
import { collectInlineImageIndices, copyText, imageRefHash, renderMarkdown, renderMarkdownRaw, runMarkdownAction, type ChatLinkRender, type InlineImageLookup } from './markdown'
import { mentionsShellCode } from './markdownHelpers'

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

  it('marks busy inline references as disabled with aria-busy', () => {
    const busyLinks: ChatLinkRender = { inline: true, label: () => s('opening'), disabled: () => false, busy: () => true }
    const root = document.createElement('div')
    root.innerHTML = renderMarkdown(`[Old](${web})`, busyLinks)
    const button = root.querySelector<HTMLButtonElement>('button[data-restore]')!
    expect(button.disabled).toBe(true)
    expect(button.getAttribute('aria-busy')).toBe('true')
    expect(button.title).toBe(s('opening'))
  })

  it('shows the closing action block under a label instead of its marker', () => {
    const html = renderMarkdown('> [!ACTION]\n> **Publish it?**\n>\n> 1. Publish\n> 2. Wait')
    expect(html).not.toContain('[!ACTION]')
    expect(html).not.toContain('data-copy-quote')
    expect(html).toContain(s('actionRequired'))
    expect(html).toContain('<strong>Publish it?</strong>')
    expect(html.match(/<li>/g)).toHaveLength(2)
  })

  it('reserves ordered list indent for the widest number', () => {
    // happy-dom makes DOMPurify drop the outermost tag, so a blockquote keeps the sanitized list intact.
    const digits = (text: string, links: ChatLinkRender | null = null) => {
      const root = document.createElement('div')
      root.innerHTML = renderMarkdown(text.replace(/^/gm, '> '), links)
      return [...root.querySelectorAll('ol')].map((list) => list.style.getPropertyValue('--marker-digits'))
    }
    const items = (start: number, count: number) => Array.from({ length: count }, (_, index) => `${start + index}. item`).join('\n')
    expect(digits(items(1, 9))).toEqual([''])
    expect(digits(items(1, 10))).toEqual(['2'])
    expect(digits(items(18, 5))).toEqual(['2'])
    expect(digits(items(18, 5), inline)).toEqual(['2'])
    expect(digits(items(98, 3))).toEqual(['3'])
    expect(digits('20. outer\n    1. inner\n21. outer')).toEqual(['2', ''])
    expect(renderMarkdown('> - a\n> - b')).not.toContain('style')
  })

  it('keeps the ordered list indent under the sanitizer policy', () => {
    // happy-dom stops DOMPurify after the outermost node, so attributes in its output prove nothing.
    // isValidAttribute applies the options of the latest sanitize call, here the ones of renderMarkdown.
    renderMarkdown('policy probe 18.')
    expect(DOMPurify.isValidAttribute('ol', 'style', '--marker-digits:2')).toBe(true)
    expect(DOMPurify.isValidAttribute('ol', 'start', '18')).toBe(true)
    expect(DOMPurify.isValidAttribute('ol', 'onclick', 'x()')).toBe(false)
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

it('opens a matched video link in the viewer and leaves other local video links as text', () => {
  const images: InlineImageLookup = { match: (href) => (href === '/p/demo.mp4' ? { index: 2, name: 'demo.mp4', video: true } : null) }
  const html = renderMarkdown('[Demo](/p/demo.mp4) ![Clip](/p/demo.mp4) [Other](/etc/other.mp4)', null, images)
  expect(html.match(/data-inline-image="2"/g)).toHaveLength(2)
  expect(html).toContain('class="md-image-button is-video"')
  expect(html).not.toContain('<video')
  expect(html).not.toMatch(/<button[^>]*>Other/)
})

describe('answer formatting', () => {
  const dom = (text: string) => {
    const root = document.createElement('div')
    root.innerHTML = renderMarkdownRaw(text, true)
    return root
  }

  it('offers section copy on top-level headings only', () => {
    const root = dom('# One\n\n> # Quoted\n\n- # Listed\n\nTwo\n---')
    expect([...root.querySelectorAll('.md-heading')].map((node) => node.textContent!.trim())).toEqual(['One', 'Two'])
    expect(root.querySelectorAll('button[data-copy-section][data-copy-icon-only="1"]')).toHaveLength(2)
  })

  it('labels shell transcripts and drawings', () => {
    expect(dom('```bash\n$ ls\nfile\n```').querySelector('[data-copy]')!.outerHTML).toContain(`data-copy="commands">${s('copyCommands')}`)
    expect(dom('```bash\nls\n```').querySelector<HTMLElement>('[data-copy]')!.dataset.copy).toBe('1')
    expect(dom('```\n┌──┐\n│ a│→ b\n└──┘\n```').querySelector('.is-drawing [data-open-unwrapped]')).not.toBeNull()
    expect(dom('```ts\na\n```').querySelector('.is-drawing, [data-open-unwrapped]')).toBeNull()
  })

  it('shows a drawn table as a table once its fence is closed, with escaped cells', () => {
    const source = '```\n name | n\n------+---\n <b>x | 1\n(1 row)\n'
    expect(dom(source).querySelector('table')).toBeNull()
    const root = dom(source + '```')
    expect(root.querySelector<HTMLElement>('.drawn-table-block')!.dataset.view).toBe('table')
    expect(root.querySelector('.drawn-table-view td')!.textContent).toBe('<b>x')
    expect([...root.querySelectorAll('td')].map((cell) => cell.getAttribute('align'))).toEqual([null, 'right'])
    expect(root.querySelector('.drawn-code-view pre code')!.textContent).toContain('(1 row)')
    expect(root.querySelectorAll('[data-toggle-drawn]')).toHaveLength(2)
  })

  it('wraps tables and outer quotes, and the same way inside a full parse', () => {
    const text = '> a\n> > b\n\n| x |\n| - |\n| 1 |\n\n- > c'
    const root = dom(text)
    expect(root.querySelectorAll('.quote-block > [data-copy-quote]')).toHaveLength(2)
    expect(root.querySelectorAll('.table-block > .table-wrap > table')).toHaveLength(1)
    expect(root.querySelectorAll('[data-copy-table]')).toHaveLength(2)
    expect(renderMarkdownRaw(text, true)).toBe(renderMarkdownRaw(text, false))
  })

  it('restores the own label of a button, also after a second press', async () => {
    vi.useFakeTimers()
    const write = vi.spyOn(navigator.clipboard, 'writeText').mockResolvedValue()
    try {
      const root = dom('# H\n\n```sh\n$ ls\n```')
      const [icon, text] = root.querySelectorAll('button')
      await copyText('a', icon)
      await copyText('b', text)
      vi.advanceTimersByTime(1000)
      await copyText('b', text)
      expect(text.textContent).toBe(s('copied'))
      vi.advanceTimersByTime(600)
      expect([icon.title, icon.textContent, icon.dataset.copied]).toEqual([s('copySection'), '', undefined])
      expect(text.dataset.copied).toBe('1')
      vi.advanceTimersByTime(1000)
      expect([text.textContent, text.dataset.copied]).toEqual([s('copyCommands'), undefined])
    } finally {
      write.mockRestore()
      vi.useRealTimers()
    }
  })
})

describe('file links', () => {
  const dom = (text: string, files: boolean, images: InlineImageLookup | null = null) => {
    const root = document.createElement('div')
    root.innerHTML = renderMarkdown(text, null, images, null, files)
    expect(root.querySelector('button button, a button')).toBeNull()
    return root
  }
  const opened = (root: HTMLElement) => [...root.querySelectorAll<HTMLElement>('.md-file-link')].map(({ dataset }) => [dataset.filePath, dataset.fileLine, dataset.fileCol])

  it('opens Markdown links and inline code in Direct mode, each with a copy button', () => {
    const root = dom('[Plan](/Users/me/My%20App/a.md#L4) [`b`](file:///w/b.json) `src/c.ts:7:2` `and/or` `word`', true)
    expect(opened(root)).toEqual([['/Users/me/My App/a.md', '4', undefined], ['/w/b.json', undefined, undefined], ['src/c.ts', '7', '2']])
    expect([...root.querySelectorAll<HTMLElement>('.md-file-copy')].map((node) => node.dataset.copyFilePath)).toEqual(['/Users/me/My App/a.md', '/w/b.json', 'src/c.ts'])
    expect(root.querySelectorAll('a')).toHaveLength(0)
  })

  it('offers finished shell blocks to a terminal in Direct mode only', () => {
    // happy-dom makes DOMPurify drop the outermost tag of the first block.
    const text = 'Run:\n\n```bash\n$ swift build\nok\n```\n\n```swift\nlet x = 1\n```\n\n```sh\ncd a\nls\n```\n\n```sh\nunfinished'
    const root = dom(text, true), sent: string[] = []
    for (const target of root.querySelectorAll('[data-terminal]')) runMarkdownAction({ target, preventDefault() {} }, [], () => {}, (command) => sent.push(command))
    expect(sent).toEqual(['swift build', 'cd a\nls'])
    expect(dom(text, false).querySelector('[data-terminal]')).toBeNull()
    expect([mentionsShellCode(text), mentionsShellCode('```swift\nlet x = 1\n```')]).toEqual([true, false])
  })

  it('never makes an address of this page from a path without Direct mode', () => {
    const root = dom('[a](/Users/me/a.md) [b](file:///w/b.md) [c](docs/c.md) `src/c.ts:7`', false)
    expect(root.querySelectorAll('a, button')).toHaveLength(0)
    expect([...root.querySelectorAll('.md-file-text')].map((node) => node.textContent)).toEqual(['a', 'b', 'c'])
  })

  it('keeps web links, also with a path as their label, and escapes a hostile path', () => {
    const root = dom('[`src/a.ts`](https://x.dev/a) [x](/w/%22%3E%3Cimg%20src=x%20onerror=1%3E.md)', true)
    expect(root.querySelector('a')!.getAttribute('href')).toBe('https://x.dev/a')
    expect(opened(root)).toEqual([['/w/"><img src=x onerror=1>.md', undefined, undefined]])
    expect(root.querySelector('img, [onerror]')).toBeNull()
  })
})
