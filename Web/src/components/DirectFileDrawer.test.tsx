// @vitest-environment happy-dom
import { act, type ReactNode } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { DIRECT_ORIGIN_TOKEN_HEADER, storeDirectCredentials } from '../direct'
import { setLanguage } from '../i18n'
import { s } from '../i18n/strings'
import type { DirectBridgeOpenResult, DirectBridgeStatus } from '../protocol/directTransport'
import type { RemoteTurnDetail } from '../protocol/types'
import { DirectBridgeProvider, type BridgeTransport } from './DirectBridgeContext'
import { DirectFileDrawer, formatJSON, parsePatch } from './DirectFileDrawer'
import { clearMermaidCache, setMermaidRendererForTests } from './mermaid'
import type { EngineLike } from './engineLike'
import { DirectChatActions } from './Toolbar'
import { TurnDetails } from './TurnDetails'

Object.assign(globalThis, { IS_REACT_ACT_ENVIRONMENT: true })
const chat = '44444444-4444-4444-8444-444444444444'
const bridge = { id: 'AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA', deviceName: 'MacBook', isLinked: true }
const status: DirectBridgeStatus = { bridgeState: 'bridge_online', versionStatus: null, bridges: [bridge], servers: [], ssh: { host: 'mac.ts.net', user: 'me' }, tunnels: {} }
const openOnBridge = vi.fn(async (): Promise<DirectBridgeOpenResult> => ({ status: 'opened' }))
const transport: BridgeTransport = {
  getBridge: () => status, subscribeBridge: () => () => {}, refreshBridge: async () => {}, openOnBridge, linkBridge: async () => true,
  bridgeArchive: async () => null, chatFolder: async () => '/p/app',
}

const patch = [
  'diff --git a/src/a.ts b/src/a.ts', 'index 1..2 100644', '--- a/src/a.ts', '+++ b/src/a.ts', '@@ -9,3 +9,3 @@ function a()', ' keep', '-old', '+new', ' end',
  'diff --git "a/say \\"hi\\".txt" "b/say \\"hi\\".txt"', '--- "a/say \\"hi\\".txt"', '+++ "b/say \\"hi\\".txt"', '@@ -1 +1 @@', '--- was', '+++ is', '',
].join('\n')
const diff = {
  files: [
    { path: 'src/a.ts', status: 'modified', added: 1, removed: 1, isBinary: false }, { path: 'say "hi".txt', status: 'modified', added: 1, removed: 1, isBinary: false },
    { path: '.env', status: 'modified', isBinary: false, omitted: 'secret_file' }, { path: 'notes.md', status: 'untracked', isBinary: false },
  ],
  patch, truncated: true,
}
const modifiedAt = '2026-12-30T10:00:00Z'
const folders: Record<string, unknown> = {
  '': { path: '', entries: [{ name: 'src', path: 'src', kind: 'directory', modifiedAt }, { name: 'demo.mp4', path: 'demo.mp4', kind: 'file', size: 9, modifiedAt }, { name: 'shot.png', path: 'shot.png', kind: 'file', size: 9, modifiedAt }], truncated: false },
  src: { path: 'src', entries: [{ name: 'a.ts', path: 'src/a.ts', kind: 'file', size: 2048, modifiedAt }], truncated: true },
}
const file = { path: 'src/a.ts', size: 2048, mediaType: 'application/octet-stream', isBinary: false, truncated: true, content: 'one\ntwo\nthree\n' }

const json = (body: unknown, code = 200) => new Response(JSON.stringify(body), { status: code, headers: { 'Content-Type': 'application/json' } })
let answers: Record<string, () => Response>
const fetchMock = vi.fn<typeof fetch>(async (input) => {
  const url = new URL(String(input), 'http://mac')
  const route = url.pathname.replace(`/api/v1/chats/${chat}/`, ''), path = url.searchParams.get('path') ?? ''
  return (answers[`${route}:${path}`] ?? answers[route] ?? (() => json({ errorCode: 'not_found' }, 404)))()
})
const asked = () => fetchMock.mock.calls.map(([url]) => String(url).replace(`/api/v1/chats/${chat}/`, ''))

let root: Root, container: HTMLElement
const onClose = vi.fn()
const show = (node: ReactNode) => act(async () => root.render(<DirectBridgeProvider transport={transport}>{node}</DirectBridgeProvider>))
const button = (label: string) => [...document.querySelectorAll('button')].find((item) => item.textContent === label || item.getAttribute('aria-label') === label || item.querySelector('.ellipsis')?.textContent === label)
const press = (label: string) => act(async () => {
  const target = button(label)
  if (!target) throw new Error(`No button: ${label}`)
  target.click()
})
const key = (code: string) => act(async () => { document.activeElement!.dispatchEvent(new KeyboardEvent('keydown', { code, key: code, bubbles: true, cancelable: true })) })
const text = () => document.querySelector('.modal-sheet')?.textContent ?? ''

beforeEach(() => {
  localStorage.clear()
  setLanguage('en')
  storeDirectCredentials('S-1', 'token-1')
  answers = {
    diff: () => json(diff), 'files:': () => json(folders['']), 'files:src': () => json(folders.src), 'file:src/a.ts': () => json(file),
    'media-token': () => json({ url: '/api/v1/media-signed?sig=1', expiresAt: modifiedAt }),
    '/api/v1/media-signed': () => new Response('bytes', { headers: { 'Content-Type': 'image/png' } }),
  }
  vi.stubGlobal('fetch', fetchMock)
  vi.spyOn(URL, 'createObjectURL').mockReturnValue('blob:shot')
  vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => {})
  container = document.body.appendChild(document.createElement('div'))
  root = createRoot(container)
})
afterEach(async () => {
  await act(async () => root.unmount())
  container.remove()
  setMermaidRendererForTests(null)
  clearMermaidCache()
  vi.useRealTimers()
  vi.restoreAllMocks()
  vi.unstubAllGlobals()
  vi.clearAllMocks()
})

describe('parsePatch', () => {
  it('numbers the lines of each file, also of a quoted name and of text that looks like a header', () => {
    const files = parsePatch(patch, ['src/a.ts', 'say "hi".txt'])
    expect(files.get('src/a.ts')!.map(({ kind, old, line }) => [kind, old, line])).toEqual([
      ['hunk', undefined, undefined], ['text', undefined, 9], ['removed', 10, undefined], ['added', undefined, 10], ['text', undefined, 11],
    ])
    expect(files.get('say "hi".txt')!.slice(1).map((row) => row.text)).toEqual(['--- was', '+++ is'])
  })
})

describe('DirectFileDrawer', () => {
  it('shows nothing and asks nothing without Direct mode', async () => {
    const engine = { fetchTurnDetail: async (): Promise<RemoteTurnDetail> => ({ steps: [{ id: 's1', title: 'Edit', locations: ['src/a.ts:2'] }] }) } as unknown as EngineLike
    await act(async () => root.render(
      <>
        <DirectChatActions chatID={chat} onOpenFiles={() => {}} />
        <DirectFileDrawer chatID={chat} onClose={onClose} />
        <TurnDetails engine={engine} deviceID="d" chatID={chat} summary={{ id: 't', actions: 1 }} macOnline onPreviewFile={() => {}} lang="en" />
      </>))
    await press('Actions · 1')
    expect(document.querySelector('.modal-sheet')).toBeNull()
    expect(container.querySelectorAll('.icon-button')).toHaveLength(0)
    expect(fetchMock).not.toHaveBeenCalled()
  })

  it('shows the changes with their limits, and opens a file in the editor', async () => {
    await show(<DirectFileDrawer chatID={chat} onClose={onClose} />)
    const [url, init] = fetchMock.mock.calls[0]!
    expect(url).toBe(`/api/v1/chats/${chat}/diff`)
    expect([new Headers(init?.headers).get(DIRECT_ORIGIN_TOKEN_HEADER), init?.credentials]).toEqual(['token-1', 'same-origin'])
    expect(document.querySelectorAll('.direct-diff-file')).toHaveLength(4)
    for (const note of ['directDiffCut', 'directSecretOmitted', 'directUntracked'] as const) expect(text()).toContain(s(note))
    expect(button('Open .env in VS Code')).toBeUndefined()
    await press('Open src/a.ts in VS Code')
    expect(openOnBridge).toHaveBeenLastCalledWith({ bridgeDeviceId: bridge.id, kind: 'editor', chatId: chat, editor: 'vscode', path: 'src/a.ts', line: 10 })
    await act(async () => document.querySelector<HTMLButtonElement>('.direct-diff-toggle')!.click())
    expect(document.querySelector('.direct-diff-file')!.querySelector('.direct-line')).toBeNull()
    await act(async () => setLanguage('ru'))
    await show(<DirectFileDrawer chatID={chat} onClose={onClose} />)
    expect(text()).toContain('Файл с секретами: изменения скрыты.')
  })

  it('walks through folders to a file, and opens a line of it', async () => {
    await show(<DirectFileDrawer chatID={chat} onClose={onClose} />)
    await press('Files')
    await press('src')
    expect(text()).toContain(s('directListCut'))
    await press('a.ts')
    expect(asked()).toEqual(['diff', 'files', 'files?path=src', 'file?path=src%2Fa.ts'])
    expect(document.querySelectorAll('.direct-line')).toHaveLength(3)
    expect(text()).toContain(s('directFileCut'))
    await act(async () => document.querySelector<HTMLElement>('[data-line="2"]')!.click())
    expect(openOnBridge).toHaveBeenLastCalledWith(expect.objectContaining({ kind: 'editor', path: 'src/a.ts', line: 2 }))
    await press('Chat folder')
    expect(button('shot.png')).toBeDefined()
    await key('Escape')
    expect(onClose).toHaveBeenCalledTimes(1)
  })

  it('opens at the line of an action, and shows the link of a silent bridge', async () => {
    openOnBridge.mockResolvedValueOnce({ status: 'timeout' })
    await show(<DirectFileDrawer chatID={chat} file={{ path: 'src/a.ts', line: 3 }} onClose={onClose} />)
    expect(asked()).toEqual(['file?path=src%2Fa.ts'])
    expect(document.querySelector('.direct-line.target')!.textContent).toBe('3three')
    await press('Open a.ts in VS Code')
    expect(document.querySelector('.modal-sheet a.bridge-fallback')!.getAttribute('href')).toBe('vscode://vscode-remote/ssh-remote+me@mac.ts.net/p/app/src/a.ts:3')
  })

  it('explains a refusal and tries again', async () => {
    answers.diff = () => json({ errorCode: 'not_found' }, 404)
    answers['file:src/a.ts'] = () => json({ errorCode: 'secret_file' }, 403)
    await show(<DirectFileDrawer chatID={chat} onClose={onClose} />)
    expect(text()).toContain(s('directNoRepository'))
    answers.diff = () => json({ files: [], patch: '', truncated: false })
    await press(s('tryAgain'))
    expect(text()).toContain(s('directNoChanges'))
    await show(<DirectFileDrawer key="file" chatID={chat} file={{ path: 'src/a.ts' }} onClose={onClose} />)
    expect(text()).toContain(s('directSecretFile'))
  })

  it('shows an image in the viewer of messages, which alone closes on Escape', async () => {
    await show(<DirectFileDrawer chatID={chat} file={{ path: 'shot.png' }} onClose={onClose} />)
    expect(document.querySelector('.lightbox img')!.getAttribute('src')).toBe('blob:shot')
    expect(asked()).toContain('media-token?path=shot.png')
    await key('Escape')
    expect(document.querySelector('.lightbox')).toBeNull()
    expect(document.querySelector('.modal-sheet')).not.toBeNull()
    expect(onClose).not.toHaveBeenCalled()
    expect(URL.revokeObjectURL).toHaveBeenCalledWith('blob:shot')
  })

  it('streams a video from its link, and goes on with a new link after the first has expired', async () => {
    vi.useFakeTimers({ toFake: ['Date'] })
    let links = 0
    answers['media-token'] = () => json({ url: `/api/v1/media-signed?sig=${++links}`, expiresAt: modifiedAt })
    await show(<DirectFileDrawer chatID={chat} file={{ path: 'demo.mp4' }} onClose={onClose} />)
    const player = () => document.querySelector<HTMLVideoElement>('.lightbox video')!
    expect(player().getAttribute('src')).toBe('/api/v1/media-signed?sig=1')
    expect(asked().filter((url) => url.includes('media-signed'))).toEqual([])
    player().currentTime = 70
    vi.setSystemTime(Date.now() + 61_000)
    await act(async () => { player().dispatchEvent(new Event('error')) })
    expect(player().getAttribute('src')).toBe('/api/v1/media-signed?sig=2')
    player().currentTime = 0
    await act(async () => { player().dispatchEvent(new Event('loadedmetadata')) })
    expect(player().currentTime).toBe(70)
    // A fresh link that fails means a video this browser cannot play.
    await act(async () => { player().dispatchEvent(new Event('error')) })
    expect(document.querySelector('.lightbox-status')!.textContent).toBe(s('videoUnplayable'))
    expect(links).toBe(2)
  })
})

describe('formatJSON', () => {
  it('moves only spaces, so long numbers and repeated keys stay', () => {
    expect(formatJSON('{"id":12345678901234567890,"a":[],"a":[1.0,"x: {\\"},"]}')).toBe('{\n  "id": 12345678901234567890,\n  "a": [],\n  "a": [\n    1.0,\n    "x: {\\"},"\n  ]\n}')
    expect(formatJSON('{"a":1}\n[2]\n')).toBe('{\n  "a": 1\n}\n[\n  2\n]')
    expect(formatJSON('{"a":1} // note')).toBeNull()
  })
})

describe('one file from a chat link', () => {
  const open = async (path: string, content: string | undefined, line?: number) => {
    answers[`file:${path}`] = () => json({ path, size: 9, mediaType: 'x', isBinary: content === undefined, truncated: false, content })
    await show(<DirectFileDrawer key={path + line} chatID={chat} file={{ path, line }} fileOnly onClose={onClose} />)
  }
  const pressed = () => document.querySelector('.direct-view-toggle [aria-pressed=true]')?.textContent
  const lines = () => [...document.querySelectorAll('.direct-text')].map((node) => node.textContent)

  it('renders Markdown safely without the tree, and switches to the source', async () => {
    const write = vi.spyOn(navigator.clipboard, 'writeText').mockResolvedValue()
    await open('docs/a.md', '# Title\n\n<script>x</script>\n\n```\ncode\n```\n\n[go](/Users/me/b.md) [up](#title)\n')
    expect(document.querySelector('.direct-tabs, .direct-crumbs')).toBeNull()
    expect(document.querySelector('.modal-sheet')!.getAttribute('aria-label')).toBe('a.md')
    expect(document.querySelector('.direct-markdown.md')!.textContent).toContain('Title')
    expect(document.querySelector('.direct-markdown script, .direct-markdown a[href^="/"]')).toBeNull()
    const jump = new MouseEvent('click', { bubbles: true, cancelable: true })
    await act(async () => { document.querySelector('.direct-markdown a')!.dispatchEvent(jump) })
    expect(jump.defaultPrevented).toBe(true)
    await press(s('copy'))
    expect(write).toHaveBeenLastCalledWith('code')
    await press(s('copyFilePath'))
    expect(write).toHaveBeenLastCalledWith('docs/a.md')
    expect(text()).toContain(s('copied'))
    await press(s('markdownSource'))
    expect(lines()[0]).toBe('# Title')
    await open('docs/a.md', '# Title\n\nline\n', 3)
    expect(pressed()).toBe(s('markdownSource'))
    expect(document.querySelector('.direct-line.target')!.textContent).toBe('3line')
  })

  it('renders Mermaid diagrams in Markdown documents, keeps code blocks, and falls back on syntax errors', async () => {
    setMermaidRendererForTests(async (source) => {
      if (source.includes('BROKEN')) return { ok: false, error: 'Parse error near BROKEN' }
      return { ok: true, svg: '<svg class="doc-mermaid"><rect width="120" height="40"/></svg>' }
    })
    const doc = [
      '# Flows',
      '',
      '```mermaid',
      'flowchart LR',
      '  Agent --> Skill',
      '```',
      '',
      '```ts',
      'const keepCode = true',
      '```',
      '',
      '```mermaid',
      'flowchart TD',
      '  BROKEN -->',
      '```',
    ].join('\n')
    await open('docs/08-agents-skills-flows.md', doc)
    expect(document.querySelectorAll('.direct-markdown .mermaid-block')).toHaveLength(2)
    expect(document.querySelector('.direct-markdown .mermaid-diagram svg.doc-mermaid')).not.toBeNull()
    expect(document.querySelector('.direct-markdown .mermaid-error')?.textContent).toContain('Parse error near BROKEN')
    expect(document.querySelector('.direct-markdown .mermaid-block pre code')?.textContent).toContain('BROKEN -->')
    const plainCode = [...document.querySelectorAll('.direct-markdown pre code')]
      .filter((el) => !el.closest('.mermaid-block'))
      .map((el) => el.textContent)
    expect(plainCode).toEqual(['const keepCode = true'])

    await press(s('mermaidExpand'))
    expect(document.querySelector('.lightbox .mermaid-lightbox-canvas svg.doc-mermaid')).not.toBeNull()
    await key('Escape')
    expect(document.querySelector('.lightbox')).toBeNull()
    expect(document.querySelector('.modal-sheet')).not.toBeNull()
    expect(onClose).not.toHaveBeenCalled()
  })

  it('formats valid JSON, and leaves other JSON as it is', async () => {
    await open('a.json', '{"a":1}\n')
    expect(lines()).toEqual(['{', '  "a": 1', '}'])
    expect(document.querySelector('.direct-number[data-line]')).toBeNull()
    await press(s('jsonRaw'))
    expect(lines()).toEqual(['{"a":1}'])
    await open('bad.json', '{"a":')
    expect([lines(), pressed()]).toEqual([['{"a":'], undefined])
  })

  it('downloads a binary file, and explains a refusal', async () => {
    const click = vi.spyOn(HTMLAnchorElement.prototype, 'click').mockImplementation(() => {})
    await open('w/a.zip', undefined)
    await press(s('downloadFile'))
    const link = click.mock.contexts[0] as HTMLAnchorElement
    expect([link.getAttribute('href'), link.download]).toEqual(['/api/v1/media-signed?sig=1', 'a.zip'])
    answers['media-token'] = () => json({ errorCode: 'too_large' }, 413)
    await press(s('downloadFile'))
    expect(text()).toContain(s('directTooLarge'))
  })

  it('shows an image without the folder behind it, and closes with it', async () => {
    await show(<DirectFileDrawer chatID={chat} file={{ path: 'shot.png' }} fileOnly onClose={onClose} />)
    expect(document.querySelector('.lightbox img')).not.toBeNull()
    expect(asked().filter((url) => url.startsWith('file'))).toEqual([])
    await key('Escape')
    expect(onClose).toHaveBeenCalledTimes(1)
  })
})

describe('the file button of an action', () => {
  it('previews a file of the chat folder, but not a shortened or absolute path', async () => {
    const page: RemoteTurnDetail = { steps: [['s1', 'src/a.ts:12'], ['s2', '…/components/b.ts'], ['s3', '/tmp/c']].map(([id, location]) => ({ id: id!, title: 'Edit', locations: [location!] })) }
    const engine = { fetchTurnDetail: async () => page } as unknown as EngineLike
    const onPreviewFile = vi.fn()
    await show(<TurnDetails engine={engine} deviceID="d" chatID={chat} summary={{ id: 't', actions: 3 }} macOnline onPreviewFile={onPreviewFile} lang="en" />)
    await press('Actions · 3')
    expect([...container.querySelectorAll('.turn-actions [aria-haspopup=dialog]')]).toHaveLength(1)
    await press('Show src/a.ts:12')
    expect(onPreviewFile).toHaveBeenCalledWith({ path: 'src/a.ts', line: 12 })
  })
})
