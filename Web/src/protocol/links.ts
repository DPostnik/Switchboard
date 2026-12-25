// `switchboard-chat:<chat id>` links in the answers of archive-search chats and copied chat references.
import { Lexer, type Token, type Tokens } from 'marked'
import { language, type Language } from '../i18n'
import { APP_NAME } from '../identity'

export const chatLinkScheme = 'switchboard-chat:'

/** A copied chat reference written as plain text, e.g. `switchboard-chat:web:<UUID>`; punctuation after it stays outside. */
export const chatReferencePattern = /(?<![\w:/.@-])switchboard-chat:(?:(?:web|mobile):)?[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}(?![\w-])/i

/** Typed chat link (`switchboard-chat:<id>`), matching the Mac app's "Copy chat ID". */
export function chatReferenceLink(id: string): string {
  return chatLinkScheme + id
}

/** Multi-line chat reference for pasting to another agent, matching `ChatReference.text` on the Mac. */
export function chatReferenceText(
  chat: { id: string; title: string },
  projectName?: string | null,
  lang: Language = language(),
): string {
  const title = chat.title.trim() || (lang === 'ru' ? 'Новый чат' : 'New chat')
  const lines = lang === 'ru'
    ? [`Чат ${APP_NAME}: «${title}»`, `ID чата: ${chat.id}`, `Ссылка: ${chatReferenceLink(chat.id)}`]
    : [`${APP_NAME} chat: "${title}"`, `Chat ID: ${chat.id}`, `Link: ${chatReferenceLink(chat.id)}`]
  if (projectName) lines.push((lang === 'ru' ? 'Проект: ' : 'Project: ') + projectName)
  return lines.join('\n')
}

export interface ChatLink {
  id: string
  title: string
}

/** The chat ID of a `switchboard-chat:` href, or null when the href is not one or is malformed. */
export function chatLinkID(href: string | null | undefined): string | null {
  if (!href) return null
  const value = href.trim()
  if (!value.toLowerCase().startsWith(chatLinkScheme)) return null
  let id = value.slice(chatLinkScheme.length).replace(/^\/\//, '')
  try {
    id = decodeURIComponent(id)
  } catch {
    return null
  }
  id = id.trim()
  if (!id || id.length > 500 || /[\s\u0000-\u001f<>"]/.test(id)) return null
  return id
}

function walk(tokens: Token[] | undefined, found: ChatLink[]): void {
  for (const token of tokens ?? []) {
    if (token.type === 'link') {
      const link = token as Tokens.Link
      const id = chatLinkID(link.href)
      if (id) found.push({ id, title: link.text.trim() || id })
      continue
    }
    const nested = token as { tokens?: Token[]; items?: Token[] }
    if (nested.tokens) walk(nested.tokens, found)
    if (token.type === 'list') for (const item of (token as Tokens.List).items) walk(item.tokens, found)
    if (token.type === 'table') {
      const table = token as Tokens.Table
      for (const cell of table.header) walk(cell.tokens, found)
      for (const row of table.rows) for (const cell of row) walk(cell.tokens, found)
    }
  }
}

/** Every chat link of a Markdown text in order, each chat once (first title wins). Code is ignored. */
export function extractChatLinks(markdown: string): ChatLink[] {
  const found: ChatLink[] = []
  walk(new Lexer({ gfm: true }).lex(markdown), found)
  const seen = new Set<string>()
  return found.filter((link) => (seen.has(link.id) ? false : (seen.add(link.id), true)))
}

/** Chat IDs of every Markdown link and plain or inline-code reference in a text, each once. */
export function extractChatLinkIDs(text: string): string[] {
  const references = [...text.matchAll(new RegExp(chatReferencePattern, 'gi'))].flatMap((match) => chatLinkID(match[0]) ?? [])
  return [...new Set([...extractChatLinks(text).map((link) => link.id), ...references])]
}
