// Files that an agent names in an answer: `[a](/Users/me/app/a.md#L10)`, `file:///…`, `docs/a.md`, `src/a.swift:42`.
import { parseFilePlace, type FilePlace } from './remoteEditors'

export interface ChatFileLink extends FilePlace {
  /** The path with its line, as `path:line:col`. */
  displayPath: string
}

export type FileLinkKind = 'markdown' | 'json' | 'text' | 'pdf' | 'html' | 'office' | 'image' | 'video' | 'other'

/** With digits after it, such a word would look like a file with a line. */
const reserved = /^(?:https?|mailto|switchboard-chat|javascript|vbscript|data|blob|about|tel|sms|localhost|\d+(?:\.\d+){3}):/i
const scheme = /^[a-z][a-z0-9+.-]*:/i
const controlCharacters = /[\u0000-\u001f\u007f]/
/** With a letter in it: `v1.2` has no extension. */
const extension = /\.(?=\w*[a-z])\w{1,10}$/i

/** `explicit` is a Markdown link; inline code is not one, so there only an unmistakable path counts. */
export function parseChatFileLink(href: string, { explicit = true }: { explicit?: boolean } = {}): ChatFileLink | null {
  let text = href.trim()
  if (!text || controlCharacters.test(text) || reserved.test(text)) return null
  const url = /^file:\/\/(?:localhost)?(?=\/)/i.exec(text)
  if (url) text = text.slice(url[0].length)
  if (!explicit && /\s/.test(text)) return null

  const anchor = /#[^/#]*$/.exec(text)
  const lines = anchor && /^#L([1-9]\d*)(?:-L?\d+)?$/i.exec(anchor[0])
  if (anchor) text = text.slice(0, anchor.index)
  const place = parseFilePlace(text.replace(/(:\d+)-\d+$/, '$1'))
  if (!place) return null
  let path = place.path
  if (scheme.test(path)) return null
  if (url || explicit) {
    try {
      path = decodeURIComponent(path)
    } catch {
      // A name with a bare `%`.
    }
  }
  if (path.startsWith('//') || path.startsWith('?') || controlCharacters.test(path)) return null

  const line = lines ? Number(lines[1]) : place.line
  if (!explicit && !url) {
    if (/[*?{}<>|$"'`\\]/.test(path) || path.endsWith('/')) return null
    if (!extension.test(path) && !(path.includes('/') && line)) return null
    if (!path.includes('/') && !line) return null
  }
  const col = lines ? undefined : place.col
  return {
    path, displayPath: path + (line ? `:${line}` : '') + (line && col ? `:${col}` : ''),
    ...(line ? { line } : {}), ...(line && col ? { col } : {}),
  }
}

/** Lets a message without file links keep its cached render. */
export function mentionsFileLink(text: string): boolean {
  return /\]\(|\]:|<file:|`[^`\n]*[/:]/i.test(text)
}

const kinds: ReadonlyArray<readonly [FileLinkKind, RegExp]> = [
  ['markdown', /\.(?:md|markdown|mdx)$/i],
  ['json', /\.(?:json|jsonl|jsonc)$/i],
  ['pdf', /\.pdf$/i],
  ['html', /\.html?$/i],
  ['office', /\.(?:docx?|xlsx?|pptx?|od[tsp]|rtf|pages|numbers|key)$/i],
  // The raster and video types of `DirectFilePreviewHandler`.
  ['image', /\.(?:png|jpe?g|webp|gif|avif)$/i],
  ['video', /\.(?:mp4|m4v|webm)$/i],
  ['other', /\.(?:zip|gz|tgz|bz2|xz|7z|rar|tar|dmg|pkg|exe|bin|mov|mp3|m4a|wav|heic|tiff?|woff2?|ttf|otf|sqlite)$/i],
]

export function classifyFileLink(path: string): FileLinkKind {
  return kinds.find(([, pattern]) => pattern.test(path))?.[0] ?? 'text'
}
