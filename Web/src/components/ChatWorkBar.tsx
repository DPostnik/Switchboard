import { useCallback, useEffect, useMemo, useState } from 'react'
import { t } from '../i18n'
import { s } from '../i18n/strings'
import type { RemoteBackgroundTask, RemoteChat, RemoteDevice, RemoteSubagent, RemoteWorkDetail } from '../protocol/types'
import type { EngineState } from '../sync/engine'
import { uiActions, UIElementID } from '../telemetry/uiActions'
import type { EngineLike } from './engineLike'
import { formatClockTime, formatFullDateTime } from './format'
import { Icon } from './Icon'
import { SheetModal } from './SheetModal'
import { mobileSheetQuery } from './ComposerMenus'
import { useMediaQuery } from './useMediaQuery'
import { useNow } from './useNow'

interface Props {
  engine: EngineLike
  state: EngineState
  device: RemoteDevice
  chat: RemoteChat
}

type Selection = { target: 'subagent'; id: string } | { target: 'task'; id: string }

function waitingParentIDs(tasks: readonly RemoteBackgroundTask[]): Set<string> {
  const ids = new Set<string>()
  for (const task of tasks) {
    if (task.status === 'running' && task.parentID) ids.add(task.parentID)
  }
  return ids
}

export function formatWorkDuration(startedAt: string, endedAt: string | null | undefined, now: number): string {
  const start = Date.parse(startedAt)
  if (!Number.isFinite(start)) return ''
  const end = endedAt ? Date.parse(endedAt) : now
  if (!Number.isFinite(end)) return ''
  const seconds = Math.max(0, Math.floor((end - start) / 1000))
  const hours = Math.floor(seconds / 3600)
  const minutes = Math.floor((seconds % 3600) / 60)
  const secs = seconds % 60
  const pad = (value: number) => String(value).padStart(2, '0')
  return hours > 0 ? `${hours}:${pad(minutes)}:${pad(secs)}` : `${minutes}:${pad(secs)}`
}

export function workSummary(agents: readonly RemoteSubagent[], tasks: readonly RemoteBackgroundTask[]): string {
  const groups: string[] = []
  if (agents.length > 0) {
    const waiting = waitingParentIDs(tasks)
    const running = agents.filter((agent) => agent.status === 'running').length
    const silent = agents.filter((agent) => agent.status === 'running' && agent.stalled === true).length
    const waits = agents.filter((agent) => agent.status !== 'running' && waiting.has(agent.id)).length
    const done = agents.filter((agent) => agent.status === 'completed' && !waiting.has(agent.id)).length
    const failed = agents.length - running - waits - done
    const parts = [s('workSubagents') + ':']
    if (running > 0) parts.push(t(`работают ${running}`, `${running} running`))
    if (silent > 0) parts.push(t(`без ответа ${silent}`, `${silent} not responding`))
    if (waits > 0) parts.push(t(`ждут фоновые задачи ${waits}`, `${waits} waiting for background tasks`))
    if (done > 0) parts.push(t(`готово ${done}`, `${done} done`))
    if (failed > 0) parts.push(t(`прервано ${failed}`, `${failed} stopped`))
    groups.push(parts.join(' '))
  }
  if (tasks.length > 0) {
    const running = tasks.filter((task) => task.status === 'running').length
    const done = tasks.filter((task) => task.status === 'completed').length
    const failed = tasks.length - running - done
    const parts = [s('workBackgroundTasks') + ':']
    if (running > 0) parts.push(t(`работают ${running}`, `${running} running`))
    if (done > 0) parts.push(t(`готово ${done}`, `${done} done`))
    if (failed > 0) parts.push(t(`прервано ${failed}`, `${failed} stopped`))
    groups.push(parts.join(' '))
  }
  return groups.join(' · ')
}

function statusTitle(status: string, waiting = false, stalled = false): string {
  if (stalled && status === 'running') return s('workNotResponding')
  if (waiting && status !== 'running') return s('waitingForBackground')
  switch (status) {
    case 'running': return s('workStatusRunning')
    case 'completed': return s('workStatusDone')
    case 'failed': return s('workStatusFailed')
    case 'stopped': return s('workStatusStopped')
    default: return status
  }
}

function taskKindTitle(kind: string): string {
  switch (kind) {
    case 'shell': return s('workKindShell')
    case 'monitor': return s('workKindMonitor')
    case 'workflow': return s('workKindWorkflow')
    case 'mcp': return s('workKindMCP')
    default: return s('workKindOther')
  }
}

function formatBytes(bytes: number): string {
  if (bytes < 1024) return `${bytes} B`
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`
}

function StatusMark({ status, stalled = false, waiting = false, isTask = false }: { status: string; stalled?: boolean; waiting?: boolean; isTask?: boolean }) {
  if (waiting && status !== 'running') return <Icon name="hourglass" size={13} className="work-mark muted" />
  if (status === 'running' && stalled) return <Icon name="warning" size={13} className="work-mark attention" />
  if (status === 'running' && isTask) return <Icon name="terminal" size={13} className="work-mark task" />
  if (status === 'running') return <span className="pulse-dot work-dot" aria-hidden="true" />
  if (status === 'completed') return <Icon name="check" size={13} className="work-mark good" />
  if (status === 'failed') return <Icon name="warning" size={13} className="work-mark bad" />
  return <Icon name="stop" size={12} className="work-mark muted" />
}

/** Compact strip above the composer mirroring macOS `SubagentsBar`, with an on-demand inspector sheet. */
export function ChatWorkBar({ engine, state, device, chat }: Props) {
  const [open, setOpen] = useState(false)
  const agents = chat.subagents ?? []
  const tasks = chat.backgroundTasks ?? []
  if (agents.length === 0 && tasks.length === 0) return null

  const summary = workSummary(agents, tasks)
  const hasRunningAgents = agents.some((agent) => agent.status === 'running')
  const hasRunningTasks = tasks.some((task) => task.status === 'running')
  const hasRunning = hasRunningAgents || hasRunningTasks
  const hasStalled = agents.some((agent) => agent.status === 'running' && agent.stalled === true)
    || tasks.some((task) => task.status === 'running' && task.stalled === true)
  const hasFailed = agents.some((agent) => agent.status === 'failed') || tasks.some((task) => task.status === 'failed')
  const chatReady = !chat.running && !hasRunningAgents && hasRunningTasks

  const openSheet = () => {
    uiActions.record({ element: UIElementID.chatWorkPanelOpen, action: 'open', category: 'chat', project: chat.project, chat: chat.id })
    setOpen(true)
  }
  const closeSheet = () => {
    uiActions.record({ element: UIElementID.chatWorkPanelClose, action: 'close', category: 'chat', project: chat.project, chat: chat.id })
    setOpen(false)
  }

  return (
    <>
      <div className={'work-bar' + (hasRunning ? ' active' : '') + (hasStalled ? ' stalled' : '')} role="region" aria-label={summary}>
        <button type="button" className="work-bar-main" onClick={openSheet} aria-haspopup="dialog">
          <span className="work-bar-icon" aria-hidden="true">
            {hasStalled ? (
              <Icon name="warning" size={14} className="work-mark attention" />
            ) : hasRunningAgents ? (
              <span className="pulse-dot work-dot" />
            ) : hasRunningTasks ? (
              <Icon name="terminal" size={14} className="work-mark task" />
            ) : (
              <Icon name={agents.length === 0 ? 'terminal' : 'person'} size={14} className={'work-mark ' + (hasFailed ? 'bad' : 'muted')} />
            )}
          </span>
          <span className="work-bar-summary ellipsis">{summary}</span>
        </button>
        {chatReady && (
          <span className="work-ready-pill" title={s('workChatReadyHint')}>
            <span className="work-ready-dot" aria-hidden="true" />
            <span>{s('workChatReady')}</span>
          </span>
        )}
        <button type="button" className="work-bar-show" onClick={openSheet} aria-haspopup="dialog">
          <span>{s('workShow')}</span>
          <Icon name="chevronRight" size={12} />
        </button>
      </div>
      {open && (
        <ChatWorkSheet
          engine={engine}
          state={state}
          device={device}
          chat={chat}
          agents={agents}
          tasks={tasks}
          onClose={closeSheet}
        />
      )}
    </>
  )
}

function ChatWorkSheet({
  engine,
  state,
  device,
  chat,
  agents,
  tasks,
  onClose,
}: Props & { agents: readonly RemoteSubagent[]; tasks: readonly RemoteBackgroundTask[]; onClose: () => void }) {
  const phone = useMediaQuery(mobileSheetQuery)
  const macOnline = state.macs.has(device.id.toLowerCase())
  const waiting = useMemo(() => waitingParentIDs(tasks), [tasks])
  const hasRunning = agents.some((a) => a.status === 'running') || tasks.some((item) => item.status === 'running')
  const now = useNow(1000, hasRunning)

  const defaultSelection = useMemo<Selection | null>(() => {
    const runningAgent = agents.find((a) => a.status === 'running')
    if (runningAgent) return { target: 'subagent', id: runningAgent.id }
    const runningTask = tasks.find((item) => item.status === 'running')
    if (runningTask) return { target: 'task', id: runningTask.id }
    if (agents[0]) return { target: 'subagent', id: agents[0].id }
    if (tasks[0]) return { target: 'task', id: tasks[0].id }
    return null
  }, [agents, tasks])

  const [selection, setSelection] = useState<Selection | null>(() => (phone && agents.length + tasks.length > 1 ? null : defaultSelection))

  const activeSelection = useMemo<Selection | null>(() => {
    if (selection) {
      const exists = selection.target === 'subagent'
        ? agents.some((a) => a.id === selection.id)
        : tasks.some((item) => item.id === selection.id)
      if (exists) return selection
    }
    return phone && agents.length + tasks.length > 1 ? null : defaultSelection
  }, [selection, agents, tasks, phone, defaultSelection])

  const selectedAgent = activeSelection?.target === 'subagent'
    ? agents.find((a) => a.id === activeSelection.id) ?? null
    : null
  const selectedTask = activeSelection?.target === 'task'
    ? tasks.find((item) => item.id === activeSelection.id) ?? null
    : null

  const detailKey = activeSelection ? `${activeSelection.target}:${activeSelection.id}` : null
  const [details, setDetails] = useState<Record<string, RemoteWorkDetail>>({})
  const [loadingKey, setLoadingKey] = useState<string | null>(null)
  const [errors, setErrors] = useState<Record<string, string>>({})

  const loadDetail = useCallback(async (target: 'subagent' | 'task', id: string) => {
    if (!engine.fetchWorkDetail) return
    const key = `${target}:${id}`
    setLoadingKey(key)
    setErrors((prev) => {
      if (!(key in prev)) return prev
      const next = { ...prev }
      delete next[key]
      return next
    })
    try {
      const result = await engine.fetchWorkDetail(device.id, chat.id, target, id)
      setDetails((prev) => ({ ...prev, [key]: result }))
    } catch (error) {
      const message = error instanceof Error ? error.message : 'failed'
      setErrors((prev) => ({ ...prev, [key]: message }))
    } finally {
      setLoadingKey((current) => (current === key ? null : current))
    }
  }, [engine, device.id, chat.id])

  const selectedStatus = selectedAgent?.status ?? selectedTask?.status ?? null
  const selectedHasOutput = selectedTask?.hasOutput === true
  const selectedToolUses = selectedAgent?.toolUses ?? null

  // Fetch on-demand detail when selection opens or Mac comes online or status/toolUses changes.
  useEffect(() => {
    if (!activeSelection || !macOnline || !engine.fetchWorkDetail) return
    void loadDetail(activeSelection.target, activeSelection.id)
  }, [activeSelection?.target, activeSelection?.id, macOnline, selectedStatus, selectedToolUses, loadDetail, engine.fetchWorkDetail])

  // Poll running background task output every 3s while inspected and Mac is online.
  useEffect(() => {
    if (!selectedTask || selectedTask.status !== 'running' || !selectedHasOutput || !macOnline || !engine.fetchWorkDetail) return
    const timer = window.setInterval(() => {
      void loadDetail('task', selectedTask.id)
    }, 3000)
    return () => window.clearInterval(timer)
  }, [selectedTask?.id, selectedTask?.status, selectedHasOutput, macOnline, loadDetail, engine.fetchWorkDetail])

  const listPane = (
    <div className="work-list" role="listbox" aria-label={s('workPanelTitle')}>
      {agents.length > 0 && (
        <div className="work-section">
          <div className="work-section-head">
            <span>{s('workSubagents')}</span>
            <span className="work-count">{agents.length}</span>
          </div>
          {agents.map((agent) => {
            const isSelected = activeSelection?.target === 'subagent' && activeSelection.id === agent.id
            const isWaiting = waiting.has(agent.id)
            const elapsed = formatWorkDuration(agent.startedAt, agent.endedAt, now)
            return (
              <button
                key={agent.id}
                type="button"
                role="option"
                aria-selected={isSelected}
                className={'work-item' + (isSelected ? ' selected' : '')}
                onClick={() => {
                  uiActions.record({ element: UIElementID.chatWorkPanelSelect, action: 'click', category: 'chat', project: chat.project, chat: chat.id, target: 'subagent' })
                  setSelection({ target: 'subagent', id: agent.id })
                }}
              >
                <span className="work-item-mark">
                  <StatusMark status={agent.status} stalled={agent.stalled === true} waiting={isWaiting} />
                </span>
                <span className="work-item-body">
                  <span className="work-item-title">{agent.title}</span>
                  <span className={'work-item-sub' + (agent.stalled && agent.status === 'running' ? ' attention' : '')}>
                    {agent.stalled && agent.status === 'running'
                      ? s('workNotResponding')
                      : agent.activity || statusTitle(agent.status, isWaiting)}
                  </span>
                  <span className="work-item-meta">
                    {agent.type && <span className="work-chip">{agent.type}</span>}
                    {elapsed && <span className="work-elapsed">{elapsed}</span>}
                    {typeof agent.toolUses === 'number' && (
                      <span>{t(`${agent.toolUses} инстр.`, `${agent.toolUses} tools`)}</span>
                    )}
                  </span>
                </span>
              </button>
            )
          })}
        </div>
      )}
      {tasks.length > 0 && (
        <div className="work-section">
          <div className="work-section-head">
            <span>{s('workBackgroundTasks')}</span>
            <span className="work-count">{tasks.length}</span>
          </div>
          {tasks.map((task) => {
            const isSelected = activeSelection?.target === 'task' && activeSelection.id === task.id
            const elapsed = formatWorkDuration(task.startedAt, task.endedAt, now)
            return (
              <button
                key={task.id}
                type="button"
                role="option"
                aria-selected={isSelected}
                className={'work-item' + (isSelected ? ' selected' : '')}
                onClick={() => {
                  uiActions.record({ element: UIElementID.chatWorkPanelSelect, action: 'click', category: 'chat', project: chat.project, chat: chat.id, target: 'task' })
                  setSelection({ target: 'task', id: task.id })
                }}
              >
                <span className="work-item-mark">
                  <StatusMark status={task.status} stalled={task.stalled === true} isTask />
                </span>
                <span className="work-item-body">
                  <span className="work-item-title">{task.title}</span>
                  <span className={'work-item-sub' + (task.command && task.command !== task.title ? ' mono' : '')}>
                    {task.command && task.command !== task.title
                      ? task.command
                      : task.activity || statusTitle(task.status, false, task.stalled === true)}
                  </span>
                  <span className="work-item-meta">
                    {elapsed && <span className="work-elapsed">{elapsed}</span>}
                  </span>
                </span>
              </button>
            )
          })}
        </div>
      )}
    </div>
  )

  const currentDetail = detailKey ? details[detailKey] : undefined
  const currentError = detailKey ? errors[detailKey] : undefined
  const isLoading = detailKey !== null && loadingKey === detailKey && !currentDetail

  const detailPane = (
    <div className="work-detail">
      {phone && agents.length + tasks.length > 1 && activeSelection && (
        <button type="button" className="button text work-back" onClick={() => setSelection(null)}>
          ← {s('workBackToList')}
        </button>
      )}
      {selectedAgent ? (
        <SubagentDetailPane
          agent={selectedAgent}
          waitingTasks={tasks.filter((item) => item.parentID === selectedAgent.id && item.status === 'running')}
          now={now}
          macOnline={macOnline}
          detail={currentDetail}
          loading={isLoading}
          error={currentError}
          onRetry={() => { void loadDetail('subagent', selectedAgent.id) }}
        />
      ) : selectedTask ? (
        <BackgroundTaskDetailPane
          task={selectedTask}
          parentTitle={selectedTask.parentID ? agents.find((a) => a.id === selectedTask.parentID)?.title : undefined}
          now={now}
          macOnline={macOnline}
          detail={currentDetail}
          loading={isLoading}
          error={currentError}
          onRetry={() => { void loadDetail('task', selectedTask.id) }}
        />
      ) : (
        <div className="work-empty">{s('workSelectItem')}</div>
      )}
    </div>
  )

  return (
    <SheetModal title={s('workPanelTitle')} className="work-sheet" onClose={onClose}>
      <div className={'work-panel' + (phone ? ' phone' : '')}>
        {phone ? (activeSelection ? detailPane : listPane) : (
          <>
            {listPane}
            {detailPane}
          </>
        )}
      </div>
    </SheetModal>
  )
}

function SubagentDetailPane({
  agent,
  waitingTasks,
  now,
  macOnline,
  detail,
  loading,
  error,
  onRetry,
}: {
  agent: RemoteSubagent
  waitingTasks: readonly RemoteBackgroundTask[]
  now: number
  macOnline: boolean
  detail?: RemoteWorkDetail
  loading: boolean
  error?: string
  onRetry: () => void
}) {
  const [promptOpen, setPromptOpen] = useState(false)
  const [copied, setCopied] = useState(false)
  const isWaiting = agent.status !== 'running' && waitingTasks.length > 0
  const elapsed = formatWorkDuration(agent.startedAt, agent.endedAt, now)
  const startedClock = formatClockTime(agent.startedAt, now)
  const endedClock = agent.endedAt ? formatClockTime(agent.endedAt, now) : null
  const timeRange = startedClock ? (endedClock && endedClock !== startedClock ? `${startedClock}–${endedClock}` : startedClock) : null
  const liveLine = agent.status === 'running'
    ? (agent.pendingTools && agent.pendingTools.length > 0
      ? t(`Выполняется: ${agent.pendingTools.join(', ')}`, `Running: ${agent.pendingTools.join(', ')}`)
      : agent.activity || null)
    : null

  const copyReport = () => {
    if (!detail?.report) return
    void navigator.clipboard?.writeText(detail.report).then(() => {
      setCopied(true)
      window.setTimeout(() => setCopied(false), 1500)
    }).catch(() => {})
  }

  return (
    <div className="work-detail-content">
      <div className="work-detail-head">
        <h3 className="work-detail-title">{agent.title}</h3>
        <span className={'work-status-pill ' + (agent.stalled && agent.status === 'running' ? 'attention' : agent.status)}>
          <StatusMark status={agent.status} stalled={agent.stalled === true} waiting={isWaiting} />
          <span>{statusTitle(agent.status, isWaiting, agent.stalled === true)}</span>
        </span>
      </div>
      <div className="work-detail-meta">
        {agent.type && <span className="work-chip">{agent.type}</span>}
        {timeRange && <time className="work-time" dateTime={agent.startedAt} title={formatFullDateTime(agent.startedAt) ?? undefined}>{timeRange}</time>}
        {elapsed && <span className="work-elapsed">{elapsed}</span>}
        {typeof agent.toolUses === 'number' && <span>{t(`инструментов: ${agent.toolUses}`, `tools: ${agent.toolUses}`)}</span>}
        {typeof agent.tokens === 'number' && <span>{t(`токенов: ${agent.tokens.toLocaleString()}`, `tokens: ${agent.tokens.toLocaleString()}`)}</span>}
        {agent.background && <span>{s('workBackground')}</span>}
      </div>

      {agent.stalled && agent.status === 'running' && (
        <div className="work-banner attention">{s('workStalledBanner')}</div>
      )}
      {!agent.stalled && liveLine && (
        <div className="work-live-line" role="status">
          <span className="pulse-dot work-dot" aria-hidden="true" />
          <span className="ellipsis">{liveLine}</span>
        </div>
      )}
      {isWaiting && (
        <div className="work-banner">
          {t(
            `Ждёт свои фоновые задачи (${waitingTasks.length}) и продолжит работу, когда они закончатся.`,
            `Waits for its background tasks (${waitingTasks.length}) and resumes when they finish.`,
          )}
        </div>
      )}

      {!macOnline && !detail && (
        <div className="work-banner">{s('workOfflineDetail')}</div>
      )}
      {loading && (
        <div className="work-loading" role="status">
          <span className="pulse-dot work-dot" aria-hidden="true" />
          <span>{s('workLoadingDetail')}</span>
        </div>
      )}
      {error && !loading && !detail && macOnline && (
        <div className="work-banner">
          <span>{s('workDetailError')}</span>
          <button type="button" className="button" onClick={onRetry}>{s('workRetry')}</button>
        </div>
      )}

      {detail?.prompt && (
        <div className="work-prompt-card">
          <button type="button" className="work-prompt-toggle" aria-expanded={promptOpen} onClick={() => setPromptOpen((v) => !v)}>
            <Icon name="chevronRight" size={12} className={'turn-progress-chevron' + (promptOpen ? ' open' : '')} />
            <strong>{s('workTaskPrompt')}</strong>
            {!promptOpen && <span className="ellipsis work-prompt-preview">{detail.prompt}</span>}
          </button>
          {promptOpen && <pre className="work-prompt-body">{detail.prompt}</pre>}
        </div>
      )}

      {detail && (
        <div className="work-steps-wrap">
          {typeof detail.droppedSteps === 'number' && detail.droppedSteps > 0 && (
            <div className="work-note">{t(`Ранние шаги скрыты: ${detail.droppedSteps}`, `Earlier steps hidden: ${detail.droppedSteps}`)}</div>
          )}
          {detail.truncated && (
            <div className="work-note">{s('workDetailTruncated')}</div>
          )}
          {detail.steps && detail.steps.length > 0 ? (
            <ul className="work-steps">
              {detail.steps.map((step) => (
                <li key={step.id} className={'work-step ' + step.kind + (step.isError ? ' error' : '')}>
                  {step.kind === 'tool' ? (
                    <>
                      <div className="work-step-head">
                        <StatusMark status={step.status === 'running' ? 'running' : step.status === 'failed' ? 'failed' : 'completed'} />
                        <span className="work-step-title">{step.title || step.text}</span>
                      </div>
                      {step.command && step.command !== step.title && <code className="work-step-cmd">{step.command}</code>}
                      {step.resultText && <pre className="work-step-result">{step.resultText}</pre>}
                    </>
                  ) : (
                    <div className="work-step-text">{step.text}</div>
                  )}
                </li>
              ))}
            </ul>
          ) : !detail.report && (
            <div className="work-empty">
              {detail.notFound ? s('workNotFoundOnMac') : agent.status === 'running' ? s('workSubagentStarting') : s('workNoSteps')}
            </div>
          )}
          {detail.report && (
            <div className="work-report-card">
              <div className="work-report-head">
                <strong>{s('workFinalReport')}</strong>
                <button type="button" className="button text" onClick={copyReport}>
                  {copied ? s('copied') : s('copyMessage')}
                </button>
              </div>
              <pre className="work-report-body">{detail.report}</pre>
            </div>
          )}
        </div>
      )}
    </div>
  )
}

function BackgroundTaskDetailPane({
  task,
  parentTitle,
  now,
  macOnline,
  detail,
  loading,
  error,
  onRetry,
}: {
  task: RemoteBackgroundTask
  parentTitle?: string
  now: number
  macOnline: boolean
  detail?: RemoteWorkDetail
  loading: boolean
  error?: string
  onRetry: () => void
}) {
  const elapsed = formatWorkDuration(task.startedAt, task.endedAt, now)
  const startedClock = formatClockTime(task.startedAt, now)
  const endedClock = task.endedAt ? formatClockTime(task.endedAt, now) : null
  const timeRange = startedClock ? (endedClock && endedClock !== startedClock ? `${startedClock}–${endedClock}` : startedClock) : null
  const command = detail?.command || task.command

  return (
    <div className="work-detail-content">
      <div className="work-detail-head">
        <h3 className="work-detail-title">{task.title}</h3>
        <span className={'work-status-pill ' + (task.stalled && task.status === 'running' ? 'attention' : task.status)}>
          <StatusMark status={task.status} stalled={task.stalled === true} isTask />
          <span>{statusTitle(task.status, false, task.stalled === true)}</span>
        </span>
      </div>
      <div className="work-detail-meta">
        <span>{taskKindTitle(task.kind)}</span>
        {timeRange && <time className="work-time" dateTime={task.startedAt} title={formatFullDateTime(task.startedAt) ?? undefined}>{timeRange}</time>}
        {elapsed && <span className="work-elapsed">{elapsed}</span>}
        {parentTitle && <span>{t(`запустил подагент «${parentTitle}»`, `started by sub-agent "${parentTitle}"`)}</span>}
      </div>

      {command && <pre className="work-command-box">{command}</pre>}
      {task.activity && (
        <div className="work-live-line">
          <span className="ellipsis">{task.activity}</span>
        </div>
      )}
      {detail?.report && task.status !== 'running' && (
        <div className="work-report-card">
          <pre className="work-report-body">{detail.report}</pre>
        </div>
      )}

      {task.hasOutput ? (
        <div className="work-output-section">
          <div className="work-output-head">
            <strong>{s('workOutput')}</strong>
            {detail?.outputTruncated && typeof detail.outputTotalBytes === 'number' && (
              <span className="work-note">{t(`последняя часть из ${formatBytes(detail.outputTotalBytes)}`, `tail of ${formatBytes(detail.outputTotalBytes)}`)}</span>
            )}
            {task.status === 'running' && macOnline && <span className="work-updating">{s('workUpdating')}</span>}
          </div>
          {!macOnline && !detail && <div className="work-banner">{s('workOfflineOutput')}</div>}
          {loading && (
            <div className="work-loading" role="status">
              <span className="pulse-dot work-dot" aria-hidden="true" />
              <span>{s('workLoadingOutput')}</span>
            </div>
          )}
          {error && !loading && !detail && macOnline && (
            <div className="work-banner">
              <span>{s('workDetailError')}</span>
              <button type="button" className="button" onClick={onRetry}>{s('workRetry')}</button>
            </div>
          )}
          {detail?.outputError && <div className="work-note">{detail.outputError}</div>}
          {detail && detail.output !== undefined && detail.output !== null && (
            <pre className="work-output-box">{detail.output || s('workOutputEmpty')}</pre>
          )}
        </div>
      ) : (
        <div className="work-note">{s('workOutputUnavailable')}</div>
      )}
    </div>
  )
}
