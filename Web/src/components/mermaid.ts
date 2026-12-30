import type { ThemeId } from './theme'
import DOMPurify from 'dompurify'

export type MarkdownSegment =
  | { kind: 'markdown'; text: string }
  | { kind: 'mermaid'; source: string; closed: boolean }

export type MermaidRenderResult =
  | { ok: true; svg: string }
  | { ok: false; error: string }

const MERMAID_HINT_RE = /^[ \t]*(?:`{3,}|~{3,})[ \t]*mermaid(?:[ \t{]|$)/im

/** Fast check so messages without Mermaid fences take the existing single-block Markdown path. */
export function hasMermaidFence(text: string): boolean {
  return MERMAID_HINT_RE.test(text)
}

export interface OpenFence {
  char: '`' | '~'
  count: number
  indent: number
  isMermaid: boolean
}

export function parseFenceOpen(line: string): OpenFence | null {
  let indent = 0
  while (indent < line.length && (line[indent] === ' ' || line[indent] === '\t')) {
    indent += 1
  }
  const trimmed = line.slice(indent)
  const char = trimmed[0]
  if (char !== '`' && char !== '~') return null
  let count = 0
  while (count < trimmed.length && trimmed[count] === char) count += 1
  if (count < 3) return null
  const info = trimmed.slice(count).trim()
  if (char === '`' && info.includes('`')) return null
  const lang = (info.split(/[\s{]/)[0] ?? '').toLowerCase()
  return { char, count, indent, isMermaid: lang === 'mermaid' }
}

export function isFenceClose(line: string, fence: OpenFence): boolean {
  const trimmed = line.trim()
  let count = 0
  while (count < trimmed.length && trimmed[count] === fence.char) count += 1
  return count >= fence.count && count === trimmed.length
}

function stripIndent(line: string, maxSpaces: number): string {
  let removed = 0
  while (removed < maxSpaces && removed < line.length && line[removed] === ' ') removed += 1
  return line.slice(removed)
}

/** Splits a Markdown message into regular Markdown chunks and top-level Mermaid fenced blocks. */
export function splitMarkdownMermaid(text: string): MarkdownSegment[] {
  if (!hasMermaidFence(text)) {
    return text ? [{ kind: 'markdown', text }] : []
  }
  const lines = text.replace(/\r\n/g, '\n').split('\n')
  const segments: MarkdownSegment[] = []
  let mdBuffer: string[] = []
  let activeFence: OpenFence | null = null
  let mermaidBuffer: string[] = []

  const flushMarkdown = () => {
    if (mdBuffer.length === 0) return
    const chunk = mdBuffer.join('\n')
    mdBuffer = []
    if (chunk.trim().length > 0) {
      segments.push({ kind: 'markdown', text: chunk })
    }
  }

  for (const line of lines) {
    if (!activeFence) {
      const opened = parseFenceOpen(line)
      if (opened) {
        if (opened.isMermaid) {
          flushMarkdown()
          activeFence = opened
          mermaidBuffer = []
        } else {
          activeFence = opened
          mdBuffer.push(line)
        }
      } else {
        mdBuffer.push(line)
      }
      continue
    }

    if (isFenceClose(line, activeFence)) {
      if (activeFence.isMermaid) {
        segments.push({ kind: 'mermaid', source: mermaidBuffer.join('\n'), closed: true })
        mermaidBuffer = []
      } else {
        mdBuffer.push(line)
      }
      activeFence = null
      continue
    }

    if (activeFence.isMermaid) {
      mermaidBuffer.push(stripIndent(line, activeFence.indent))
    } else {
      mdBuffer.push(line)
    }
  }

  if (activeFence?.isMermaid) {
    segments.push({ kind: 'mermaid', source: mermaidBuffer.join('\n'), closed: false })
  }
  flushMarkdown()
  return segments
}

/** Palette tokens (`styles.css`) of the themes whose diagrams follow the mapping of the Mac app's `MermaidRenderer.themeVariablesJSON`. */
const diagramTokens = {
  'dusk-paper': { dark: false, surface: '#d3c9b6', ink: '#221e18', borderStrong: '#978a71', subtle: '#b7ab94', accentWash: '#bfb9a8', accentDeep: '#183a52', muted: '#3f382d', code: '#bfb39d' },
  'forest-dusk': { dark: true, surface: '#3c474d', ink: '#d8ccb2', borderStrong: '#5b686e', subtle: '#3c474d', accentWash: '#414d47', accentDeep: '#b6cb95', muted: '#bbc0b1', code: '#2b3338' },
  'one-dark-pro': { dark: true, surface: '#2c313a', ink: '#c8cdd6', borderStrong: '#4f5666', subtle: '#2f343e', accentWash: '#2d3f50', accentDeep: '#6db6f2', muted: '#a0a7b4', code: '#21252b' },
}

export function mermaidThemeVariables(theme: ThemeId): Record<string, string | boolean> {
  if (theme === 'dusk-paper' || theme === 'forest-dusk' || theme === 'one-dark-pro') {
    const p = diagramTokens[theme]
    return {
      darkMode: p.dark, background: p.code, edgeLabelBackground: p.code, lineColor: p.muted,
      fontFamily: "-apple-system, BlinkMacSystemFont, 'SF Pro Text', system-ui, sans-serif", fontSize: '13px',
      primaryColor: p.surface, mainBkg: p.surface, actorBkg: p.surface,
      secondaryColor: p.subtle, clusterBkg: p.subtle, labelBoxBkgColor: p.subtle,
      tertiaryColor: p.accentWash, noteBkgColor: p.accentWash, tertiaryBorderColor: p.accentDeep, noteBorderColor: p.accentDeep,
      primaryBorderColor: p.borderStrong, secondaryBorderColor: p.borderStrong, nodeBorder: p.borderStrong, clusterBorder: p.borderStrong,
      actorBorder: p.borderStrong, actorLineColor: p.borderStrong, labelBoxBorderColor: p.borderStrong,
      primaryTextColor: p.ink, secondaryTextColor: p.ink, tertiaryTextColor: p.ink, textColor: p.ink, titleColor: p.ink, actorTextColor: p.ink,
      signalColor: p.ink, signalTextColor: p.ink, labelTextColor: p.ink, loopTextColor: p.ink, noteTextColor: p.ink,
    }
  }
  if (theme === 'midnight-slate') {
    return {
      darkMode: true,
      background: '#161a24',
      fontFamily: "-apple-system, BlinkMacSystemFont, 'SF Pro Text', system-ui, sans-serif",
      fontSize: '13px',
      primaryColor: '#1b202d',
      primaryTextColor: '#edf0f7',
      primaryBorderColor: '#363f54',
      secondaryColor: '#23293a',
      secondaryTextColor: '#edf0f7',
      secondaryBorderColor: '#363f54',
      tertiaryColor: '#1f2847',
      tertiaryTextColor: '#edf0f7',
      tertiaryBorderColor: '#7b89e6',
      lineColor: '#9aa4ba',
      textColor: '#edf0f7',
      mainBkg: '#1b202d',
      nodeBorder: '#363f54',
      clusterBkg: '#12151d',
      clusterBorder: '#363f54',
      titleColor: '#edf0f7',
      edgeLabelBackground: '#161a24',
      actorBkg: '#1b202d',
      actorBorder: '#363f54',
      actorTextColor: '#edf0f7',
      actorLineColor: '#4c5773',
      signalColor: '#edf0f7',
      signalTextColor: '#edf0f7',
      labelBoxBkgColor: '#23293a',
      labelBoxBorderColor: '#363f54',
      labelTextColor: '#edf0f7',
      loopTextColor: '#edf0f7',
      noteBkgColor: '#1f2847',
      noteBorderColor: '#7b89e6',
      noteTextColor: '#edf0f7',
    }
  }
  return {
    darkMode: false,
    background: '#f3f3f6',
    fontFamily: "-apple-system, BlinkMacSystemFont, 'SF Pro Text', system-ui, sans-serif",
    fontSize: '13px',
    primaryColor: '#ffffff',
    primaryTextColor: '#18181b',
    primaryBorderColor: '#d4d4dc',
    secondaryColor: '#eaeaef',
    secondaryTextColor: '#18181b',
    secondaryBorderColor: '#d4d4dc',
    tertiaryColor: '#eef3fe',
    tertiaryTextColor: '#18181b',
    tertiaryBorderColor: '#1d4ed8',
    lineColor: '#5b5b64',
    textColor: '#18181b',
    mainBkg: '#ffffff',
    nodeBorder: '#d4d4dc',
    clusterBkg: '#f4f4f6',
    clusterBorder: '#d4d4dc',
    titleColor: '#18181b',
    edgeLabelBackground: '#f3f3f6',
    actorBkg: '#ffffff',
    actorBorder: '#d4d4dc',
    actorTextColor: '#18181b',
    actorLineColor: '#c7c7d1',
    signalColor: '#18181b',
    signalTextColor: '#18181b',
    labelBoxBkgColor: '#eaeaef',
    labelBoxBorderColor: '#d4d4dc',
    labelTextColor: '#18181b',
    loopTextColor: '#18181b',
    noteBkgColor: '#eef3fe',
    noteBorderColor: '#1d4ed8',
    noteTextColor: '#18181b',
  }
}

export function cleanMermaidError(error: unknown): string {
  const raw = error instanceof Error ? error.message : String(error ?? '')
  const firstLine = raw
    .replace(/\r\n/g, '\n')
    .split('\n')
    .map((line) => line.trim())
    .find((line) => line.length > 0) ?? ''
  if (!firstLine) return 'Mermaid syntax error'
  return firstLine.length > 180 ? firstLine.slice(0, 177) + '…' : firstLine
}

const FORBIDDEN_SVG_TAGS = new Set(['script', 'iframe', 'object', 'embed', 'form', 'base', 'meta'])
const UNSAFE_URL_RE = /^\s*(?:javascript|vbscript|data:text\/html):/i

/** Defense-in-depth SVG sanitizer on top of Mermaid's own `securityLevel: 'strict'`. */
export function sanitizeMermaidSVG(svg: string): string {
  if (typeof DOMParser === 'undefined') {
    return DOMPurify.sanitize(svg, {
      USE_PROFILES: { svg: true, svgFilters: true, html: true },
      ADD_TAGS: ['foreignObject'],
      FORBID_TAGS: ['script', 'iframe', 'object', 'embed', 'form'],
      FORBID_ATTR: ['onerror', 'onload', 'onclick', 'onmouseover', 'onfocus'],
    })
  }
  const doc = new DOMParser().parseFromString(svg, 'text/html')
  const root = doc.body.querySelector('svg')
  if (!root) return ''
  for (const el of [...root.querySelectorAll('*')]) {
    if (FORBIDDEN_SVG_TAGS.has(el.tagName.toLowerCase())) {
      el.remove()
      continue
    }
    for (const attr of [...el.attributes]) {
      const name = attr.name.toLowerCase()
      if (name.startsWith('on') || ((name === 'href' || name === 'xlink:href' || name === 'src') && UNSAFE_URL_RE.test(attr.value))) {
        el.removeAttribute(attr.name)
      }
    }
  }
  for (const attr of [...root.attributes]) {
    if (attr.name.toLowerCase().startsWith('on')) root.removeAttribute(attr.name)
  }
  return root.outerHTML
}

type RendererFn = (source: string, theme: ThemeId) => Promise<MermaidRenderResult>

let customRendererForTests: RendererFn | null = null
let renderSequence = 0
let renderChain: Promise<unknown> = Promise.resolve()

const MAX_CACHE_ENTRIES = 64
const renderCache = new Map<string, MermaidRenderResult>()

export function clearMermaidCache(): void {
  renderCache.clear()
}

export function setMermaidRendererForTests(renderer: RendererFn | null): void {
  customRendererForTests = renderer
  renderCache.clear()
}

async function defaultRenderMermaid(source: string, theme: ThemeId): Promise<MermaidRenderResult> {
  try {
    const mod = await import('mermaid')
    const mermaid = mod.default
    mermaid.initialize({
      startOnLoad: false,
      securityLevel: 'strict',
      theme: 'base',
      themeVariables: mermaidThemeVariables(theme) as Record<string, string>,
      suppressErrorRendering: true,
      flowchart: { useMaxWidth: false },
      sequence: { useMaxWidth: false },
      state: { useMaxWidth: false },
    })
    renderSequence += 1
    const id = `sb-mermaid-${renderSequence}`
    const { svg } = await mermaid.render(id, source)
    const clean = sanitizeMermaidSVG(svg)
    if (!clean.includes('<svg')) {
      return { ok: false, error: 'Mermaid produced empty SVG' }
    }
    return { ok: true, svg: clean }
  } catch (error) {
    return { ok: false, error: cleanMermaidError(error) }
  }
}

export function renderMermaidDiagram(source: string, theme: ThemeId): Promise<MermaidRenderResult> {
  const key = `${theme}\0${source}`
  const hit = renderCache.get(key)
  if (hit) {
    renderCache.delete(key)
    renderCache.set(key, hit)
    return Promise.resolve(hit)
  }

  const run = async (): Promise<MermaidRenderResult> => {
    const again = renderCache.get(key)
    if (again) return again
    const fn = customRendererForTests ?? defaultRenderMermaid
    const result = await fn(source, theme)
    if (renderCache.size >= MAX_CACHE_ENTRIES) {
      const oldest = renderCache.keys().next().value
      if (oldest !== undefined) renderCache.delete(oldest)
    }
    renderCache.set(key, result)
    return result
  }

  // Serialize Mermaid initialize+render calls so concurrent diagrams do not stomp on shared global theme config.
  const scheduled = renderChain.then(run, run)
  renderChain = scheduled.catch(() => {})
  return scheduled
}
