import { useEffect, useId, useRef, useState } from 'react'
import {
  bridgeLinkTo, bridgeNeedsLink, devServerFallback, devServerOfChat, devServersMore, editorNotFound, openInEditor, s, type StringKey,
} from '../i18n/strings'
import { localhostURL } from '../protocol/localhostLinks'
import { bridgeInstallCommand, bridgeWakeURL, editorTitle, sshForwardCommand } from '../protocol/remoteEditors'
import type { RemoteChat } from '../protocol/types'
import { isForwarded, useDirectBridge, type BridgeNotice, type DirectBridge } from './DirectBridgeContext'
import { Icon } from './Icon'
import { SheetModal } from './SheetModal'

const maxPills = 3

interface ServerItem {
  key: string
  name: string
  port: number
  /** Title of the other chat that started it. */
  owner: string | null
}

function serverItems({ servers }: DirectBridge, chat: string, chats: readonly RemoteChat[]): ServerItem[] {
  const isOwn = (id: string) => id.toLowerCase() === chat.toLowerCase()
  return [...servers.filter((server) => isOwn(server.chatId)), ...servers.filter((server) => !isOwn(server.chatId))].flatMap((server) => {
    const title = chats.find((value) => value.id.toLowerCase() === server.chatId.toLowerCase())?.title
    return server.ports.map(({ port }) => ({
      key: `${server.pid}:${port}`, name: server.name, port, owner: isOwn(server.chatId) ? null : title || s('newChat'),
    }))
  })
}

/** Direct mode: the dev servers of the Mac, each one click away in the browser of the MacBook, and what keeps the bridge from serving them. */
export function DevServersStrip({ chatID, chats = [] }: { chatID: string; chats?: readonly RemoteChat[] }) {
  const bridge = useDirectBridge()
  return bridge && <Strip bridge={bridge} chatID={chatID} chats={chats} />
}

function Strip({ bridge, chatID, chats }: { bridge: DirectBridge; chatID: string; chats: readonly RemoteChat[] }) {
  const [moreOpen, setMoreOpen] = useState(false)
  const [setupOpen, setSetupOpen] = useState(false)
  const more = useRef<HTMLDivElement>(null)
  const popover = useId()
  const items = serverItems(bridge, chatID, chats)
  const rest = items.slice(maxPills)
  const online = bridge.bridgeState === 'bridge_online'
  const notice = bridge.notice?.chat === chatID ? bridge.notice : null
  const hasRest = rest.length > 0

  useEffect(() => { if (!hasRest) setMoreOpen(false) }, [hasRest])
  useEffect(() => {
    if (!moreOpen) return
    const onPointer = (event: PointerEvent) => { if (!more.current?.contains(event.target as Node)) setMoreOpen(false) }
    const onKey = (event: KeyboardEvent) => {
      if (event.key !== 'Escape') return
      setMoreOpen(false)
      more.current?.querySelector('button')?.focus()
    }
    window.addEventListener('pointerdown', onPointer)
    window.addEventListener('keydown', onKey)
    return () => {
      window.removeEventListener('pointerdown', onPointer)
      window.removeEventListener('keydown', onKey)
    }
  }, [moreOpen])

  if (online && items.length === 0 && !notice) return null
  const pill = (item: ServerItem) => <ServerPill key={item.key} bridge={bridge} chatID={chatID} item={item} />
  return (
    <section className="dev-servers" aria-label={s('devServers')}>
      {(!online || items.length > 0) && (
        <div className="dev-servers-row">
          {items.slice(0, maxPills).map(pill)}
          {hasRest && (
            <div className="dev-servers-more" ref={more}>
              <button type="button" className="dev-server" aria-expanded={moreOpen} aria-controls={popover} aria-label={devServersMore(rest.length)}
                title={devServersMore(rest.length)} onClick={() => setMoreOpen(!moreOpen)}>+{rest.length}</button>
              {moreOpen && <div id={popover} className="dev-servers-popover" role="group" aria-label={s('devServers')}>{rest.map(pill)}</div>}
            </div>
          )}
          {!online && <BridgeProblem bridge={bridge} chatID={chatID} onSetup={() => setSetupOpen(true)} />}
        </div>
      )}
      {notice && <Notice bridge={bridge} notice={notice} />}
      {setupOpen && <BridgeSetup bridge={bridge} onClose={() => setSetupOpen(false)} />}
    </section>
  )
}

function ServerPill({ bridge, chatID, item: { name, port, owner } }: { bridge: DirectBridge; chatID: string; item: ServerItem }) {
  const mapping = bridge.mappings.get(port)
  const from = owner === null ? null : devServerOfChat(owner)
  const title = (text: string | null) => [text, from].filter(Boolean).join('\n') || undefined
  const className = 'dev-server' + (owner === null ? '' : ' of-other-chat')
  const url = { protocol: 'http:', port, path: '/' } as const
  if (isForwarded(mapping)) {
    const isFallback = mapping.status === 'fallback'
    const reason = isFallback ? devServerFallback(mapping) : null
    return (
      <a className={className} href={localhostURL(url, mapping.localPort)} target="_blank" rel="noopener noreferrer nofollow" title={title(reason ?? s('devServerOpen'))}
        // A touch screen shows no tooltip, so the reason also appears when the page opens.
        onClick={() => { if (isFallback) bridge.notify({ chat: chatID, status: 'fallback', mapping }) }}>
        {isFallback && <span className="dot attention" aria-hidden="true" />}
        <span className="dev-server-name">{name}</span>
        <span className="dev-server-port">:{port}{isFallback && ` → :${mapping.localPort}`}</span>
      </a>
    )
  }
  if (!bridge.linked) {
    return <span className={className + ' unavailable'} title={title(null)}><span className="dev-server-name">{name}</span><span className="dev-server-port">:{port}</span></span>
  }
  const queued = mapping?.status === 'cap_queued', failed = mapping?.status === 'error'
  return (
    <button type="button" className={className} disabled={bridge.busy} title={title(s(queued ? 'devServerQueuedHint' : failed ? 'devServerErrorHint' : 'devServerOpen'))}
      onClick={() => void bridge.open(chatID, { kind: 'preview', url })}>
      {failed && <span className="dot bad" aria-hidden="true" />}
      <span className="dev-server-name">{name}</span>
      <span className="dev-server-port">:{port}</span>
      {queued && <span className="dev-server-tag">{s('devServerQueued')}</span>}
    </button>
  )
}

function BridgeProblem({ bridge, chatID, onSetup }: { bridge: DirectBridge; chatID: string; onSetup: () => void }) {
  if (bridge.bridgeState === 'bridge_unlinked') {
    return (
      <div className="dev-servers-problem" role="status">
        <span>{bridgeNeedsLink(bridge.bridges.length === 1 ? bridge.bridges[0]!.deviceName : null)}</span>
        {bridge.bridges.map(({ id, deviceName }) => (
          <button key={id} type="button" className="button" disabled={bridge.busy} onClick={() => void bridge.link(chatID, id)}>
            <Icon name="link" size={13} />
            {bridge.bridges.length === 1 ? s('bridgeLink') : bridgeLinkTo(deviceName)}
          </button>
        ))}
      </div>
    )
  }
  if (bridge.bridgeState === 'bridge_update_required') {
    const serverTooOld = bridge.versionStatus === 'server_too_old'
    return (
      <div className="dev-servers-problem" role="status">
        <span>{s(serverTooOld ? 'bridgeServerTooOld' : 'bridgeTooOld')}</span>
        {!serverTooOld && <button type="button" className="button" onClick={onSetup}>{s('bridgeUpdate')}</button>}
      </div>
    )
  }
  return (
    <div className="dev-servers-problem" role="status">
      <span>{s('bridgeOffline')}</span>
      <a className="button" href={bridgeWakeURL}>{s('bridgeLaunch')}</a>
      <button type="button" className="button" onClick={onSetup}>{s('bridgeSetup')}</button>
    </div>
  )
}

const sshText = new Map<string | undefined, StringKey>([
  ['ssh_connection_refused', 'sshConnectionRefused'], ['ssh_host_key_unknown', 'sshHostKeyUnknown'], ['ssh_auth_failed', 'sshAuthFailed'], ['ssh_timeout', 'sshTimeout'],
])
export const sshProblem = (status: string | undefined): string => s(sshText.get(status) ?? 'sshError')

const noticeKeys = new Map<string, StringKey>([
  ['approval_required', 'bridgeApprovalRequired'], ['denied', 'bridgeDenied'], ['port_denied', 'bridgeDenied'], ['timeout', 'bridgeTimeout'], ['rate_limited', 'bridgeRateLimited'],
  ['tunnel_limit', 'bridgeTunnelLimit'], ['bridge_offline', 'bridgeOffline'], ['bridge_unlinked', 'bridgeUnlinkedNotice'], ['bridge_update_required', 'bridgeUpdateNotice'],
  ['outside_root', 'bridgeOutsideRoot'], ['not_found', 'bridgeNotFound'], ['ssh_unavailable', 'bridgeSSHUnavailable'], ['link_failed', 'bridgeLinkFailed'],
  ['command_skipped', 'bridgeCommandSkipped'],
])

function noticeText({ status, target, sshStatus, mapping }: BridgeNotice, bridge: DirectBridge): string {
  if (mapping) return devServerFallback(mapping)
  if (status === 'ssh_failed') return sshProblem(sshStatus)
  if (status === 'app_not_found') return target?.kind === 'editor' ? editorNotFound(editorTitle(bridge.editor)) : s('bridgeTerminalNotFound')
  if (status === 'denied' && target?.kind !== 'preview') return s('bridgeOpenFailed')
  return s(noticeKeys.get(status) ?? 'bridgeOpenFailed')
}

export function Notice({ bridge, notice }: { bridge: DirectBridge; notice: BridgeNotice }) {
  const { target, href } = notice
  const isPage = target?.kind === 'preview' && /^https?:/.test(href ?? '')
  const label = isPage ? href : href === bridgeWakeURL ? s('bridgeLaunch') : target?.kind === 'editor' ? openInEditor(editorTitle(bridge.editor)) : s('openTerminal')
  return (
    <div className="dev-servers-notice" role="alert">
      <Icon name="warning" size={14} />
      <span className="dev-servers-notice-text">
        {noticeText(notice, bridge)}
        {isPage && ' ' + s('bridgeFallbackPageHint')}
        {href && <>{' '}<a className="bridge-fallback" href={href} {...(isPage ? { target: '_blank', rel: 'noopener noreferrer nofollow' } : {})}>{label}</a></>}
      </span>
      <button type="button" className="icon-button small" onClick={() => bridge.notify(null)} aria-label={s('dismiss')} title={s('dismiss')}><Icon name="close" size={12} /></button>
    </div>
  )
}

/** How to get or update the bridge, and how to do without it. */
function BridgeSetup({ bridge, onClose }: { bridge: DirectBridge; onClose: () => void }) {
  const [download, setDownload] = useState<'idle' | 'busy' | 'missing' | 'failed'>('idle')
  const install = bridgeInstallCommand(bridge.ssh)
  // The tunnel of SSH ends at a loopback address too.
  const ports = bridge.servers.flatMap((server) => server.ports).filter((port) => port.addressKind !== 'specific').map((port) => port.port)
  const forward = sshForwardCommand(bridge.ssh, ports)
  const save = async () => {
    setDownload('busy')
    try {
      const archive = await bridge.archive()
      if (archive) {
        const url = URL.createObjectURL(archive)
        const anchor = Object.assign(document.createElement('a'), { href: url, download: 'SwitchboardBridge.zip' })
        document.body.append(anchor)
        anchor.click()
        anchor.remove()
        setTimeout(() => URL.revokeObjectURL(url), 60_000)
      }
      setDownload(archive ? 'idle' : 'missing')
    } catch {
      setDownload('failed')
    }
  }
  return (
    <SheetModal title={s('bridgeSetupTitle')} className="bridge-setup" onClose={onClose}>
      <section>
        <strong>{s('bridgeInstallTitle')}</strong>
        <p>{s(install ? 'bridgeInstallHint' : 'bridgeNoSSH')}</p>
        {install && <CopyLine text={install} label="copyCommand" />}
      </section>
      <section>
        <strong>{s('bridgeDownloadTitle')}</strong>
        <p>{s('bridgeDownloadHint')}</p>
        <CopyLine text="xattr -dr com.apple.quarantine /Applications/SwitchboardBridge.app" label="copyCommand" />
        <button type="button" className="button" disabled={download === 'busy'} onClick={() => void save()}>
          {download === 'busy' ? <span className="spinner small" aria-hidden="true" /> : <Icon name="download" size={14} />}
          {s('bridgeDownload')}
        </button>
        {(download === 'missing' || download === 'failed') && <p className="error" role="alert">{s(download === 'missing' ? 'bridgeDownloadMissing' : 'bridgeDownloadFailed')}</p>}
      </section>
      {forward && (
        <section>
          <strong>{s('bridgeForwardTitle')}</strong>
          <p>{s('bridgeForwardHint')}</p>
          <CopyLine text={forward} label="copyCommand" />
        </section>
      )}
    </SheetModal>
  )
}

/** A command or a setting to paste elsewhere. */
export function CopyLine({ text, label }: { text: string; label: StringKey }) {
  const [copied, setCopied] = useState(false)
  useEffect(() => {
    if (!copied) return
    const timer = setTimeout(() => setCopied(false), 1500)
    return () => clearTimeout(timer)
  }, [copied])
  return (
    <div className="backup-command-line">
      <code>{text}</code>
      <button type="button" className="button" aria-label={s(copied ? 'copied' : label)} onClick={() => void navigator.clipboard?.writeText(text).then(() => setCopied(true), () => {})}>
        <Icon name={copied ? 'check' : 'copy'} size={14} />
        {s(copied ? 'copied' : 'copy')}
      </button>
    </div>
  )
}
