// Parsing rules for answer formatting, kept equal to the Mac app:
// AppCore/MarkdownBlocks.swift, AppCore/MarkdownTable.swift and AppTranscript/TranscriptMarkdown.swift.
import { Lexer, type Tokens } from 'marked'
import { isFenceClose, parseFenceOpen, type OpenFence } from './mermaid'

const shellLanguages = new Set(['sh', 'bash', 'zsh', 'shell', 'console', 'terminal', 'fish'])
const diffLanguages = new Set(['diff', 'patch'])
const sourceLanguages = new Set(['mermaid', 'markdown', 'md'])

/** The language of a fence info string: the first word before a space or `{`. */
export function codeLanguage(info: string | undefined): string {
  return (info ?? '').split(/[\s{]/).find(Boolean) ?? ''
}

// MARK: Sections

/** Markdown source from the top-level heading number `index` to the next heading of the same or a higher level.
 *  The lexer is the one that renders the answer, so the numbers agree with the headings on screen. */
export function extractMarkdownSection(text: string, index: number): string {
  let seen = -1
  let level = 0
  let section = ''
  for (const token of new Lexer({ gfm: true }).blockTokens(text.replace(/\r\n/g, '\n'))) {
    if (token.type === 'heading') {
      seen += 1
      const depth = (token as Tokens.Heading).depth
      if (seen === index) level = depth
      else if (level > 0 && depth <= level) break
    }
    if (level > 0) section += token.raw
  }
  return section.trim()
}

// MARK: Code

/** The commands of a shell transcript without prompts and output, or null when no line has a prompt.
 *  Only `$`, `%` and `❯` reliably mark prompts; `#` and `>` alone are comments or continuations. */
export function extractShellCommands(language: string, text: string): string | null {
  if (!shellLanguages.has(language.toLowerCase())) return null
  const lines = text.split('\n')
  if (!lines.some((line) => /^[$%❯] /.test(line))) return null
  return lines.filter((line) => /^[$%#❯>] /.test(line)).map((line) => line.slice(2)).join('\n')
}

/** The text that a shell block offers to a terminal, or null for other code. */
export function terminalCommand(language: string, text: string): string | null {
  if (!shellLanguages.has(language.toLowerCase()) || !text.trim()) return null
  return extractShellCommands(language, text) ?? text
}

/** Lets a message without shell blocks keep its cached render. */
export function mentionsShellCode(text: string): boolean {
  return [...text.matchAll(/(?:`{3}|~{3})[ \t]*([a-z]+)/gi)].some((match) => shellLanguages.has(match[1].toLowerCase()))
}

/** Box drawing or an ASCII grid: wrapped lines would break the picture. */
export function isDrawingCode(language: string, text: string): boolean {
  if (diffLanguages.has(language.toLowerCase())) return false
  return /[\u2500-\u257F]/.test(text) || /^\s*\+[-=+]{3,}\+\s*$/m.test(text)
}

/** False for a fence that is still streaming; indented code has no fence to close. */
export function isClosedCode(raw: string): boolean {
  const lines = raw.trimEnd().split('\n')
  const fence = parseFenceOpen(lines[0])
  return !fence || (lines.length > 1 && isFenceClose(lines[lines.length - 1], fence))
}

// MARK: Drawn tables

export interface DrawnTable {
  /** The first row is the header. */
  rows: string[][]
  /** Columns whose body cells are all numbers. */
  numeric: boolean[]
}

/** A table drawn with characters that fills a whole code block: box drawing, ASCII grids, psql output and
 *  dash-ruled columns. Diagrams, text around the grid and ragged rows return null. */
export function parseDrawnTable(language: string, text: string): DrawnTable | null {
  const name = language.toLowerCase()
  if (diffLanguages.has(name) || sourceLanguages.has(name)) return null
  const lines = text.split('\n').map((line) => line.trimEnd())
  const trimBlankEnd = () => { while (lines.length > 0 && !lines[lines.length - 1]) lines.pop() }
  while (lines.length > 0 && !lines[0]) lines.shift()
  trimBlankEnd()
  // psql prints a row count after the table.
  if (/^\s*\(\d+ rows?\)$/.test(lines[lines.length - 1] ?? '')) {
    lines.pop()
    trimBlankEnd()
  }
  if (lines.length < 3) return null
  const rows = gridRows(lines) ?? psqlRows(lines) ?? ruledRows(lines)
  const width = rows?.[0]?.length ?? 0
  if (!rows || rows.length < 2 || width < 2 || rows.some((row) => row.length !== width)) return null
  const numeric = rows[0].map((_, column) => {
    const cells = rows.slice(1).map((row) => row[column]).filter(Boolean)
    return cells.length > 0 && cells.every(isNumericCell)
  })
  return { rows, numeric }
}

function isNumericCell(cell: string): boolean {
  return /^[-+−≈~]?[$€₽£]?\p{Nd}[\p{Nd}\s.,]*[%kKMB$€₽£]?$/u.test(cell)
}

const ruleLine = /^[─━═\-=+:┌┐└┘├┤┬┴┼╭╮╯╰┏┓┗┛┣┫┳┻╋╔╗╚╝╠╣╦╩╬╒╕╘╛╞╡╤╧╪╓╖╙╜╟╢╥╨╫┍┑┕┙┝┥┯┷┿┎┒┖┚┠┨┰┸╂]+$/

/** Bordered grid. Rows between two rules are one record whose wrapped lines join; without rules between them
 *  every line is a record. Rules are unbroken, so boxes standing side by side do not pass for a table. */
function gridRows(lines: string[]): string[][] | null {
  const segments: string[][][] = []
  let current: string[][] = []
  let rules = 0
  for (const line of lines) {
    const trimmed = line.trim()
    if (!trimmed) return null
    if (ruleLine.test(trimmed) && /[─━═\-=]/.test(trimmed)) {
      // ASCII rules are framed by corners; a bare dash line is not a grid.
      if (/^[-=]/.test(trimmed)) return null
      rules += 1
      if (current.length > 0) segments.push(current)
      current = []
      continue
    }
    if (!/^[│┃║|].*[│┃║|]$/.test(trimmed)) return null
    current.push(trimmed.slice(1, -1).split(trimmed[0]).map((cell) => cell.trim()))
  }
  if (current.length > 0) segments.push(current)
  if (rules < 2 || segments.length === 0) return null
  const [header, ...body] = segments
  if (body.length === 0) return header
  return [mergeLines(header), ...(body.length === 1 ? body[0] : body.map(mergeLines))]
}

/** Joins the wrapped lines of one record cell by cell. */
function mergeLines(lines: string[][]): string[] {
  if (lines.some((line) => line.length !== lines[0].length)) return lines[0]
  return lines[0].map((_, column) => lines.map((line) => line[column]).filter(Boolean).join(' '))
}

/** psql aligned output: a header, a `----+----` rule and rows split by bars. */
function psqlRows(lines: string[]): string[][] | null {
  if (!/^-+(?:\+-+)+$/.test(lines[1].trim())) return null
  return [lines[0], ...lines.slice(2)].map((line) => line.split('|').map((cell) => cell.trim()))
}

/** Columns under a dash ruler (`--  -----`): each cell is the text under its run of dashes. */
function ruledRows(lines: string[]): string[][] | null {
  if (!/^-[- ]*$/.test(lines[1])) return null
  const starts = [...lines[1].matchAll(/-+/g)].map((match) => match.index)
  if (starts.length < 2) return null
  const rows: string[][] = []
  for (const line of [lines[0], ...lines.slice(2)]) {
    const characters = splitCharacters(line)
    if (starts.some((start) => start > 0 && start < characters.length && characters[start - 1] !== ' ')) return null
    // A cell reaches to the start of the next column, so values longer than the ruler stay whole.
    rows.push(starts.map((start, index) => characters.slice(start, starts[index + 1]).join('').trim()))
  }
  return rows
}

/** User-perceived characters, as Swift counts columns. */
function splitCharacters(line: string): string[] {
  return typeof Intl.Segmenter === 'function' ? Array.from(new Intl.Segmenter().segment(line), (part) => part.segment) : Array.from(line)
}

// MARK: Copying rendered blocks

/** Text of rendered inline content; with `markdown`, links and marks are written back as Markdown. */
function inlineText(node: Node, markdown: boolean): string {
  if (node.nodeType === Node.TEXT_NODE) return node.textContent ?? ''
  if (!(node instanceof HTMLElement)) return ''
  // Controls and image placeholders are not a part of the text.
  if (node.matches('.restore-button')) return ''
  if (node.matches('.md-image-button')) return node.nextElementSibling ? '' : node.getAttribute('aria-label') ?? ''
  if (node.tagName === 'BR') return '\n'
  if (node.tagName === 'INPUT') return node.hasAttribute('checked') ? '[x] ' : '[ ] '
  if (markdown && node.tagName === 'CODE') return codeSpan(node.textContent ?? '')
  const text = Array.from(node.childNodes, (child) => inlineText(child, markdown)).join('')
  if (!markdown || !text.trim()) return text
  switch (node.tagName) {
    case 'STRONG': return `**${text}**`
    case 'EM': return `*${text}*`
    case 'DEL': return `~~${text}~~`
    case 'A': return markdownLink(text, node.getAttribute('href') ?? '')
    case 'BUTTON': return node.dataset.restore ? markdownLink(text, 'switchboard-chat:' + node.dataset.restore) : text
    default: return text
  }
}

function codeSpan(text: string): string {
  const longest = Math.max(0, ...Array.from(text.matchAll(/`+/g), (run) => run[0].length))
  const fence = '`'.repeat(longest + 1)
  return longest > 0 ? `${fence} ${text} ${fence}` : fence + text + fence
}

function markdownLink(text: string, href: string): string {
  if (!href || text === href || text === '`' + href + '`') return text
  return `[${text}](${/[\s()]/.test(href) ? `<${href}>` : href})`
}

function tableCells(table: HTMLTableElement, markdown: boolean): string[][] {
  return Array.from(table.rows, (row) => Array.from(row.cells, (cell) =>
    Array.from(cell.childNodes, (child) => inlineText(child, markdown)).join('').replace(/[\t\r\n]+/g, ' ').trim()))
}

/** A Markdown pipe table for a rendered table. */
export function tableMarkdown(table: HTMLTableElement): string {
  const [header = [], ...body] = tableCells(table, true).map((row) => row.map((cell) => cell.replace(/\|/g, '\\|')))
  // Numbers in a drawn table are aligned for display only; its source has no alignment.
  const drawn = table.closest('.drawn-table-block') !== null
  const delimiter = Array.from(table.rows[0]?.cells ?? [], (cell) => {
    const align = drawn ? null : cell.getAttribute('align')
    return align === 'center' ? ':---:' : align === 'right' ? '---:' : '---'
  })
  return [header, delimiter, ...body].map((row) => `| ${row.join(' | ')} |`).join('\n')
}

/** Tab-separated plain text of a rendered table, for spreadsheets. */
export function tableTSV(table: HTMLTableElement): string {
  return tableCells(table, false).map((row) => row.join('\t')).join('\n')
}

const blockTags = new Set(['P', 'UL', 'OL', 'LI', 'BLOCKQUOTE', 'DIV', 'HR', 'H1', 'H2', 'H3', 'H4', 'H5', 'H6'])

/** Visible text of a rendered quote; paragraphs stay apart and list items keep their markers. */
export function quoteText(block: Element): string {
  const parts: string[] = []
  let inline = ''
  const flush = () => {
    if (inline.trim()) parts.push(inline.trim())
    inline = ''
  }
  for (const child of block.childNodes) {
    if (!(child instanceof HTMLElement) || !blockTags.has(child.tagName)) {
      inline += inlineText(child, false)
      continue
    }
    flush()
    const text = blockText(child)
    if (text) parts.push(text)
  }
  flush()
  return parts.join(block.tagName === 'LI' ? '\n' : '\n\n')
}

function blockText(block: HTMLElement): string {
  if (block.tagName === 'DIV') {
    const code = block.querySelector('pre code')
    if (code) return code.textContent ?? ''
    const table = block.querySelector('table')
    return table ? tableTSV(table) : quoteText(block)
  }
  if (block.tagName !== 'UL' && block.tagName !== 'OL') return quoteText(block)
  const first = Number(block.getAttribute('start') ?? 1)
  return Array.from(block.children, (item, index) => {
    const marker = block.tagName === 'OL' ? `${first + index}. ` : '- '
    return marker + quoteText(item).replace(/\n(?=[^\n])/g, '\n' + ' '.repeat(marker.length))
  }).join('\n')
}

// MARK: Sources

export interface WebSource {
  url: string
  /** Without `www.`. */
  host: string
  title: string | null
}

/** An answer with fewer links shows no list of sources. */
export const sourcesThreshold = 3

/** Web pages an answer links to outside fenced code: Markdown links first, then bare addresses. */
export function extractWebSources(text: string): WebSource[] {
  // Most answers link to nothing; they skip the scan.
  if (!/:\/\/|www\./i.test(text)) return []
  const result: WebSource[] = []
  const seen = new Set<string>()
  const add = (url: string, title: string | null) => {
    const key = url.replace(/\/$/, '')
    if (seen.has(key) || !URL.canParse(url)) return
    seen.add(key)
    const host = new URL(url).hostname.replace(/^www\./, '')
    result.push({ url, host, title: title && title !== host && title !== url ? title : null })
  }
  const bare = withoutFences(text).replace(
    /(!?)\[([^[\]]+)\]\((https?:\/\/(?:[^()\s]|\([^()\s]*\))+)\)/gi,
    (match, image: string, title: string, url: string) => {
      if (image) return match
      add(url, title.replace(/\*\*|__|~~|`/g, '').replace(/\s+/g, ' ').trim())
      return ' '
    },
  )
  for (const [match] of bare.matchAll(/(?:https?:\/\/|\bwww\.)[^\s<>"`|\\\]]+/gi)) {
    const url = trimAddress(match)
    add(/^www\./i.test(url) ? 'http://' + url : url, null)
  }
  return result
}

/** Drops punctuation that ends the sentence, and a closing bracket that the address did not open. */
function trimAddress(address: string): string {
  let url = address
  for (;;) {
    const last = url[url.length - 1]
    const unopened = last === ')' && url.split(')').length > url.split('(').length
    if (!unopened && !/[.,;:!?'*_~»”’…}]$/.test(url)) return url
    url = url.slice(0, -1)
  }
}

function withoutFences(text: string): string {
  let fence: OpenFence | null = null
  return text.replace(/\r\n/g, '\n').split('\n').filter((line) => {
    if (fence) {
      if (isFenceClose(line, fence)) fence = null
      return false
    }
    fence = parseFenceOpen(line)
    return !fence
  }).join('\n')
}
