import { memo, useEffect, useRef, useState } from 'react'
import { s } from '../i18n/strings'
import { Icon } from './Icon'
import { renderMermaidDiagram, type MermaidRenderResult } from './mermaid'

function currentIsDark(): boolean {
  if (typeof document === 'undefined') return false
  const theme = document.documentElement.dataset.theme
  if (theme) return theme === 'midnight-slate'
  return typeof matchMedia === 'function' && matchMedia('(prefers-color-scheme: dark)').matches
}

interface MermaidBlockProps {
  source: string
  closed: boolean
  streaming: boolean
  lang: string
}

export const MermaidBlock = memo(function MermaidBlock({ source, closed, streaming }: MermaidBlockProps) {
  const [isDark, setIsDark] = useState<boolean>(currentIsDark)
  const [result, setResult] = useState<MermaidRenderResult | null>(null)
  const [showSource, setShowSource] = useState(false)
  const [expanded, setExpanded] = useState(false)
  const [zoom, setZoom] = useState(1)
  const [copied, setCopied] = useState(false)
  const copyTimer = useRef<number | null>(null)

  const shouldRenderDiagram = !streaming && closed

  useEffect(() => {
    if (typeof document === 'undefined' || typeof MutationObserver === 'undefined') return
    const observer = new MutationObserver(() => setIsDark(currentIsDark()))
    observer.observe(document.documentElement, { attributes: true, attributeFilter: ['data-theme'] })
    return () => observer.disconnect()
  }, [])

  useEffect(() => {
    if (!shouldRenderDiagram) {
      setResult(null)
      return
    }
    let cancelled = false
    void renderMermaidDiagram(source, isDark).then((next) => {
      if (!cancelled) setResult(next)
    })
    return () => { cancelled = true }
  }, [shouldRenderDiagram, source, isDark])

  useEffect(() => {
    if (!expanded) return
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === 'Escape') {
        event.preventDefault()
        event.stopPropagation()
        setExpanded(false)
      }
    }
    window.addEventListener('keydown', onKeyDown, true)
    return () => window.removeEventListener('keydown', onKeyDown, true)
  }, [expanded])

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

  const adjustZoom = (delta: number) => {
    setZoom((prev) => Math.max(0.25, Math.min(4, Math.round((prev + delta) * 100) / 100)))
  }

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
              onClick={() => { setZoom(1); setExpanded(true) }}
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
          onClick={() => { setZoom(1); setExpanded(true) }}
          onKeyDown={(event) => {
            if (event.key === 'Enter' || event.key === ' ') {
              event.preventDefault()
              setZoom(1)
              setExpanded(true)
            }
          }}
          dangerouslySetInnerHTML={{ __html: result.svg }}
        />
      ) : (
        <pre><code>{source}</code></pre>
      )}

      {expanded && hasDiagram && (
        <div
          className="lightbox"
          role="dialog"
          aria-modal="true"
          aria-label={s('mermaidTitle')}
          onClick={() => setExpanded(false)}
        >
          <div className="lightbox-panel mermaid-lightbox-panel" onClick={(event) => event.stopPropagation()}>
            <div className="lightbox-head">
              <span className="lightbox-title ellipsis">{s('mermaidTitle')}</span>
              <div className="lightbox-actions">
                <div className="mermaid-zoom-controls">
                  <button
                    type="button"
                    className="image-action"
                    onClick={() => adjustZoom(-0.25)}
                    aria-label={s('mermaidZoomOut')}
                    title={s('mermaidZoomOut')}
                  >
                    −
                  </button>
                  <button
                    type="button"
                    className="image-action"
                    onClick={() => setZoom(1)}
                    aria-label={s('mermaidZoomReset')}
                    title={s('mermaidZoomReset')}
                  >
                    {Math.round(zoom * 100)}%
                  </button>
                  <button
                    type="button"
                    className="image-action"
                    onClick={() => adjustZoom(0.25)}
                    aria-label={s('mermaidZoomIn')}
                    title={s('mermaidZoomIn')}
                  >
                    +
                  </button>
                </div>
                <button
                  type="button"
                  className="image-action"
                  onClick={() => setShowSource((value) => !value)}
                >
                  {showSource ? s('mermaidDiagram') : s('mermaidSource')}
                </button>
                <button type="button" className="image-action" onClick={copySource}>
                  {copied ? s('copied') : s('copy')}
                </button>
                <button
                  type="button"
                  className="icon-button"
                  onClick={() => setExpanded(false)}
                  aria-label={s('close')}
                  title={s('close')}
                >
                  <Icon name="close" size={16} />
                </button>
              </div>
            </div>
            <div className="lightbox-body mermaid-lightbox-body">
              {showSource ? (
                <pre className="mermaid-lightbox-source"><code>{source}</code></pre>
              ) : (
                <div
                  className="mermaid-lightbox-canvas"
                  style={{ zoom }}
                  dangerouslySetInnerHTML={{ __html: result.svg }}
                />
              )}
            </div>
          </div>
        </div>
      )}
    </div>
  )
})
