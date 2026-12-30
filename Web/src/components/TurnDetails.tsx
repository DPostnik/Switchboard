import { memo, useCallback, useEffect, useRef, useState, type ReactNode } from 'react'
import { actionsTitle, exitCodeLabel, openInEditor, previewFile, s, thinkingTitle, turnPlanTitle, type StringKey } from '../i18n/strings'
import { editorTitle, parseFilePlace, type FilePlace } from '../protocol/remoteEditors'
import type { RemoteTurnActionStep, RemoteTurnDetail, RemoteTurnDetailSection, RemoteTurnSummary } from '../protocol/types'
import { PlanChecklist } from './AgentPlanCard'
import { useDirectBridge } from './DirectBridgeContext'
import type { EngineLike } from './engineLike'
import { formatElapsed } from './format'
import { Icon, type IconName } from './Icon'

interface TurnTarget {
  engine: EngineLike
  deviceID: string
  chatID: string
  /** `RemoteTurnSummary.id`. */
  turn: string
  macOnline: boolean
  /** Direct mode: shows a file of an action on this page. */
  onPreviewFile?: (file: FilePlace) => void
}

interface Props extends Omit<TurnTarget, 'turn'> {
  summary: RemoteTurnSummary
  /** The chat's plan card already shows this plan. */
  hidePlan?: boolean
  /** Runs before a section opens or closes, so the transcript can hold its position. */
  onToggle?: () => void
  /** Only re-renders the memoized strip when the interface language changes. */
  lang: string
}

/** The pages of one section, loaded from the Mac while the section is open. */
function useDetailPages({ engine, deviceID, chatID, turn, macOnline }: TurnTarget, section: RemoteTurnDetailSection, step?: string) {
  const [pages, setPages] = useState<RemoteTurnDetail[]>([])
  const [loading, setLoading] = useState(false)
  const [error, setError] = useState<StringKey | null>(null)
  const request = useRef(0)
  const load = useCallback(async (offset: number) => {
    const id = ++request.current
    setLoading(true)
    setError(null)
    try {
      if (!engine.fetchTurnDetail) throw new Error('unsupported')
      const page = await engine.fetchTurnDetail(deviceID, chatID, turn, section, { ...(step ? { step } : {}), ...(offset ? { offset } : {}) })
      if (id !== request.current) return
      if (page.notFound || page.unavailable) setError(page.notFound ? 'turnNotFound' : 'turnUnavailable')
      else setPages((previous) => (offset ? [...previous, page] : [page]))
    } catch (failure) {
      if (id !== request.current) return
      setError(failure instanceof Error && failure.message === 'mac_offline' ? 'turnMacOffline' : 'turnLoadFailed')
    }
    setLoading(false)
  }, [engine, deviceID, chatID, turn, section, step])
  const empty = pages.length === 0
  useEffect(() => {
    // What is already here stays when the Mac goes away and returns.
    if (macOnline && empty) void load(0)
  }, [load, macOnline, empty])
  useEffect(() => () => { request.current += 1 }, [])
  return { pages, loading, error, load, nextOffset: pages.at(-1)?.nextOffset ?? null }
}

type Pages = ReturnType<typeof useDetailPages>

/** State of the section below its loaded part: progress, a problem with a retry, or the next page. */
function PageFooter({ detail, macOnline, nextOffset = detail.nextOffset }: { detail: Pages; macOnline: boolean; nextOffset?: number | null }) {
  const { pages, loading, error, load } = detail
  if (loading) return <p className="turn-details-note" role="status"><span className="pulse-dot" aria-hidden="true" /> {s('turnLoading')}</p>
  if (!macOnline && (pages.length === 0 || nextOffset != null)) return <p className="turn-details-note" role="status">{s('turnMacOffline')}</p>
  if (error) {
    return (
      <p className="turn-details-note" role="alert">
        {s(error)} <button type="button" className="turn-details-link" onClick={() => void load(pages.length ? nextOffset ?? 0 : 0)}>{s('tryAgain')}</button>
      </p>
    )
  }
  if (nextOffset == null) return null
  return <button type="button" className="turn-details-link" onClick={() => void load(nextOffset)}>{s('archiveLoadMore')}</button>
}

function CompletenessNote({ pages }: { pages: RemoteTurnDetail[] }) {
  if (pages.some((page) => page.archived)) return <p className="turn-details-note">{s('turnArchivedNote')}</p>
  if (pages.some((page) => page.capped)) return <p className="turn-details-note">{s('turnCappedNote')}</p>
  return null
}

const joinedText = (pages: RemoteTurnDetail[]) => pages.map((page) => page.text ?? '').join('')

function Thinking(props: TurnTarget) {
  const detail = useDetailPages(props, 'thinking')
  const text = joinedText(detail.pages)
  return (
    <>
      {text && (
        <div className="turn-thinking">
          {/* Codex starts each part with a `**Title**` line; every second piece is such a title. */}
          {text.split(/^\*\*(.+?)\*\*[ \t]*$/m).map((piece, index) => (index % 2 ? <strong key={index}>{piece}</strong> : piece))}
        </div>
      )}
      <CompletenessNote pages={detail.pages} />
      <PageFooter detail={detail} macOnline={props.macOnline} />
    </>
  )
}

const statusLabels: Record<string, StringKey> = {
  pending: 'actionPending',
  inProgress: 'actionInProgress',
  completed: 'actionCompleted',
  failed: 'actionFailed',
  awaitingApproval: 'actionAwaitingApproval',
  rejected: 'actionRejected',
  cancelled: 'actionCancelled',
}

/** Status, exit code and duration. A finished action with code 0 needs no code in the list. */
function Outcome({ value, full = false }: { value: Pick<RemoteTurnActionStep, 'status' | 'exitCode' | 'failed' | 'seconds'>; full?: boolean }) {
  const status = value.failed ? 'failed' : value.status ?? ''
  const label = Object.hasOwn(statusLabels, status) ? s(statusLabels[status]!) : null
  const code = value.exitCode != null && (full || value.exitCode !== 0) ? exitCodeLabel(value.exitCode) : null
  const seconds = value.seconds != null ? formatElapsed(value.seconds) : null
  if (!label && !code && !seconds) return null
  return (
    <span className="turn-action-outcome">
      {(label || code) && <span className={'turn-action-status ' + status}>{[label, code].filter(Boolean).join(' · ')}</span>}
      {seconds && <span>{seconds}</span>}
    </span>
  )
}

function CopyButton({ text, label }: { text: string; label: StringKey }) {
  const [copied, setCopied] = useState(false)
  const copy = () => {
    void navigator.clipboard?.writeText(text).then(() => {
      setCopied(true)
      setTimeout(() => setCopied(false), 1500)
    }, () => {})
  }
  const title = s(copied ? 'copied' : label)
  return <button type="button" className="icon-button small" onClick={copy} aria-label={title} title={title}><Icon name={copied ? 'check' : 'copy'} size={14} /></button>
}

/** Direct mode: opens one file of an action on this page or in the MacBook's editor. The Mac shortens long paths, and those name no single file. */
function OpenFileButtons({ chatID, location, onPreviewFile }: Pick<TurnTarget, 'chatID' | 'onPreviewFile'> & { location: string }) {
  const bridge = useDirectBridge()
  const file = bridge && parseFilePlace(location)
  if (!file) return null
  const title = openInEditor(editorTitle(bridge.editor), location)
  return (
    <>
      {/* The Mac shows only files by their path in the chat's folder. */}
      {onPreviewFile && !file.path.startsWith('/') && (
        <button type="button" className="icon-button small" aria-haspopup="dialog" aria-label={previewFile(location)} title={previewFile(location)} onClick={() => onPreviewFile(file)}>
          <Icon name="document" size={14} />
        </button>
      )}
      <button type="button" className="icon-button small" disabled={bridge.busy} aria-label={title} title={title} onClick={() => void bridge.open(chatID, { kind: 'editor', file })}>
        <Icon name="code" size={14} />
      </button>
    </>
  )
}

function ActionDetail({ step, ...target }: TurnTarget & { step: RemoteTurnActionStep }) {
  const detail = useDetailPages(target, 'step', step.id)
  const first = detail.pages[0]
  const output = joinedText(detail.pages)
  return (
    <div className="turn-action-detail">
      {first && (
        <>
          {first.command ? (
            <div className="turn-code">
              <pre tabIndex={0}><code>{first.command}</code></pre>
              <CopyButton text={first.command} label="copyCommand" />
            </div>
          ) : first.title && <p className="turn-action-summary">{first.title}</p>}
          {first.inputSummary && <p className="turn-action-summary">{first.inputSummary}</p>}
          <Outcome value={first} full />
          {first.locations && <ul className="turn-action-locations">{first.locations.map((location) => <li key={location}>{location}<OpenFileButtons chatID={target.chatID} location={location} onPreviewFile={target.onPreviewFile} /></li>)}</ul>}
          {output ? (
            <div className="turn-code">
              <pre className="turn-output" tabIndex={0} aria-label={s('workOutput')}>{output}</pre>
              <CopyButton text={output} label="copyOutput" />
            </div>
          ) : first.command && <p className="turn-details-note">{s('turnNoOutput')}</p>}
        </>
      )}
      <CompletenessNote pages={detail.pages} />
      <PageFooter detail={detail} macOnline={target.macOnline} />
    </div>
  )
}

function ActionRow({ step, number, onToggle, ...target }: TurnTarget & { step: RemoteTurnActionStep; number: number; onToggle?: () => void }) {
  const [open, setOpen] = useState(false)
  const row = (
    <>
      <span className="turn-action-number">{number}</span>
      <span className="turn-action-main">
        <span className={step.command ? 'turn-action-command' : 'turn-action-title'}>{step.command ? `$ ${step.command}` : step.title}</span>
        {step.locations && <span className="turn-action-files">{step.locations.join(', ')}</span>}
      </span>
      {step.badge && <span className="turn-progress-badge">{step.badge}</span>}
      <Outcome value={step} />
      {step.hasDetail && <Icon name="chevronRight" size={12} className={'turn-progress-chevron' + (open ? ' open' : '')} />}
    </>
  )
  return (
    <li>
      {step.hasDetail
        ? <button type="button" className="turn-action-row" aria-expanded={open} onClick={() => { onToggle?.(); setOpen(!open) }}>{row}</button>
        : (
          <div className="turn-action-row">
            {row}
            {step.locations?.map((location) => <OpenFileButtons key={location} chatID={target.chatID} location={location} onPreviewFile={target.onPreviewFile} />)}
          </div>
        )}
      {open && <ActionDetail {...target} step={step} />}
    </li>
  )
}

function Actions({ count, onToggle, ...target }: TurnTarget & { count: number; onToggle?: () => void }) {
  const detail = useDetailPages(target, 'actions')
  const steps = [...new Map(detail.pages.flatMap((page) => page.steps ?? []).map((step) => [step.id, step])).values()]
  // A running turn gets more actions after its last page was loaded.
  const nextOffset = detail.nextOffset ?? (detail.pages.length > 0 && count > steps.length ? steps.length : null)
  return (
    <>
      {steps.length > 0 && (
        <ol className="turn-actions">
          {steps.map((step, index) => <ActionRow key={step.id} {...target} step={step} number={index + 1} onToggle={onToggle} />)}
        </ol>
      )}
      <PageFooter detail={detail} macOnline={target.macOnline} nextOffset={nextOffset} />
    </>
  )
}

function Plan(props: TurnTarget) {
  const detail = useDetailPages(props, 'plan')
  const plan = detail.pages[0]?.plan
  return (
    <>
      {plan && <PlanChecklist plan={plan} />}
      <PageFooter detail={detail} macOnline={props.macOnline} />
    </>
  )
}

type Section = Exclude<RemoteTurnDetailSection, 'step'>

/** What the agent did in one turn besides its messages: thinking, actions and plan, each loaded from the Mac when opened. */
export const TurnDetails = memo(function TurnDetails({ summary, hidePlan = false, onToggle, engine, deviceID, chatID, macOnline, onPreviewFile }: Props) {
  const [open, setOpen] = useState<ReadonlySet<Section>>(new Set())
  const target = { engine, deviceID, chatID, turn: summary.id, macOnline, onPreviewFile }
  const sections: { id: Section; icon: IconName; title: string; body: ReactNode }[] = []
  if (summary.thinking) {
    sections.push({ id: 'thinking', icon: 'sparkle', title: thinkingTitle(summary.thinkingSeconds != null ? formatElapsed(summary.thinkingSeconds) : null), body: <Thinking {...target} /> })
  }
  if (summary.actions) {
    sections.push({ id: 'actions', icon: 'terminal', title: actionsTitle(summary.actions), body: <Actions {...target} count={summary.actions} onToggle={onToggle} /> })
  }
  if (summary.planTotal && !hidePlan) {
    sections.push({ id: 'plan', icon: 'checklist', title: turnPlanTitle(summary.planDone ?? 0, summary.planTotal), body: <Plan {...target} /> })
  }
  if (sections.length === 0) return null
  const toggle = (id: Section) => {
    onToggle?.()
    const next = new Set(open)
    if (!next.delete(id)) next.add(id)
    setOpen(next)
  }
  return (
    <section className="turn-details" data-turn-anchor={'turn:' + summary.id} aria-label={s('turnDetails')}>
      <div className="turn-details-bar">
        {sections.map(({ id, icon, title }) => (
          <button key={id} type="button" className="turn-details-toggle" aria-expanded={open.has(id)} onClick={() => toggle(id)}>
            <Icon name={icon} size={13} />
            {title}
            <Icon name="chevronRight" size={12} className={'turn-progress-chevron' + (open.has(id) ? ' open' : '')} />
          </button>
        ))}
      </div>
      {sections.map(({ id, title, body }) => open.has(id) && <div key={id} className="turn-details-body" role="group" aria-label={title}>{body}</div>)}
    </section>
  )
})
