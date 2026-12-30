import { memo, useCallback, useEffect, useRef, useState, type MouseEvent } from 'react'
import { createPortal } from 'react-dom'
import { s } from '../i18n/strings'
import { Icon } from './Icon'
import { useLightboxFocus } from './lightboxFocus'
import { renderMermaidDiagram, type MermaidRenderResult } from './mermaid'
import { parseThemePreference, resolveTheme, systemPrefersDark, type ThemeId } from './theme'

function currentTheme(): ThemeId {
  const theme = typeof document === 'undefined' ? null : document.documentElement.dataset.theme
  return resolveTheme(parseThemePreference(theme), systemPrefersDark())
}

interface MermaidBlockProps {
  source: string
  closed: boolean
  streaming: boolean
  lang: string
}

export const MermaidBlock = memo(function MermaidBlock({ source, closed, streaming }: MermaidBlockProps) {
  const [theme, setTheme] = useState<ThemeId>(currentTheme)
  const [result, setResult] = useState<MermaidRenderResult | null>(null)
  const [showSource, setShowSource] = useState(false)
  const [expanded, setExpanded] = useState(false)
  const [copied, setCopied] = useState(false)
  const copyTimer = useRef<number | null>(null)

  const shouldRenderDiagram = !streaming && closed

  useEffect(() => {
    if (typeof document === 'undefined' || typeof MutationObserver === 'undefined') return
    const observer = new MutationObserver(() => setTheme(currentTheme()))
    observer.observe(document.documentElement, { attributes: true, attributeFilter: ['data-theme'] })
    return () => observer.disconnect()
  }, [])

  useEffect(() => {
    if (!shouldRenderDiagram) {
      setResult(null)
      return
    }
    let cancelled = false
    void renderMermaidDiagram(source, theme).then((next) => {
      if (!cancelled) setResult(next)
    })
    return () => { cancelled = true }
  }, [shouldRenderDiagram, source, theme])

  useEffect(() => () => {
    if (copyTimer.current !== null) window.clearTimeout(copyTimer.current)
  }, [])

  const copySource = () => {
    void navigator.clipboard?.writeText(source).then(() => {
      setCopied(true)
      if (copyTimer.current !== null) window.clearTimeout(copyTimer.current)
      copyTimer.current = window.setTimeout(() => setCopied(false), 1500)
    }, () => {})
  }

  const closeViewer = useCallback(() => setExpanded(false), [])

  const hasDiagram = shouldRenderDiagram && result?.ok === true
  const renderError = shouldRenderDiagram && result?.ok === false ? result.error : null
  const isRendering = shouldRenderDiagram && result === null

  return (
    <div className="code-block mermaid-block">
      <div className="code-head">
        <span className="code-lang">mermaid</span>
        <div className="mermaid-actions">
          {hasDiagram && (
            <button
              type="button"
              className="mermaid-action"
              onClick={() => setShowSource((value) => !value)}
            >
              {showSource ? s('mermaidDiagram') : s('mermaidSource')}
            </button>
          )}
          {hasDiagram && (
            <button
              type="button"
              className="mermaid-action"
              onClick={() => setExpanded(true)}
            >
              {s('mermaidExpand')}
            </button>
          )}
          <button
            type="button"
            className="code-copy"
            data-copied={copied ? '1' : undefined}
            onClick={copySource}
          >
            {copied ? s('copied') : s('copy')}
          </button>
        </div>
      </div>

      {renderError && (
        <div className="mermaid-error" role="alert">
          <strong>{s('mermaidError')}:</strong> {renderError}
        </div>
      )}

      {isRendering && !showSource ? (
        <div className="mermaid-status" role="status">{s('mermaidRendering')}</div>
      ) : hasDiagram && !showSource ? (
        <div
          className="mermaid-diagram"
          role="button"
          tabIndex={0}
          aria-label={s('mermaidExpand')}
          title={s('mermaidExpand')}
          onClick={() => setExpanded(true)}
          onKeyDown={(event) => {
            if (event.key === 'Enter' || event.key === ' ') {
              event.preventDefault()
              setExpanded(true)
            }
          }}
          dangerouslySetInnerHTML={{ __html: result.svg }}
        />
      ) : (
        <pre><code>{source}</code></pre>
      )}

      {expanded && hasDiagram && (
        <MermaidLightbox
          svg={result.svg}
          source={source}
          showSource={showSource}
          onToggleSource={() => setShowSource((value) => !value)}
          copied={copied}
          onCopy={copySource}
          onClose={closeViewer}
        />
      )}
    </div>
  )
})

/** The diagram in its own view with zoom; a zoomed diagram scrolls in both directions.
 *  It renders in `body`: `content-visibility` on a message traps and clips fixed elements inside it. */
function MermaidLightbox({ svg, source, showSource, onToggleSource, copied, onCopy, onClose }: {
  svg: string
  source: string
  showSource: boolean
  onToggleSource: () => void
  copied: boolean
  onCopy: () => void
  onClose: () => void
}) {
  const dialog = useRef<HTMLDivElement>(null)
  const [zoom, setZoom] = useState(1)
  useLightboxFocus(dialog, onClose)

  const adjustZoom = (delta: number) => setZoom((prev) => Math.max(0.25, Math.min(4, prev + delta)))
  const closeOnBackdrop = (event: MouseEvent) => { if (event.target === event.currentTarget) onClose() }

  return createPortal(
    <div ref={dialog} className="lightbox" role="dialog" aria-modal="true" aria-label={s('mermaidTitle')} tabIndex={-1}>
      <div className="lightbox-head">
        <span className="lightbox-title ellipsis">{s('mermaidTitle')}</span>
        <div className="lightbox-actions">
          {!showSource && (
            <div className="mermaid-zoom-controls">
              <button type="button" className="image-action" onClick={() => adjustZoom(-0.25)} aria-label={s('mermaidZoomOut')} title={s('mermaidZoomOut')}>
                −
              </button>
              <button type="button" className="image-action" onClick={() => setZoom(1)} aria-label={s('mermaidZoomReset')} title={s('mermaidZoomReset')}>
                {Math.round(zoom * 100)}%
              </button>
              <button type="button" className="image-action" onClick={() => adjustZoom(0.25)} aria-label={s('mermaidZoomIn')} title={s('mermaidZoomIn')}>
                +
              </button>
            </div>
          )}
          <button type="button" className="image-action" onClick={onToggleSource}>
            {showSource ? s('mermaidDiagram') : s('mermaidSource')}
          </button>
          <button type="button" className="image-action" onClick={onCopy}>{copied ? s('copied') : s('copy')}</button>
          <button type="button" className="icon-button" onClick={onClose} aria-label={s('close')} title={s('close')}>
            <Icon name="close" size={16} />
          </button>
        </div>
      </div>
      <div className="diagram-lightbox-body" tabIndex={0} onClick={closeOnBackdrop}>
        {showSource
          ? <pre><code>{source}</code></pre>
          : <div className="mermaid-lightbox-canvas" style={{ zoom }} dangerouslySetInnerHTML={{ __html: svg }} />}
      </div>
    </div>,
    document.body,
  )
}
