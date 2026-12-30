// What the MacBook bridge offers this page. The context is null on the cloud site, so nothing of it shows there.
import { createContext, useCallback, useContext, useEffect, useMemo, useRef, useState, useSyncExternalStore, type ReactNode } from 'react'
import type { DirectBridgePortMapping, DirectBridgeSummary } from '../direct'
import type { DirectBridgeStatus, DirectTailscaleTransport } from '../protocol/directTransport'
import { localhostURL, type LocalhostLookup, type LocalhostTarget } from '../protocol/localhostLinks'
import { bridgeWakeURL, editorURL, readRemoteEditor, storeRemoteEditor, terminalURL, type FilePlace, type RemoteEditor } from '../protocol/remoteEditors'

/** The Mac does not report that a bridge came or went. */
const refreshMs = 15_000

export type BridgeTarget =
  | { kind: 'preview'; url: LocalhostTarget }
  /** `command` waits at the prompt; it runs only when the user presses Return. */
  | { kind: 'terminal'; command?: string }
  | { kind: 'editor'; file?: FilePlace }

/** The last thing that did not simply open, shown in the chat it belongs to. */
export interface BridgeNotice {
  chat: string
  /** `DirectBridgeOpenStatus`, an error code of the server, `fallback` for a preview on another port, `link_failed`,
   *  or `command_skipped` for a terminal without its command. */
  status: string
  target?: BridgeTarget
  sshStatus?: string
  mapping?: DirectBridgePortMapping
  /** Opens the same without the bridge. The user clicks it, so the browser does not block it. */
  href?: string
}

export interface DirectBridge extends DirectBridgeStatus {
  /** The bridge that serves this browser now. */
  linked: DirectBridgeSummary | null
  /** By port of the Mac; empty without a bridge. */
  mappings: ReadonlyMap<number, DirectBridgePortMapping>
  localhost: LocalhostLookup
  editor: RemoteEditor
  setEditor: (editor: RemoteEditor) => void
  /** `DirectSSHPreflightStatus` of the last terminal, null before the first one. */
  sshStatus: string | null
  busy: boolean
  notice: BridgeNotice | null
  notify: (notice: BridgeNotice | null) => void
  open: (chat: string, target: BridgeTarget) => Promise<void>
  link: (chat: string, bridge: string) => Promise<void>
  archive: () => Promise<Blob | null>
}

export const DirectBridgeContext = createContext<DirectBridge | null>(null)
export const useDirectBridge = () => useContext(DirectBridgeContext)

export function isForwarded(mapping: DirectBridgePortMapping | undefined): mapping is DirectBridgePortMapping & { status: 'exact' | 'fallback' } {
  return mapping?.status === 'exact' || mapping?.status === 'fallback'
}

export type BridgeTransport = Pick<DirectTailscaleTransport, 'getBridge' | 'subscribeBridge' | 'refreshBridge' | 'openOnBridge' | 'linkBridge' | 'bridgeArchive' | 'chatFolder'>

const noMappings: ReadonlyMap<number, DirectBridgePortMapping> = new Map()

export function DirectBridgeProvider({ transport, children }: { transport: BridgeTransport; children: ReactNode }) {
  const status = useSyncExternalStore(transport.subscribeBridge, transport.getBridge)
  const [editor, setEditorState] = useState(readRemoteEditor)
  const [sshStatus, setSSHStatus] = useState<string | null>(null)
  const [busy, setBusy] = useState(false)
  const [notice, notify] = useState<BridgeNotice | null>(null)

  useEffect(() => {
    const refresh = () => { if (document.visibilityState === 'visible') void transport.refreshBridge() }
    const timer = setInterval(refresh, refreshMs)
    document.addEventListener('visibilitychange', refresh)
    return () => {
      clearInterval(timer)
      document.removeEventListener('visibilitychange', refresh)
    }
  }, [transport])

  const { bridgeState, bridges, tunnels } = status
  const linked = useMemo(() => {
    if (bridgeState !== 'bridge_online') return null
    const mine = bridges.filter((bridge) => bridge.isLinked)
    return mine.find((bridge) => tunnels[bridge.id.toLowerCase()]) ?? mine[0] ?? null
  }, [bridgeState, bridges, tunnels])
  const forwarded = linked && tunnels[linked.id.toLowerCase()]?.mappings
  const mappings = useMemo(() => (forwarded ? new Map(forwarded.map((mapping) => [mapping.remotePort, mapping])) : noMappings), [forwarded])
  const localhost = useMemo<LocalhostLookup>(() => ({
    localPort: (port) => {
      const mapping = mappings.get(port)
      return isForwarded(mapping) ? mapping.localPort : null
    },
  }), [mappings])

  const setEditor = useCallback((value: RemoteEditor) => {
    storeRemoteEditor(value)
    setEditorState(value)
  }, [])

  const latest = useRef({ status, linked, editor })
  latest.current = { status, linked, editor }
  const running = useRef(false)

  const open = useCallback(async (chat: string, target: BridgeTarget) => {
    if (running.current) return
    const { status: { bridgeState: state }, linked: bridge, editor: chosen } = latest.current
    /** What works without an answer of the bridge. */
    const fallback = async (reason: string): Promise<string | undefined> => {
      if (reason !== 'timeout' && reason !== 'bridge_offline') return undefined
      if (target.kind === 'terminal') return terminalURL(chat)
      if (target.kind === 'preview') return reason === 'timeout' ? localhostURL(target.url, transportPort(target.url.port)) : bridgeWakeURL
      const folder = await transport.chatFolder(chat), { ssh } = transport.getBridge()
      return (folder && ssh && editorURL(chosen, ssh, folder, target.file)) || undefined
    }
    /** The bridge may have opened the port just after its time was up. */
    const transportPort = (port: number) => {
      const mapping = bridge && transport.getBridge().tunnels[bridge.id.toLowerCase()]?.mappings.find((item) => item.remotePort === port)
      return mapping && isForwarded(mapping) ? mapping.localPort : port
    }
    running.current = true
    setBusy(true)
    notify(null)
    try {
      if (!bridge) {
        const reason = state === 'bridge_unlinked' || state === 'bridge_update_required' ? state : 'bridge_offline'
        notify({ chat, status: reason, target, href: await fallback(reason) })
        return
      }
      const result = await transport.openOnBridge({
        bridgeDeviceId: bridge.id, kind: target.kind,
        ...(target.kind === 'preview' ? { port: target.url.port, path: target.url.path } : { chatId: chat }),
        ...(target.kind === 'editor' ? { editor: chosen, ...target.file } : {}),
        ...(target.kind === 'terminal' && target.command ? { command: target.command } : {}),
      })
      if (target.kind === 'terminal' && result.status === 'opened') setSSHStatus('ok')
      if (result.status === 'ssh_failed') setSSHStatus(result.sshStatus ?? 'ssh_error')
      if (result.status === 'opened') {
        if (target.kind === 'terminal' && target.command && !result.hasCommand) notify({ chat, status: 'command_skipped', target })
        return
      }
      if (result.status.startsWith('bridge_')) void transport.refreshBridge()
      notify({ chat, target, ...result, href: await fallback(result.status) })
    } finally {
      running.current = false
      setBusy(false)
    }
  }, [transport])

  const link = useCallback(async (chat: string, bridge: string) => {
    if (running.current) return
    running.current = true
    setBusy(true)
    try {
      notify(await transport.linkBridge(bridge) ? null : { chat, status: 'link_failed' })
    } finally {
      running.current = false
      setBusy(false)
    }
  }, [transport])
  const archive = useCallback(() => transport.bridgeArchive(), [transport])

  const value = useMemo<DirectBridge>(
    () => ({ ...status, linked, mappings, localhost, editor, setEditor, sshStatus, busy, notice, notify, open, link, archive }),
    [status, linked, mappings, localhost, editor, setEditor, sshStatus, busy, notice, open, link, archive],
  )
  return <DirectBridgeContext.Provider value={value}>{children}</DirectBridgeContext.Provider>
}
