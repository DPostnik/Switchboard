// @vitest-environment happy-dom
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, expect, it } from 'vitest'
import { setLanguage } from '../i18n'
import { APP_NAME } from '../identity'
import { PreviewEngine } from '../preview/PreviewEngine'
import type { MacRestart } from '../protocol/realtime'
import type { RemoteChat } from '../protocol/types'
import type { EngineState } from '../sync/engine'
import { ChatRestartIndicator } from './ChatRestartIndicator'
import { ChatView } from './ChatView'
import { formatClockTime } from './format'

const at = '2026-12-20T10:15:30Z'
let host: HTMLElement
let root: Root

beforeEach(() => {
  ;(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true
  localStorage.clear()
  setLanguage('en')
  host = document.body.appendChild(document.createElement('div'))
  root = createRoot(host)
})
afterEach(() => {
  act(() => root.unmount())
  host.remove()
  setLanguage('en')
})

const bar = () => host.querySelector('.chat-restart-indicator')
function text(patch: Partial<RemoteChat>, restart: MacRestart | null = null): string | null {
  const chat: RemoteChat = { id: 'c', project: 'p', title: 'Chat', running: false, messages: [], approvals: [], ...patch }
  act(() => root.render(<ChatRestartIndicator chat={chat} restart={restart} />))
  return bar()?.textContent ?? null
}

it('says what a restart under way means for a waiting, a running and an idle chat', () => {
  const continues = `${APP_NAME} is restarting… The chat continues automatically after the Mac reconnects.`
  expect(text({ restartWaiting: true, restartInterruptedAt: at }, 'restarting')).toBe(continues)
  expect(text({ state: { section: 'progress', reason: 'restart' } }, 'restarting')).toBe(continues)
  expect(text({ running: true }, 'restarting')).toBe(`${APP_NAME} is restarting… The chat is paused until the Mac reconnects.`)
  expect(text({}, 'restarting')).toBe(`${APP_NAME} is restarting… Waiting for the Mac to reconnect.`)
})

it('puts a waiting chat before a pending restart, and that before an interruption', () => {
  expect(text({ restartWaiting: true }, 'pending')).toBe('Waiting for the app restart')
  expect(text({ state: { section: 'progress', reason: 'restart' } })).toBe('Waiting for the app restart')
  expect(text({ restartInterruptedAt: at }, 'pending')).toBe('Restart soon: waiting for chats to finish')
  expect(text({})).toBeNull()
})

it('tells when a restart interrupted the chat, but not while it runs', () => {
  expect(text({ restartInterruptedAt: at })).toBe(`Interrupted by a ${APP_NAME} restart · ${formatClockTime(at)}`)
  expect(host.querySelector('time')!.getAttribute('datetime')).toBe(at)
  expect(host.querySelector('time')!.title).not.toBe('')
  expect(text({ restartInterruptedAt: at, running: true })).toBeNull()
})

it('speaks Russian', () => {
  setLanguage('ru')
  expect(text({ restartWaiting: true }, 'restarting')).toBe(`${APP_NAME} перезапускается… Чат продолжится сам после восстановления связи.`)
  expect(text({ running: true }, 'restarting')).toBe(`${APP_NAME} перезапускается… Чат на паузе до восстановления связи с Mac.`)
  expect(text({}, 'restarting')).toBe(`${APP_NAME} перезапускается… Ждём восстановления связи с Mac.`)
  expect(text({ restartWaiting: true })).toBe('Ждёт перезапуска приложения')
  expect(text({}, 'pending')).toBe('Скоро перезапуск: ждём завершения чатов')
  expect(text({ restartInterruptedAt: at })).toBe(`Работу прервал перезапуск ${APP_NAME} · ${formatClockTime(at)}`)
})

it('follows the engine in an open chat that gets neither the state nor the restart', () => {
  const engine = new PreviewEngine()
  const device = engine.getState().devices[0]
  const chat = device.snapshot.chats.find((value) => !value.running && !value.restartWaiting && value.state?.reason !== 'restart' && !value.coordinator)!
  const patch = (value: Partial<EngineState>) => act(() => (engine as unknown as { set(patch: Partial<EngineState>): void }).set(value))
  const mac = (value: MacRestart | null | 'away') => patch({ macs: new Map(value === 'away' ? [] : [[device.id.toLowerCase(), value]]) })
  act(() => root.render(<ChatView engine={engine} device={device} chatID={chat.id} onOpen={() => {}} />))
  expect(bar()).toBeNull()
  mac('pending')
  expect(bar()?.textContent).toBe('Restart soon: waiting for chats to finish')
  mac('restarting')
  mac('away')
  expect(bar()?.textContent).toContain('Waiting for the Mac to reconnect.')
  patch({ connection: 'offline' })
  expect(bar()).toBeNull()
  patch({ connection: 'connected' })
  mac(null)
  expect(bar()).toBeNull()
})
