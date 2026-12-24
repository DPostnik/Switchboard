// @vitest-environment happy-dom
import type { SupabaseClient } from '@supabase/supabase-js'
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it } from 'vitest'
import { setLanguage } from '../i18n'
import { s } from '../i18n/strings'
import type { RemoteCommand, RemoteDevice, RemoteOverviewCard } from '../protocol/types'
import { Engine } from '../sync/engine'
import { OverviewPage } from './OverviewPage'

const owner = '11111111-1111-4111-8111-111111111111'
const deviceID = '22222222-2222-4222-8222-222222222222'
const project = '33333333-3333-4333-8333-333333333333'
const [d1, d2] = ['1'.repeat(64), '2'.repeat(64)]

describe('actions of a project card', () => {
  let stored: Map<string, RemoteCommand>, card: RemoteOverviewCard, engine: Engine, root: Root, container: HTMLElement

  const render = () => act(async () => {
    const state = { ...engine.getState(), macs: new Map([[deviceID, null]]) }
    root.render(<OverviewPage engine={engine} state={state} device={state.devices[0]} onOpen={() => {}} />)
  })
  const refresh = async (status?: string) => {
    if (status) for (const [id, command] of stored) if (command.status === 'pending') stored.set(id, { ...command, status })
    await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())
    await render()
  }
  const press = async (label: string) => {
    await act(async () => [...container.querySelectorAll('button')].find((button) => button.textContent === label)!.click())
    await render()
  }
  const field = () => container.querySelector('textarea')
  const type = (text: string) => act(async () => {
    Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(field(), text)
    field()!.dispatchEvent(new Event('input', { bubbles: true }))
  })
  const digests = () => [...stored.values()].map((command) => (JSON.parse(command.text) as { digest: string }).digest)

  beforeEach(async () => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    localStorage.clear()
    setLanguage('en')
    stored = new Map()
    card = { id: 'R-1', kind: 'reply', title: 'Reply', digest: d1, actions: [{ id: 'send', label: 'Reply now', input: { type: 'text', required: true } }] }
    engine = new Engine({} as SupabaseClient, owner)
    Object.assign(engine, { stopped: false, requestUpdates() {}, loadWeb() {}, watch() {} })
    Object.assign(engine.api, {
      checkRealtimeSchema: async () => {},
      devices: async (): Promise<RemoteDevice[]> => [{ id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [project],
        snapshot: { version: 1, projects: [{ id: project, name: 'p', overview: { cards: [card], routines: [] } }], chats: [] } }],
      webChats: async () => ({}),
      commands: async () => [...stored.values()],
      command: async (id: string) => stored.get(id) ?? null,
      submit: async (command: RemoteCommand) => { stored.set(command.id, command) },
    })
    container = document.createElement('div')
    document.body.appendChild(container)
    root = createRoot(container)
    await refresh()
    await press('Reply now')
    await type('My answer')
  })
  afterEach(() => { act(() => root.unmount()); container.remove() })

  it('keeps the refusal and the typed text when the card changes, and retries with the new version', async () => {
    await press('Reply now')
    expect(digests()).toEqual([d1])
    expect(field()?.value).toBe('My answer')
    expect(container.textContent).toContain(s('cardSending'))

    card = { ...card, digest: d2 }
    await refresh()
    expect(container.textContent).toContain(s('cardSending'))
    await refresh('rejected')
    expect(container.textContent).toContain(s('cardRefused'))
    expect(field()?.value).toBe('My answer')

    await press('Reply now')
    expect(digests()).toEqual([d1, d2])
    await refresh('submitted')
    expect(field()).toBeNull()
    expect(container.textContent).not.toContain(s('cardRefused'))
  })

  it('sends the version the user opened when the card changed before the first try', async () => {
    card = { ...card, digest: d2 }
    await refresh()
    await press('Reply now')
    expect(digests()).toEqual([d1])
  })

  it('closes the form when the card gets a running action', async () => {
    await press('Reply now')
    card = { ...card, run: { id: 'run', state: 'running', label: 'Reply now' } }
    await refresh()
    card = { ...card, run: null }
    await refresh('submitted')
    expect(field()).toBeNull()
  })
})
