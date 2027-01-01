// Actions that need a confirmation issued by the Mac. The context is null on the cloud site: there the dialogs only say where the action works.
import { createContext, useContext, useEffect, useRef, useState, useSyncExternalStore, type ReactNode } from 'react'
import { s } from '../i18n/strings'
import { RemoteError } from '../protocol/api'
import {
  DirectActionFailure, type DirectConfirmResponse, type DirectDangerousAction, type DirectExecuteActionResponse, type DirectFolderListResponse,
  type DirectFolderMode, type DirectProjectMeta, type DirectTailscaleTransport,
} from '../protocol/directTransport'
import { Icon } from './Icon'
import { SheetModal } from './SheetModal'

export type DirectActionsClient = Pick<DirectTailscaleTransport, 'listFolders' | 'confirmDangerousAction' | 'executeDangerousAction'>
  & Partial<Pick<DirectTailscaleTransport, 'subscribeMetadata' | 'getProjectMeta'>>

const DirectActionsContext = createContext<DirectActionsClient | null>(null)
export const useDirectActions = (): DirectActionsClient | null => useContext(DirectActionsContext)

export function DirectActionsProvider({ transport, children }: { transport: DirectActionsClient; children: ReactNode }) {
  return <DirectActionsContext.Provider value={transport}>{children}</DirectActionsContext.Provider>
}

const noSubscription = () => () => {}

/** The folders of a project on the Mac; null on the cloud site, which never gets them, and until the Mac sent them. */
export function useDirectProjectMeta(projectId: string): DirectProjectMeta | null {
  const client = useDirectActions()
  return useSyncExternalStore(client?.subscribeMetadata ?? noSubscription, () => client?.getProjectMeta?.(projectId) ?? null)
}

function localizedFallback(errorCode: string | undefined): string {
  switch (errorCode) {
    case 'confirmation_expired': return s('directConfirmExpired')
    case 'confirmation_reused': return s('directConfirmReused')
    case 'stale_confirm_digest': return s('directConfirmStale')
    case 'manual_live_unavailable': return s('directManualLiveUnavailable')
    case 'unpublished_unavailable': return s('directUnpublishedUnavailable')
    case 'direct_only': return s('directOnlyAction')
    default: return s('directActionRefused')
  }
}

const refusalText = (error: DirectActionFailure) => error.serverMessage || localizedFallback(error.errorCode)
const loadErrorText = (error: unknown) => error instanceof DirectActionFailure ? refusalText(error) : s('directUnreachable')

function DirectOnlyNotice({ title, text, onClose }: { title: string; text: string; onClose: () => void }) {
  return (
    <SheetModal title={title} onClose={onClose} footer={<button type="button" className="button" onClick={onClose}>{s('close')}</button>}>
      <p>{text}</p>
    </SheetModal>
  )
}

type ConfirmState =
  | { kind: 'loading' }
  | { kind: 'ready' | 'running'; confirm: DirectConfirmResponse }
  | { kind: 'failed'; confirm?: DirectConfirmResponse; text: string; canRetry: boolean }

/** Shows what the Mac is about to do, in the Mac's words, and does it once after the user agrees. */
export function DirectConfirmDialog({ action, target, title, danger = false, confirmLabel, onBack, onClose, onSuccess }: {
  action: DirectDangerousAction
  target: string
  title: string
  danger?: boolean
  confirmLabel?: string
  /** Returns to the step before the confirmation, in place of Cancel. */
  onBack?: () => void
  onClose: () => void
  onSuccess?: (result: DirectExecuteActionResponse) => void
}) {
  const client = useDirectActions()
  const [state, setState] = useState<ConfirmState>({ kind: 'loading' })
  const [attempt, setAttempt] = useState(0)
  const mounted = useRef(false)
  useEffect(() => {
    mounted.current = true
    return () => { mounted.current = false }
  }, [])

  useEffect(() => {
    if (!client) return
    let current = true
    setState({ kind: 'loading' })
    client.confirmDangerousAction(action, target).then(
      (confirm) => { if (current) setState({ kind: 'ready', confirm }) },
      // Nothing ran yet, so a Mac that did not answer can be asked again.
      (error: unknown) => { if (current) setState({ kind: 'failed', text: loadErrorText(error), canRetry: !(error instanceof DirectActionFailure) }) },
    )
    return () => { current = false }
  }, [client, action, target, attempt])

  if (!client) return <DirectOnlyNotice title={title} text={s('directOnlyAction')} onClose={onClose} />

  const execute = async () => {
    if (state.kind !== 'ready') return
    const { confirm } = state
    setState({ kind: 'running', confirm })
    const fail = (text: string, canRetry = false) => { if (mounted.current) setState({ kind: 'failed', confirm, text, canRetry }) }
    let result: DirectExecuteActionResponse
    try {
      result = await client.executeDangerousAction(confirm.action, confirm.target, confirm.token)
    } catch (error) {
      if (error instanceof DirectActionFailure) fail(refusalText(error), error.errorCode === 'confirmation_expired' || error.errorCode === 'confirmation_reused')
      // Not sent at all, or sent without an answer: only the first is safe to repeat.
      else if (error instanceof RemoteError && error.kind === 'notStored') fail(s('directUnreachable'), true)
      else fail(s('directActionUnknown'))
      return
    }
    if (!result.ok) return fail(result.message || s('directActionRefused'))
    if (!mounted.current) return
    onSuccess?.(result)
    onClose()
  }

  const confirm = state.kind === 'loading' ? undefined : state.confirm
  const running = state.kind === 'running'
  return (
    <SheetModal title={title} onClose={onClose} footer={
      <>
        {/* Closing the dialog does not stop an action that the Mac already has. */}
        <button type="button" className="button" onClick={running || !onBack ? onClose : onBack}>
          {s(running ? 'close' : onBack ? 'back' : state.kind === 'failed' ? 'close' : 'cancel')}
        </button>
        {state.kind === 'failed' ? state.canRetry && (
          <button type="button" className="button primary direct-confirm-button" onClick={() => setAttempt((value) => value + 1)}>{s('directConfirmAgain')}</button>
        ) : (
          <button type="button" className={`button ${danger ? 'danger' : 'primary'} direct-confirm-button`} disabled={state.kind !== 'ready'} onClick={() => void execute()}>
            {confirmLabel ?? s('directConfirm')}
          </button>
        )}
      </>
    }>
      {confirm && (
        <>
          <strong className="direct-confirm-title">{confirm.title}</strong>
          <p className="direct-confirm-effect">{confirm.effect}</p>
          {confirm.details && confirm.details.length > 0 && (
            <ul className="direct-confirm-details">{confirm.details.map((detail, index) => <li key={index}>{detail}</li>)}</ul>
          )}
        </>
      )}
      {(state.kind === 'loading' || running) && <p className="status-line wait" role="status">{s(running ? 'directConfirmRunning' : 'directConfirmLoading')}</p>}
      {state.kind === 'failed' && <div className="direct-confirm-error" role="alert">{state.text}</div>}
    </SheetModal>
  )
}

/** Picks a folder on the Mac, then confirms it as a project. */
export function AddProjectDialog({ onClose, onAdded }: { onClose: () => void; onAdded?: (projectId?: string) => void }) {
  return <FolderPickerDialog mode="project" action="add_project" targetOf={(path) => path} title={s('addProject')} selectLabel={s('folderAdd')} confirmLabel={s('addProject')}
    directOnlyText={s('directOnlyAddProject')} onClose={onClose} onSuccess={(result) => onAdded?.(result.projectId)} />
}

/** Picks a folder on the Mac, then confirms `action` with it. */
export function FolderPickerDialog({ mode, action, targetOf, title, selectLabel, confirmLabel, directOnlyText, options, onClose, onSuccess }: {
  mode: DirectFolderMode
  action: DirectDangerousAction
  targetOf: (path: string) => string
  title: string
  selectLabel: string
  confirmLabel?: string
  directOnlyText?: string
  /** Choices that go with the folder. */
  options?: ReactNode
  onClose: () => void
  onSuccess?: (result: DirectExecuteActionResponse) => void
}) {
  const client = useDirectActions()
  /** A new object loads again, also for the same folder. Without a path the Mac lists its home folder. */
  const [request, setRequest] = useState<{ path?: string }>({})
  const [listing, setListing] = useState<DirectFolderListResponse | null>(null)
  const [loading, setLoading] = useState(true)
  const [error, setError] = useState<string | null>(null)
  const [chosen, setChosen] = useState<string | null>(null)
  const list = useRef<HTMLDivElement>(null)

  useEffect(() => {
    if (!client) return
    let current = true
    setLoading(true)
    setError(null)
    client.listFolders(request.path, mode).then(
      (value) => {
        if (!current) return
        setListing(value)
        setLoading(false)
      },
      (failure: unknown) => {
        if (!current) return
        setError(loadErrorText(failure))
        setLoading(false)
      },
    )
    return () => { current = false }
  }, [client, mode, request])
  useEffect(() => {
    if (!list.current) return
    list.current.scrollTop = 0
    // The pressed row is gone; without this the keyboard would leave the dialog.
    if (document.activeElement === document.body) list.current.focus()
  }, [listing])

  if (!client) return <DirectOnlyNotice title={title} text={directOnlyText ?? s('directOnlyAction')} onClose={onClose} />
  if (chosen !== null) {
    return <DirectConfirmDialog action={action} target={targetOf(chosen)} title={title} confirmLabel={confirmLabel}
      onBack={() => setChosen(null)} onClose={onClose} onSuccess={onSuccess} />
  }

  const parent = listing?.parentPath
  return (
    <SheetModal title={title} onClose={onClose} footer={
      <>
        <button type="button" className="button" onClick={onClose}>{s('cancel')}</button>
        <button type="button" className="button primary" disabled={loading || !listing?.canSelectCurrent} onClick={() => { if (listing) setChosen(listing.path) }}>{selectLabel}</button>
      </>
    }>
      {listing && (
        <>
          <div className="folder-picker-nav">
            <button type="button" className="button small" disabled={!parent} onClick={() => { if (parent) setRequest({ path: parent }) }}>{s('folderUp')}</button>
            <button type="button" className="button small" disabled={listing.path === listing.homePath} onClick={() => setRequest({ path: listing.homePath })}>{s('folderHome')}</button>
          </div>
          <div className="folder-picker-path">{listing.path}</div>
          <div ref={list} className="folder-picker-list" role="group" aria-label={s('folderList')} aria-busy={loading || undefined} tabIndex={-1}>
            {listing.entries.map((entry) => (
              <button type="button" key={entry.name} className="folder-picker-row" onClick={() => setRequest({ path: entry.path })}>
                <Icon name="folder" />
                <span className="ellipsis" title={entry.name}>{entry.name}</span>
                {entry.isAlreadyProject && <span className="tag">{s('folderIsProject')}</span>}
              </button>
            ))}
            {listing.entries.length === 0 && <p className="folder-picker-note">{s('folderEmpty')}</p>}
          </div>
          {options}
          {!listing.canSelectCurrent && listing.currentRefusalReason && <p className="status-line wait" role="status">{listing.currentRefusalReason}</p>}
        </>
      )}
      {!listing && loading && <p className="status-line wait" role="status">{s('loading')}</p>}
      {error && <div className="direct-confirm-error" role="alert">{error}</div>}
      {!listing && error && <button type="button" className="button" onClick={() => setRequest({ ...request })}>{s('retryQueue')}</button>}
    </SheetModal>
  )
}
