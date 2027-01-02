// @vitest-environment happy-dom
import { act, type ReactNode } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import type { DirectBridgePortMapping, DirectDevServer } from '../direct'
import { setLanguage } from '../i18n'
import { s } from '../i18n/strings'
import type { DirectBridgeOpenResult, DirectBridgeStatus } from '../protocol/directTransport'
import type { RemoteChat, RemoteTurnDetail } from '../protocol/types'
import { DevServersStrip } from './DevServersStrip'
import { DirectBridgeProvider, useDirectBridge, type BridgeTransport } from './DirectBridgeContext'
import type { EngineLike } from './engineLike'
import { SettingsPage } from './SettingsPage'
import type { ThemeController } from './theme'
import { DirectChatActions } from './Toolbar'
import { TurnDetails } from './TurnDetails'

const chat = '44444444-4444-4444-8444-444444444444'
const bridge = { id: 'AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA', deviceName: 'MacBook', isLinked: true }
const server = (port: number, name = 'next', chatId = chat): DirectDevServer => ({ chatId, pid: port, name, ports: [{ port, addressKind: 'ipv4_loopback', autoForward: true }], confidence: 'env' })
const exact = (port: number): DirectBridgePortMapping => ({ remotePort: port, localPort: port, status: 'exact' })

class FakeTransport implements BridgeTransport {
  private readonly listeners = new Set<() => void>()
  constructor(private status: DirectBridgeStatus) {}
  getBridge = () => this.status
  subscribeBridge = (listener: () => void) => { this.listeners.add(listener); return () => { this.listeners.delete(listener) } }
  set(patch: Partial<DirectBridgeStatus>) { this.status = { ...this.status, ...patch }; this.listeners.forEach((listener) => listener()) }
  refreshBridge = vi.fn(async () => {})
  openOnBridge = vi.fn(async (): Promise<DirectBridgeOpenResult> => ({ status: 'opened' }))
  linkBridge = vi.fn(async () => true)
  bridgeArchive = vi.fn(async (): Promise<Blob | null> => null)
  chatFolder = vi.fn(async (): Promise<string | null> => '/p/app')
}

let root: Root, container: HTMLElement, transport: FakeTransport
const online = (servers: DirectDevServer[], mappings: DirectBridgePortMapping[] = []) => new FakeTransport({
  bridgeState: 'bridge_online', versionStatus: null, bridges: [bridge], servers, ssh: { host: 'mac.ts.net', user: 'me' },
  tunnels: { [bridge.id.toLowerCase()]: { bridgeDeviceId: bridge.id, deviceName: 'MacBook', mappings } },
})
const show = (value: FakeTransport, node: ReactNode = <DevServersStrip chatID={chat} />) => {
  transport = value
  return act(async () => root.render(<DirectBridgeProvider transport={value}>{node}</DirectBridgeProvider>))
}
const button = (label: string) => [...document.querySelectorAll('button')].find((item) => item.textContent === label || item.getAttribute('aria-label') === label)
const press = (label: string) => act(async () => {
  const target = button(label)
  if (!target) throw new Error(`No button: ${label}`)
  target.click()
})
const text = () => document.body.textContent ?? ''
const links = () => [...document.querySelectorAll('a')].map((link) => link.getAttribute('href'))

beforeEach(() => {
  ;(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true
  localStorage.clear()
  setLanguage('en')
  container = document.body.appendChild(document.createElement('div'))
  root = createRoot(container)
})
afterEach(async () => { await act(async () => root.unmount()); container.remove(); vi.useRealTimers() })

describe('DevServersStrip', () => {
  it('is absent without Direct mode, and with a bridge but no servers', async () => {
    await act(async () => root.render(<><DevServersStrip chatID={chat} /><DirectChatActions chatID={chat} /></>))
    expect(container.innerHTML).toBe('')
    await show(online([]))
    expect(container.innerHTML).toBe('')
  })

  it('shows three of eight servers, own ones first, and the rest behind +5', async () => {
    const ports = [5001, 5002, 5003, 5004, 5005, 5006, 5007]
    const chats = [{ id: 'other', title: 'Other chat' }] as unknown as RemoteChat[]
    await show(online([...ports.map((port) => server(port, 'vite', 'other')), server(3000)], [exact(3000), ...ports.map(exact)]), <DevServersStrip chatID={chat} chats={chats} />)
    expect([...container.querySelectorAll('a')].map((link) => link.textContent)).toEqual(['next:3000', 'vite:5001', 'vite:5002'])
    expect(container.querySelectorAll('a')[1]!.title).toContain('Other chat')
    await press('More servers: 5')
    expect(container.querySelectorAll('.dev-servers-popover a')).toHaveLength(5)
    await act(async () => { window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape' })) })
    expect(container.querySelector('.dev-servers-popover')).toBeNull()
  })

  it('names the program behind another port, also after a tap, and marks a queued one', async () => {
    await show(online([server(3000), server(4000), server(5000)], [
      { remotePort: 3000, localPort: 43_000, status: 'fallback', conflictOwner: 'same_user', conflictName: 'node', conflictPid: 812 },
      { remotePort: 4000, localPort: 44_000, status: 'fallback', conflictOwner: 'other_user' },
      { remotePort: 5000, localPort: 5000, status: 'cap_queued' },
    ]))
    const [first, second] = container.querySelectorAll('a')
    expect(first!.textContent).toBe('next:3000 → :43000')
    expect([first!.getAttribute('href'), first!.target, first!.rel]).toEqual(['http://localhost:43000/', '_blank', 'noopener noreferrer nofollow'])
    expect(first!.title).toContain('node (PID 812)')
    expect(second!.title).toContain('another local user or system service')
    expect(first!.querySelector('.dot.attention')).not.toBeNull()
    expect(text()).toContain('queued')
    first!.addEventListener('click', (event) => event.preventDefault())
    await act(async () => first!.click())
    expect(container.querySelector('[role=alert]')!.textContent).toContain('node (PID 812)')
    await act(async () => setLanguage('ru'))
    await show(transport)
    expect(first!.title).toContain('на MacBook занимает node')
  })

  it('asks the bridge for a page without a port here, and offers a link after a timeout', async () => {
    await show(online([server(3000)]))
    await act(async () => container.querySelector<HTMLButtonElement>('button.dev-server')!.click())
    expect(transport.openOnBridge).toHaveBeenCalledWith({ bridgeDeviceId: bridge.id, kind: 'preview', port: 3000, path: '/' })
    expect(container.querySelector('[role=alert]')).toBeNull()
    transport.openOnBridge.mockResolvedValue({ status: 'timeout' })
    await act(async () => container.querySelector<HTMLButtonElement>('button.dev-server')!.click())
    const link = container.querySelector<HTMLAnchorElement>('a.bridge-fallback')!
    expect([link.getAttribute('href'), link.target]).toEqual(['http://localhost:3000/', '_blank'])
    for (const [status, key] of [['approval_required', 'bridgeApprovalRequired'], ['rate_limited', 'bridgeRateLimited'], ['tunnel_limit', 'bridgeTunnelLimit'], ['denied', 'bridgeDenied']] as const) {
      transport.openOnBridge.mockResolvedValue({ status })
      await act(async () => container.querySelector<HTMLButtonElement>('button.dev-server')!.click())
      expect(container.querySelector('[role=alert]')!.textContent).toBe(s(key))
      expect(container.querySelector('.bridge-fallback')).toBeNull()
    }
    await press(s('dismiss'))
    expect(container.querySelector('[role=alert]')).toBeNull()
  })

  it('links this browser in one click', async () => {
    const value = online([server(3000)])
    value.set({ bridgeState: 'bridge_unlinked', bridges: [{ ...bridge, isLinked: false }] })
    await show(value)
    expect(text()).toContain('MacBook')
    expect(links()).toEqual([])
    value.linkBridge.mockImplementation(async () => { value.set({ bridgeState: 'bridge_online', bridges: [bridge] }); return true })
    await press(s('bridgeLink'))
    expect(value.linkBridge).toHaveBeenCalledWith(bridge.id)
    expect(text()).not.toContain(s('bridgeLink'))
  })

  it('offers to start, install and do without an absent bridge', async () => {
    const value = online([server(3000), server(5173, 'vite')])
    value.set({ bridgeState: 'bridge_offline', bridges: [] })
    await show(value)
    expect(links()).toEqual(['switchboard://wake'])
    await press(s('bridgeSetup'))
    expect(text()).toContain('scp me@mac.ts.net:')
    expect(text()).toContain('xattr -dr com.apple.quarantine')
    expect(text()).toContain('ssh -N -L 3000:localhost:3000 -L 5173:localhost:5173 me@mac.ts.net')
    await press(s('bridgeDownload'))
    expect(text()).toContain(s('bridgeDownloadMissing'))
  })

  it('says which side is out of date', async () => {
    const value = online([])
    value.set({ bridgeState: 'bridge_update_required', versionStatus: 'bridge_too_old' })
    await show(value)
    expect(text()).toContain(s('bridgeTooOld'))
    await press(s('bridgeUpdate'))
    expect(text()).toContain('scp me@mac.ts.net:')
    await press(s('close'))
    await act(async () => value.set({ versionStatus: 'server_too_old' }))
    expect(text()).toContain(s('bridgeServerTooOld'))
    expect(button(s('bridgeUpdate'))).toBeUndefined()
  })

  it('asks again while the page is visible, because the Mac does not report a lost bridge', async () => {
    vi.useFakeTimers()
    await show(online([]))
    await act(async () => { vi.advanceTimersByTime(30_000) })
    expect(transport.refreshBridge).toHaveBeenCalledTimes(2)
  })
})

describe('terminal and editor', () => {
  it('opens the chat folder and falls back to links of the apps', async () => {
    await show(online([]), <><DirectChatActions chatID={chat} /><DevServersStrip chatID={chat} /></>)
    await press(s('openTerminal'))
    expect(transport.openOnBridge).toHaveBeenLastCalledWith({ bridgeDeviceId: bridge.id, kind: 'terminal', chatId: chat })
    expect(text()).not.toContain(s('bridgeCommandSkipped'))
    await press('Open the chat folder in VS Code')
    expect(transport.openOnBridge).toHaveBeenLastCalledWith({ bridgeDeviceId: bridge.id, kind: 'editor', chatId: chat, editor: 'vscode' })
    transport.openOnBridge.mockResolvedValue({ status: 'timeout' })
    await press(s('openTerminal'))
    expect(links()).toEqual([`switchboard://terminal?chat=${chat}`])
    await press('Open the chat folder in VS Code')
    expect(links()).toEqual(['vscode://vscode-remote/ssh-remote+me@mac.ts.net/p/app'])
    transport.openOnBridge.mockResolvedValue({ status: 'ssh_failed', sshStatus: 'ssh_auth_failed' })
    await press(s('openTerminal'))
    expect(text()).toContain(s('sshAuthFailed'))
  })

  it('sends the command of a shell block and reports a bridge that dropped it', async () => {
    const Block = () => {
      const direct = useDirectBridge()!
      return <button type="button" onClick={() => void direct.open(chat, { kind: 'terminal', command: 'ls' })}>run</button>
    }
    await show(online([]), <><Block /><DevServersStrip chatID={chat} /></>)
    transport.openOnBridge.mockResolvedValue({ status: 'opened', hasCommand: true })
    await press('run')
    expect(transport.openOnBridge).toHaveBeenLastCalledWith({ bridgeDeviceId: bridge.id, kind: 'terminal', chatId: chat, command: 'ls' })
    expect(text()).not.toContain(s('bridgeCommandSkipped'))
    transport.openOnBridge.mockResolvedValue({ status: 'opened' })
    await press('run')
    expect(text()).toContain(s('bridgeCommandSkipped'))
  })

  it('opens one file of an action, but not a shortened path', async () => {
    const page: RemoteTurnDetail = { steps: [{ id: 's1', title: 'Edit', locations: ['src/a.ts:12'] }, { id: 's2', title: 'Edit', locations: ['…/components/b.ts'] }] }
    const engine = { fetchTurnDetail: vi.fn(async () => page) } as unknown as EngineLike
    const details = <TurnDetails engine={engine} deviceID="d" chatID={chat} summary={{ id: 't', actions: 2 }} macOnline lang="en" />
    await show(online([]), details)
    await press('Actions · 2')
    expect(container.querySelectorAll('.turn-actions .icon-button')).toHaveLength(1)
    await press('Open src/a.ts:12 in VS Code')
    expect(transport.openOnBridge).toHaveBeenCalledWith({ bridgeDeviceId: bridge.id, kind: 'editor', chatId: chat, editor: 'vscode', path: 'src/a.ts', line: 12 })
    await act(async () => root.render(details))
    await press('Actions · 2')
    expect(container.querySelectorAll('.turn-actions .icon-button')).toHaveLength(0)
  })

  it('names Direct mode in the settings and keeps the chosen editor', async () => {
    const theme = { preference: 'system', resolved: 'swiss-zinc', setPreference: () => {} } as unknown as ThemeController
    const settings = <SettingsPage lang="en" theme={theme} connection="connected" error={null} device={undefined} devices={[]} online={false} onChooseDevice={() => {}} onToggleLanguage={() => {}} onSignOut={() => {}} />
    await act(async () => root.render(settings))
    expect(text()).not.toContain('Tailscale')
    expect(text()).toContain(s('account'))
    localStorage.setItem('switchboard.direct.editor', 'cursor')
    await show(online([]), <><DirectChatActions chatID={chat} />{settings}</>)
    expect(text()).toContain(s('settingsDirect'))
    for (const removed of ['Editor on the MacBook', 'Bridge on the MacBook', 'SSH sign-in', 'Ports in VS Code', 'remote.autoForwardPorts']) expect(text()).not.toContain(removed)
    expect([...container.querySelectorAll('button')].filter((item) => item.textContent === s('signOut'))).toHaveLength(1)
    expect(button('Open the chat folder in Cursor')).toBeDefined()
    await press(s('openTerminal'))
    expect(transport.openOnBridge).toHaveBeenLastCalledWith({ bridgeDeviceId: bridge.id, kind: 'terminal', chatId: chat })
  })
})
