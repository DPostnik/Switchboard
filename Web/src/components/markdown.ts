// Agent text is data: rendered as sanitized Markdown, never as HTML.
import DOMPurify from 'dompurify'
import { Marked, Renderer, type Token, type Tokens } from 'marked'
import { language } from '../i18n'
import { s } from '../i18n/strings'
import { chatLinkID, chatLinkScheme, chatReferencePattern } from '../protocol/links'
import { parseChatFileLink, type ChatFileLink } from '../protocol/fileLinks'
import { localhostURL, parseLocalhostURL, type LocalhostLookup } from '../protocol/localhostLinks'
import {
  codeLanguage, extractMarkdownSection, extractShellCommands, isClosedCode, isDrawingCode, parseDrawnTable, quoteText, tableMarkdown, tableTSV, terminalCommand, type DrawnTable,
} from './markdownHelpers'

function escapeHTML(value: string): string {
  return value.replace(/[&<>"']/g, (char) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[char]!)
}

export interface ChatLinkRender {
  /** Button label (or tooltip for inline links) for one linked chat. */
  label(id: string): string
  disabled(id: string): boolean
  /** True while an inline link is loading/restoring its target chat. */
  busy?: (id: string) => boolean
  /** The linked text itself is the button; without it a labelled button follows the text. */
  inline?: boolean
}

export interface InlineImageLookup {
  /** Matches a Markdown image/link target against host-delivered images for this message. */
  match(href: string): { index: number; name: string; video?: boolean } | null
}

/** Opaque 16-char lowercase hex FNV-1a 64-bit hash of a normalized Markdown target.
 *  Matches Swift `RemoteMessageImage.refHash(_:)` byte-for-byte. */
export function imageRefHash(source: string): string {
  let normalized = source.trim()
  if (normalized.startsWith('<') && normalized.endsWith('>') && normalized.length >= 2) {
    normalized = normalized.slice(1, -1).trim()
  }
  try {
    normalized = decodeURIComponent(normalized)
  } catch {
    // Keep raw string when percent-encoding is malformed.
  }
  const bytes = new TextEncoder().encode(normalized)
  let hash = 0xcbf29ce484222325n
  for (const byte of bytes) {
    hash ^= BigInt(byte)
    hash = BigInt.asUintN(64, hash * 0x100000001b3n)
  }
  return hash.toString(16).padStart(16, '0')
}

/** Extracts indices of host-delivered images already rendered inline in Markdown HTML. */
export function collectInlineImageIndices(html: string): Set<number> {
  const indices = new Set<number>()
  const re = /data-inline-image-slot="(\d+)"/g
  let match: RegExpExecArray | null
  while ((match = re.exec(html)) !== null) {
    indices.add(Number(match[1]))
  }
  return indices
}

function openChatButton(id: string, label: string, title = s('open'), busy = false): string {
  const state = busy ? ' disabled aria-busy="true"' : ''
  return `<button type="button" class="chat-open" data-restore="${escapeHTML(id)}" title="${escapeHTML(title)}"${state}>${label}</button>`
}

/** A chat link as the current render shows it; `label` is safe HTML. */
function chatLinkHTML(id: string, label: string, links: ChatLinkRender): string {
  if (links.inline) {
    return links.disabled(id)
      ? `<span title="${escapeHTML(s('chatLinkUnavailable'))}">${label}</span>`
      : openChatButton(id, label, links.label(id), links.busy?.(id) ?? false)
  }
  const disabled = links.disabled(id) ? ' disabled' : ''
  return `<span class="chat-link"><span class="chat-link-title">${label}</span> <button type="button" class="restore-button" data-restore="${escapeHTML(id)}"${disabled}>${escapeHTML(links.label(id))}</button></span>`
}

/** Per-render options; parsing is synchronous, so a module slot is safe. */
let chatLinks: ChatLinkRender | null = null
let inlineImages: InlineImageLookup | null = null
let localhost: LocalhostLookup | null = null
let fileLinks = false

/** Text inside a link: a second link in it would not be valid HTML. */
function insideLink(render: () => string): string {
  const before = { localhost, fileLinks }
  localhost = null
  fileLinks = false
  try {
    return render()
  } finally {
    ({ localhost, fileLinks } = before)
  }
}

/** Text inside a button: nothing in it may be a button of its own. */
function insideButton(render: () => string): string {
  const before = { chatLinks, inlineImages }
  chatLinks = null
  inlineImages = null
  try {
    return insideLink(render)
  } finally {
    ({ chatLinks, inlineImages } = before)
  }
}

/** A file of the Mac. It is never an `<a>`: its path would lead to an address of this page. `label` is safe HTML. */
function fileLinkHTML({ path, displayPath, line, col }: ChatFileLink, label: string): string {
  if (!fileLinks) return `<span class="md-file-text" title="${escapeHTML(displayPath)}">${label}</span>`
  const copy = escapeHTML(s('copyFilePath'))
  return `<span class="md-file-ref"><button type="button" class="md-file-link" data-file-path="${escapeHTML(path)}"`
    + (line ? ` data-file-line="${line}"` : '') + (col ? ` data-file-col="${col}"` : '')
    + ` title="${escapeHTML(`${s('openFile')}: ${displayPath}`)}">${label}</button>`
    + `<button type="button" class="md-file-copy" data-copy-file-path="${escapeHTML(path)}" data-copy-icon-only="1" aria-label="${copy}" title="${copy}"></button></span>`
}

/** A page of a dev server on the Mac: a plain link to its forwarded port, or a button that asks the bridge to open it.
 *  `label` is safe HTML. Null when it is another address or the page has no bridge. */
function localhostLinkHTML(href: string, label: () => string): string | null {
  const target = localhost && parseLocalhostURL(href)
  if (!target) return null
  const port = localhost!.localPort(target.port)
  const text = insideLink(label)
  return port === null
    ? `<button type="button" class="bridge-link" data-bridge-open="${escapeHTML(href)}" title="${escapeHTML(s('devServerOpen'))}">${text}</button>`
    : `<a href="${escapeHTML(localhostURL(target, port))}">${text}</a>`
}
/** Blocks around the current one: only top-level headings and outer quotes get a copy button. */
let nesting = { block: false, quote: false }

function renderNested(quote: boolean, render: () => string): string {
  const before = nesting
  nesting = { block: true, quote: quote || before.quote }
  try {
    return render()
  } finally {
    nesting = before
  }
}

function headButton(attributes: string, label: string, title = label): string {
  return `<button type="button" class="code-action" ${attributes} title="${escapeHTML(title)}">${escapeHTML(label)}</button>`
}

function tableBlock(table: string, actions = ''): string {
  return `<div class="table-block"><div class="table-head">${actions}`
    + headButton('data-copy-table="md"', 'Markdown', s('copyTableMarkdown'))
    + headButton('data-copy-table="tsv"', 'TSV', s('copyTableTSV'))
    + `</div><div class="table-wrap">${table}</div></div>\n`
}

function drawnTableHTML({ rows, numeric }: DrawnTable): string {
  const row = (tag: 'th' | 'td', cells: string[]) => '<tr>'
    + cells.map((cell, column) => `<${tag}${numeric[column] ? ' align="right"' : ''}>${escapeHTML(cell)}</${tag}>`).join('') + '</tr>'
  return `<table><thead>${row('th', rows[0])}</thead><tbody>${rows.slice(1).map((cells) => row('td', cells)).join('')}</tbody></table>`
}

const marked = new Marked({ gfm: true, breaks: false, async: false })
marked.use({
  extensions: [{
    name: 'chatReference',
    level: 'inline',
    start: (src) => {
      const index = /switchboard-chat:/i.test(src) ? src.search(chatReferencePattern) : -1
      return index < 0 ? undefined : index
    },
    tokenizer(src) {
      const match = chatReferencePattern.exec(src)
      if (match?.index !== 0 || this.lexer.state.inLink) return undefined
      const text = match[0]
      return { type: 'link', raw: text, href: text, title: null, text, tokens: [{ type: 'text', raw: text, text }] }
    },
  }],
  renderer: {
    // Raw HTML in agent text is shown as text.
    html(token: Tokens.HTML | Tokens.Tag) {
      return escapeHTML(token.text)
    },
    // The message clips its paint, so the indent must fit the widest number (see `--marker-digits` in styles.css).
    list(token: Tokens.List) {
      const html = renderNested(false, () => Renderer.prototype.list.call(this, token))
      const digits = String(Number(token.start) + token.items.length - 1).length
      return token.ordered && digits > 1 ? html.replace('<ol', `<ol style="--marker-digits:${digits}"`) : html
    },
    link(token: Tokens.Link) {
      if (token.href.trim().toLowerCase().startsWith(chatLinkScheme)) {
        // A reference in inline code inside this link must not become a nested button.
        const links = chatLinks
        chatLinks = null
        const label = insideLink(() => this.parser.parseInline(token.tokens))
        chatLinks = links
        const id = chatLinkID(token.href)
        if (!id || !chatLinks) return `<span class="chat-link">${label}</span>`
        return chatLinkHTML(id, label, chatLinks)
      }
      const matchedImage = inlineImages?.match(token.href) ?? null
      if (matchedImage) {
        const label = insideButton(() => this.parser.parseInline(token.tokens))
        return `<button type="button" class="md-image-link" data-inline-image="${matchedImage.index}" title="${escapeHTML(s(matchedImage.video ? 'playVideo' : 'openImage'))}">${label}</button>`
      }
      const page = localhostLinkHTML(token.href, () => this.parser.parseInline(token.tokens))
      if (page) return page
      const file = parseChatFileLink(token.href, { explicit: true })
      if (file) return fileLinkHTML(file, insideButton(() => this.parser.parseInline(token.tokens)))
      return insideLink(() => Renderer.prototype.link.call(this, token))
    },
    // Agents often cite chats and local pages in inline code.
    codespan(token: Tokens.Codespan) {
      const page = localhostLinkHTML(token.text, () => `<code>${escapeHTML(token.text)}</code>`)
      if (page) return page
      const id = chatReferencePattern.exec(token.text)?.[0] === token.text ? chatLinkID(token.text) : null
      const file = fileLinks && !id ? parseChatFileLink(token.text, { explicit: false }) : null
      if (file) return fileLinkHTML(file, `<code>${escapeHTML(token.text)}</code>`)
      if (!id || !chatLinks) return false
      return chatLinkHTML(id, `<code>${escapeHTML(token.text)}</code>`, chatLinks)
    },
    heading(token: Tokens.Heading) {
      if (nesting.block) return false
      const label = escapeHTML(s('copySection'))
      return `<h${token.depth} class="md-heading">${this.parser.parseInline(token.tokens)}`
        + ` <button type="button" class="code-copy" data-copy-section="1" data-copy-icon-only="1" aria-label="${label}" title="${label}"></button></h${token.depth}>\n`
    },
    blockquote(token: Tokens.Blockquote) {
      // The agent's closing question to the user, as in the Mac transcript; it is no text to copy.
      const action = /^\[!ACTION\][ \t]*/i.exec(token.text)
      if (action) {
        const body = renderNested(true, () => this.parser.parse(marked.lexer(token.text.slice(action[0].length))))
        return `<blockquote><p><strong>${escapeHTML(s('actionRequired'))}</strong></p>\n${body}</blockquote>\n`
      }
      const quote = renderNested(true, () => Renderer.prototype.blockquote.call(this, token))
      if (nesting.quote) return quote
      return `<div class="quote-block"><button type="button" class="code-copy" data-copy-quote="1">${escapeHTML(s('copy'))}</button>${quote}</div>\n`
    },
    // Wide tables scroll inside their rounded frame.
    table(token: Tokens.Table) {
      return tableBlock(Renderer.prototype.table.call(this, token))
    },
    // A code card as in the Mac transcript: language on the left, Copy on the right.
    code(token: Tokens.Code) {
      const language = codeLanguage(token.lang)
      const text = token.text.replace(/\n$/, '')
      const table = isClosedCode(token.raw) ? parseDrawnTable(language, text) : null
      const drawing = isDrawingCode(language, text)
      const commands = extractShellCommands(language, text) !== null
      const card = `<div class="code-block${drawing ? ' is-drawing' : ''}"><div class="code-head"><span class="code-lang">${escapeHTML(language || 'code')}</span><div class="code-actions">`
        + (table ? headButton('data-toggle-drawn="1"', s('showAsTable')) : '')
        + (drawing ? headButton('data-open-unwrapped="1"', s('openUnwrapped')) : '')
        + (fileLinks && isClosedCode(token.raw) && terminalCommand(language, text) !== null ? headButton('data-terminal="1"', s('runInTerminal'), s('runInTerminalHint')) : '')
        + `<button type="button" class="code-copy" data-copy="${commands ? 'commands' : '1'}">${escapeHTML(s(commands ? 'copyCommands' : 'copy'))}</button></div></div>`
        + `<pre><code>${escapeHTML(text)}</code></pre></div>\n`
      if (!table) return card
      return `<div class="drawn-table-block" data-view="table"><div class="drawn-table-view">${tableBlock(drawnTableHTML(table), headButton('data-toggle-drawn="1"', s('showAsText')))}</div>`
        + `<div class="drawn-code-view">${card}</div></div>\n`
    },
    // Host-delivered local images render inline via safe placeholder slots; remote images stay links.
    image(token: Tokens.Image) {
      const matched = inlineImages?.match(token.href) ?? null
      if (matched) {
        const alt = token.text.trim()
        const label = alt || matched.name || s('attachedPhoto')
        const caption = alt ? `<span class="md-image-caption">${escapeHTML(alt)}</span>` : ''
        return `<span class="md-image-wrap">`
          + `<button type="button" class="md-image-button${matched.video ? ' is-video' : ''}" data-inline-image="${matched.index}" aria-label="${escapeHTML(label)}" title="${escapeHTML(s(matched.video ? 'playVideo' : 'zoomImage'))}">`
          + `<span class="md-image-slot" data-inline-image-slot="${matched.index}" data-inline-image-alt="${escapeHTML(label)}"></span>`
          + `</button>${caption}</span>`
      }
      const text = escapeHTML(token.text || token.href)
      return /^https?:/i.test(token.href) ? `<a href="${escapeHTML(token.href)}">${text}</a>` : text
    },
  },
})

let hooked = false
function purifier(): typeof DOMPurify {
  if (!hooked) {
    hooked = true
    DOMPurify.addHook('afterSanitizeAttributes', (node) => {
      if (node.tagName === 'A') {
        node.setAttribute('target', '_blank')
        node.setAttribute('rel', 'noopener noreferrer nofollow')
      }
    })
  }
  return DOMPurify
}

// DOMPurify allows `style` attributes by default; the ordered list indent (`--marker-digits`) needs that.
const SANITIZE_OPTIONS = {
  ADD_ATTR: ['target'],
  FORBID_TAGS: ['style', 'img', 'form', 'iframe', 'video', 'audio', 'svg', 'math'],
  ALLOW_DATA_ATTR: true,
}

const MAX_BLOCK_CACHE = 1000
const blockCache = new Map<string, string>()

function getCachedBlock(key: string): string | undefined {
  const hit = blockCache.get(key)
  if (hit !== undefined) {
    blockCache.delete(key)
    blockCache.set(key, hit)
  }
  return hit
}

function setCachedBlock(key: string, value: string): void {
  if (blockCache.size >= MAX_BLOCK_CACHE) {
    const oldest = blockCache.keys().next().value
    if (oldest !== undefined) blockCache.delete(oldest)
  }
  blockCache.set(key, value)
}

/** Clears the block-level Markdown LRU cache (used by tests/benchmarks). */
export function clearMarkdownCache(): void {
  blockCache.clear()
}

function sanitize(html: string): string {
  return purifier().sanitize(html, SANITIZE_OPTIONS)
}

/** Uncached full-document Markdown render; used as fallback for def/html/footnotes/chatLinks/inlineImages/fileLinks and for differential tests. */
export function renderMarkdownFull(text: string, links: ChatLinkRender | null = null, images: InlineImageLookup | null = null, pages: LocalhostLookup | null = null, files = false): string {
  chatLinks = links
  inlineImages = images
  localhost = pages
  fileLinks = files
  try {
    return sanitize(marked.parse(text) as string)
  } finally {
    chatLinks = null
    inlineImages = null
    localhost = null
    fileLinks = false
  }
}

/** Pre-sanitization HTML from block-wise lexer/parser vs full parse (exported for differential tests). */
export function renderMarkdownRaw(text: string, blockWise: boolean): string {
  if (!text) return ''
  if (!blockWise) return marked.parse(text) as string
  const tokens = marked.lexer(text)
  if (needsFullRender(text, tokens)) return marked.parse(text) as string
  let out = ''
  for (const token of tokens) {
    if (token.type === 'space') continue
    out += marked.parser([token as Token])
  }
  return out
}

const FOOTNOTE_RE = /\[\^[^\]]+\]/

function needsFullRender(text: string, tokens: ReturnType<Marked['lexer']>): boolean {
  if (FOOTNOTE_RE.test(text)) return true
  if (Object.keys(tokens.links).length > 0) return true
  for (const token of tokens) {
    if (token.type === 'def' || token.type === 'html') return true
  }
  return false
}

/** `files` makes the files that the text names clickable and offers shell blocks to a terminal; only Direct mode can open them. */
export function renderMarkdown(text: string, links: ChatLinkRender | null = null, images: InlineImageLookup | null = null, pages: LocalhostLookup | null = null, files = false): string {
  if (!text) return ''
  // Dynamic archive-search restore buttons, message-scoped inline images, forwarded ports and file links skip the shared block cache.
  if (links !== null || images !== null || pages !== null || files) return renderMarkdownFull(text, links, images, pages, files)

  const tokens = marked.lexer(text)
  if (needsFullRender(text, tokens)) return renderMarkdownFull(text, null)

  const lang = language()
  let out = ''
  for (const token of tokens) {
    if (token.type === 'space') continue
    const key = `${lang}\0${token.type}\0${token.raw}`
    let rendered = getCachedBlock(key)
    if (rendered === undefined) {
      rendered = sanitize(marked.parser([token as Token]))
      setCachedBlock(key, rendered)
    }
    out += rendered
  }
  return out
}

/** The label to put back for each button that shows "Copied" now. */
const copiedButtons = new WeakMap<HTMLButtonElement, { label: string; timer: ReturnType<typeof setTimeout> }>()

/** Copies text and shows "Copied" on the button for a moment; an icon-only button says it in its name and tooltip. */
export async function copyText(text: string, button: HTMLButtonElement): Promise<void> {
  try {
    await navigator.clipboard.writeText(text)
  } catch {
    return
  }
  const iconOnly = button.dataset.copyIconOnly === '1'
  const show = (label: string) => {
    if (!iconOnly) {
      button.textContent = label
      return
    }
    button.setAttribute('aria-label', label)
    button.title = label
  }
  const active = copiedButtons.get(button)
  clearTimeout(active?.timer)
  const label = active?.label ?? (iconOnly ? button.title : button.textContent ?? '')
  show(s('copied'))
  button.dataset.copied = '1'
  const timer = setTimeout(() => {
    copiedButtons.delete(button)
    show(label)
    delete button.dataset.copied
  }, 1500)
  copiedButtons.set(button, { label, timer })
}

/** Runs a button inside the rendered Markdown of `messages`; false when the click is not on one. */
export function runMarkdownAction(event: Pick<MouseEvent, 'target' | 'preventDefault'>, messages: ReadonlyArray<{ id: string; text: string }>, openDiagram: (text: string) => void, openTerminal?: (command: string) => void): boolean {
  const button = (event.target as HTMLElement).closest<HTMLButtonElement>('button:is([data-copy], [data-copy-section], [data-copy-table], [data-copy-quote], [data-toggle-drawn], [data-open-unwrapped], [data-terminal])')
  if (!button) return false
  event.preventDefault()
  const block = button.closest('.code-block')
  const code = block?.querySelector('pre code')?.textContent ?? ''
  if (button.dataset.copy) {
    const commands = button.dataset.copy === 'commands' ? extractShellCommands(block?.querySelector('.code-lang')?.textContent ?? '', code) : null
    void copyText(commands ?? code, button)
  } else if (button.dataset.terminal) {
    const command = terminalCommand(block?.querySelector('.code-lang')?.textContent ?? '', code)
    if (command !== null) openTerminal?.(command)
  } else if (button.dataset.copySection) {
    const article = button.closest<HTMLElement>('[data-message-id]')
    const message = messages.find((item) => item.id === article?.dataset.messageId)
    const index = [...article?.querySelectorAll('.markdown .md-heading') ?? []].indexOf(button.closest('.md-heading')!)
    if (message && index >= 0) void copyText(extractMarkdownSection(message.text, index), button)
  } else if (button.dataset.copyTable) {
    const table = button.closest('.table-block')?.querySelector('table')
    if (table) void copyText(button.dataset.copyTable === 'md' ? tableMarkdown(table) : tableTSV(table), button)
  } else if (button.dataset.copyQuote) {
    const quote = button.closest('.quote-block')?.querySelector('blockquote')
    if (quote) void copyText(quoteText(quote), button)
  } else if (button.dataset.toggleDrawn) {
    const drawn = button.closest<HTMLElement>('.drawn-table-block')
    if (!drawn) return true
    const view = drawn.dataset.view === 'code' ? 'table' : 'code'
    drawn.dataset.view = view
    // The pressed button is hidden now; the focus goes to the one that switches back.
    drawn.querySelector<HTMLElement>(`.drawn-${view}-view [data-toggle-drawn]`)?.focus({ preventScroll: true })
  } else {
    openDiagram(code)
  }
  return true
}
