// Agent text is data: rendered as sanitized Markdown, never as HTML.
import DOMPurify from 'dompurify'
import { Marked, type Token, type Tokens } from 'marked'
import { language } from '../i18n'
import { s } from '../i18n/strings'
import { chatLinkID, chatLinkScheme, chatReferencePattern } from '../protocol/links'

function escapeHTML(value: string): string {
  return value.replace(/[&<>"']/g, (char) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[char]!)
}

export interface ChatLinkRender {
  /** Button label for one linked chat. */
  label(id: string): string
  disabled(id: string): boolean
  /** The linked text itself is the button; without it a labelled button follows the text. */
  inline?: boolean
}

function openChatButton(id: string, label: string): string {
  return `<button type="button" class="chat-open" data-restore="${escapeHTML(id)}" title="${escapeHTML(s('open'))}">${label}</button>`
}

/** A chat link as the current render shows it; `label` is safe HTML. */
function chatLinkHTML(id: string, label: string, links: ChatLinkRender): string {
  if (links.inline) return links.disabled(id) ? `<span title="${escapeHTML(s('chatLinkUnavailable'))}">${label}</span>` : openChatButton(id, label)
  const disabled = links.disabled(id) ? ' disabled' : ''
  return `<span class="chat-link"><span class="chat-link-title">${label}</span> <button type="button" class="restore-button" data-restore="${escapeHTML(id)}"${disabled}>${escapeHTML(links.label(id))}</button></span>`
}

/** Per-render options; parsing is synchronous, so a module slot is safe. */
let chatLinks: ChatLinkRender | null = null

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
    link(token: Tokens.Link) {
      if (!token.href.trim().toLowerCase().startsWith(chatLinkScheme)) return false
      // A reference in inline code inside this link must not become a nested button.
      const links = chatLinks
      chatLinks = null
      const label = this.parser.parseInline(token.tokens)
      chatLinks = links
      const id = chatLinkID(token.href)
      if (!id || !chatLinks) return `<span class="chat-link">${label}</span>`
      return chatLinkHTML(id, label, chatLinks)
    },
    // Agents often cite chats in inline code.
    codespan(token: Tokens.Codespan) {
      const id = chatReferencePattern.exec(token.text)?.[0] === token.text ? chatLinkID(token.text) : null
      if (!id || !chatLinks) return false
      return chatLinkHTML(id, `<code>${escapeHTML(token.text)}</code>`, chatLinks)
    },
    // A code card as in the Mac transcript: language on the left, Copy on the right.
    code(token: Tokens.Code) {
      const language = (token.lang ?? '').trim().split(/\s+/)[0] ?? ''
      const text = token.text.replace(/\n$/, '')
      return `<div class="code-block"><div class="code-head"><span class="code-lang">${escapeHTML(language || 'code')}</span>`
        + `<button type="button" class="code-copy" data-copy="1">${escapeHTML(s('copy'))}</button></div>`
        + `<pre><code>${escapeHTML(text)}</code></pre></div>\n`
    },
    // Remote images are not loaded: shown as a link.
    image(token: Tokens.Image) {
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

function wrapTablesAndSanitize(html: string): string {
  // Wide tables scroll inside their rounded frame. Raw HTML in agent text is escaped, so only rendered tables match.
  const wrapped = html
    .replace(/<table>/g, '<div class="table-wrap"><table>')
    .replace(/<\/table>/g, '</table></div>')
  return purifier().sanitize(wrapped, SANITIZE_OPTIONS)
}

/** Uncached full-document Markdown render; used as fallback for def/html/footnotes/chatLinks and for differential tests. */
export function renderMarkdownFull(text: string, links: ChatLinkRender | null = null): string {
  chatLinks = links
  try {
    return wrapTablesAndSanitize(marked.parse(text) as string)
  } finally {
    chatLinks = null
  }
}

/** Pre-sanitization HTML from block-wise lexer/parser vs full parse (exported for differential tests). */
export function renderMarkdownRaw(text: string, blockWise: boolean): string {
  if (!text) return ''
  const wrap = (html: string) => html
    .replace(/<table>/g, '<div class="table-wrap"><table>')
    .replace(/<\/table>/g, '</table></div>')
  if (!blockWise) return wrap(marked.parse(text) as string)
  const tokens = marked.lexer(text)
  if (needsFullRender(text, tokens)) return wrap(marked.parse(text) as string)
  let out = ''
  for (const token of tokens) {
    if (token.type === 'space') continue
    out += wrap(marked.parser([token as Token]))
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

export function renderMarkdown(text: string, links: ChatLinkRender | null = null): string {
  if (!text) return ''
  // Dynamic archive-search restore buttons depend on live command state; skip block cache.
  if (links !== null) return renderMarkdownFull(text, links)

  const tokens = marked.lexer(text)
  if (needsFullRender(text, tokens)) return renderMarkdownFull(text, null)

  const lang = language()
  let out = ''
  for (const token of tokens) {
    if (token.type === 'space') continue
    const key = `${lang}\0${token.type}\0${token.raw}`
    let rendered = getCachedBlock(key)
    if (rendered === undefined) {
      rendered = wrapTablesAndSanitize(marked.parser([token as Token]))
      setCachedBlock(key, rendered)
    }
    out += rendered
  }
  return out
}

/** Copies text and shows "Copied" on the button for a moment. */
export async function copyText(text: string, button: HTMLButtonElement): Promise<void> {
  try {
    await navigator.clipboard.writeText(text)
  } catch {
    return
  }
  button.textContent = s('copied')
  button.dataset.copied = '1'
  setTimeout(() => {
    button.textContent = s('copy')
    delete button.dataset.copied
  }, 1500)
}
