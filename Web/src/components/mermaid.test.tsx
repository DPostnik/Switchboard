// @vitest-environment happy-dom
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
import { setLanguage } from '../i18n'
import { s } from '../i18n/strings'
import { MermaidBlock } from './MermaidBlock'
import {
  clearMermaidCache,
  hasMermaidFence,
  sanitizeMermaidSVG,
  setMermaidRendererForTests,
  splitMarkdownMermaid,
} from './mermaid'

describe('splitMarkdownMermaid', () => {
  it('splits prose and mermaid blocks while preserving non-mermaid fences', () => {
    const md = [
      'Intro paragraph.',
      '',
      '```mermaid',
      'flowchart TD',
      '  A --> B',
      '```',
      '',
      '````markdown',
      '```mermaid',
      '  ignored inside markdown',
      '```',
      '````',
      '',
      '~~~MERMAID',
      'stateDiagram-v2',
      '  [*] --> Ready',
      '~~~',
    ].join('\n')

    expect(hasMermaidFence(md)).toBe(true)
    const segments = splitMarkdownMermaid(md)
    expect(segments.map((seg) => seg.kind)).toEqual(['markdown', 'mermaid', 'markdown', 'mermaid'])
    expect(segments[1]).toEqual({ kind: 'mermaid', source: 'flowchart TD\n  A --> B', closed: true })
    expect(segments[3]).toEqual({ kind: 'mermaid', source: 'stateDiagram-v2\n  [*] --> Ready', closed: true })
  })

  it('marks an unclosed mermaid fence as streaming (closed: false)', () => {
    const segments = splitMarkdownMermaid('Before\n```mermaid\nsequenceDiagram\n  A->>B: hi')
    expect(segments).toEqual([
      { kind: 'markdown', text: 'Before' },
      { kind: 'mermaid', source: 'sequenceDiagram\n  A->>B: hi', closed: false },
    ])
  })

  it('sanitizes dangerous SVG tags and event handlers', () => {
    const dirty = '<svg><script>alert(1)</script><g onclick="evil()"><rect width="10" height="10"/></g></svg>'
    const clean = sanitizeMermaidSVG(dirty)
    expect(clean).toContain('<svg>')
    expect(clean).not.toContain('<script')
    expect(clean).not.toContain('onclick')
  })
})

describe('MermaidBlock UI', () => {
  let container: HTMLElement
  let root: Root

  beforeEach(() => {
    setLanguage('en')
    container = document.createElement('div')
    document.body.appendChild(container)
    root = createRoot(container)
    clearMermaidCache()
  })

  afterEach(async () => {
    await act(async () => root.unmount())
    container.remove()
    setMermaidRendererForTests(null)
    vi.restoreAllMocks()
  })

  it('shows raw code while streaming without invoking Mermaid renderer', async () => {
    const spy = vi.fn(async () => ({ ok: true as const, svg: '<svg><text>Diagram</text></svg>' }))
    setMermaidRendererForTests(spy)

    await act(async () => {
      root.render(<MermaidBlock source={'flowchart LR\n  A --> B'} closed={false} streaming={true} lang="en" />)
    })

    expect(spy).not.toHaveBeenCalled()
    expect(container.querySelector('pre code')?.textContent).toBe('flowchart LR\n  A --> B')
    expect(container.querySelector('.mermaid-diagram')).toBeNull()
  })

  it('renders diagram, toggles source, copies code, and opens zoom modal', async () => {
    const writeText = vi.fn(async () => {})
    Object.defineProperty(navigator, 'clipboard', { value: { writeText }, configurable: true })

    const spy = vi.fn(async () => ({ ok: true as const, svg: '<svg data-test="ok"><rect width="20" height="20"/></svg>' }))
    setMermaidRendererForTests(spy)

    await act(async () => {
      root.render(<MermaidBlock source={'stateDiagram-v2\n  [*] --> Active'} closed={true} streaming={false} lang="en" />)
    })

    expect(spy).toHaveBeenCalledTimes(1)
    expect(container.querySelector('.mermaid-diagram svg[data-test="ok"]')).not.toBeNull()

    // Toggle to source view and back to diagram.
    const buttons = () => [...container.querySelectorAll<HTMLButtonElement>('button')]
    const sourceBtn = buttons().find((b) => b.textContent === s('mermaidSource'))!
    await act(async () => sourceBtn.click())
    expect(container.querySelector('pre code')?.textContent).toBe('stateDiagram-v2\n  [*] --> Active')

    const diagramBtn = buttons().find((b) => b.textContent === s('mermaidDiagram'))!
    await act(async () => diagramBtn.click())
    expect(container.querySelector('.mermaid-diagram svg[data-test="ok"]')).not.toBeNull()

    // Copy raw source.
    const copyBtn = buttons().find((b) => b.textContent === s('copy'))!
    await act(async () => copyBtn.click())
    expect(writeText).toHaveBeenCalledWith('stateDiagram-v2\n  [*] --> Active')

    // Expand modal and test zoom controls.
    const expandBtn = buttons().find((b) => b.textContent === s('mermaidExpand'))!
    await act(async () => expandBtn.click())
    const viewer = document.querySelector('.lightbox[role="dialog"]')
    // A message clips fixed elements inside it, so the viewer must not be its descendant.
    expect(viewer?.parentElement).toBe(document.body)
    expect(viewer?.querySelector('.mermaid-lightbox-canvas svg[data-test="ok"]')).not.toBeNull()
    expect(document.activeElement).toBe(viewer)

    const zoomIn = document.querySelector<HTMLButtonElement>(`button[aria-label="${s('mermaidZoomIn')}"]`)!
    await act(async () => zoomIn.click())
    expect(document.querySelector('.mermaid-zoom-controls')?.textContent).toContain('125%')

    const zoomReset = document.querySelector<HTMLButtonElement>(`button[aria-label="${s('mermaidZoomReset')}"]`)!
    await act(async () => zoomReset.click())
    expect(document.querySelector('.mermaid-zoom-controls')?.textContent).toContain('100%')

    // Escape closes the modal.
    await act(async () => {
      window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape' }))
    })
    expect(document.querySelector('.lightbox[role="dialog"]')).toBeNull()
  })

  it('shows syntax error notice and raw code on render failure', async () => {
    setMermaidRendererForTests(async () => ({ ok: false, error: 'Parse error on line 2' }))

    await act(async () => {
      root.render(<MermaidBlock source={'flowchart TD\n  A -->'} closed={true} streaming={false} lang="en" />)
    })

    const alert = container.querySelector('[role="alert"]')
    expect(alert?.textContent).toContain('Parse error on line 2')
    expect(container.querySelector('pre code')?.textContent).toBe('flowchart TD\n  A -->')
  })
})
