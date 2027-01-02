// @vitest-environment happy-dom
import type { SupabaseClient } from '@supabase/supabase-js'
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it } from 'vitest'
import { setLanguage } from '../i18n'
import { s, type StringKey } from '../i18n/strings'
import { projectSettingsDecision, validateCommand } from '../protocol/commands'
import { settingsProposalActionTarget } from '../protocol/directTransport'
import type { RemoteApproval, RemoteChat, RemoteCommand, RemoteDevice, RemoteSettingsProposalPayload } from '../protocol/types'
import { Engine } from '../sync/engine'
import { DirectActionsProvider, type DirectActionsClient } from './DirectActionsContext'
import { Dock } from './Dock'

const owner = '11111111-1111-4111-8111-111111111111'
const deviceID = '22222222-2222-4222-8222-222222222222'
const project = '33333333-3333-4333-8333-333333333333'
const handle = 'AAAAAAAA-0000-4000-8000-000000000001'
const digest = 'd'.repeat(64)

const safe: RemoteSettingsProposalPayload = {
  handle, digest, risk: 'safe', directRequired: false, reason: 'Less <b>noise</b>',
  items: [
    { scope: 'app', field: 'semanticMemory', label: 'Semantic memory', before: 'off', after: 'on', risk: 'safe' },
    { scope: 'project', projectID: project, projectName: 'switchboard', field: 'memoryScope', label: 'Memory group', before: 'Isolated', after: 'Personal', risk: 'safe' },
  ],
}
const boundary: RemoteSettingsProposalPayload = {
  ...safe, risk: 'boundary', directRequired: true,
  items: [...safe.items, { scope: 'project', projectID: project, projectName: 'switchboard', field: 'sandboxCommands', label: 'Trusted command', before: '', after: 'npm test', risk: 'boundary' }],
}

describe('SettingsProposalCard', () => {
  let container: HTMLElement, root: Root, engine: Engine, sent: RemoteCommand[], calls: unknown[][]
  const client = {
    confirmDangerousAction: async (action: string, target: string) => { calls.push(['confirm', action, target]); return { token: 't', expiresAt: '', action, target, title: 'Host title', effect: '' } },
    executeDangerousAction: async (...call: string[]) => { calls.push(['execute', ...call]); return { ok: true } },
  } as unknown as DirectActionsClient

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    setLanguage('en')
    sent = []
    calls = []
    engine = new Engine({} as SupabaseClient, owner)
    Object.assign(engine, {
      perform: async (make: (owner: string) => RemoteCommand) => {
        const command = make(owner)
        validateCommand(command)
        sent.push(command)
        return command
      },
    })
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })
  afterEach(() => {
    act(() => root.unmount())
    container.remove()
    setLanguage('en')
  })

  const render = (settingsProposal: RemoteSettingsProposalPayload | null, { direct = false, commands = [], ...patch }: Partial<RemoteApproval> & { direct?: boolean; commands?: RemoteCommand[] } = {}) => act(async () => {
    const approval: RemoteApproval = { id: handle, details: 'raw details', canAllow: true, projectSettings: true, settingsProposal, ...patch }
    const chat: RemoteChat = { id: 'chat-1', project, title: 'Work', running: false, messages: [], approvals: [approval] }
    const device: RemoteDevice = {
      id: deviceID, owner, name: 'Mac', seen: new Date().toISOString(), revision: 1, projects: [project],
      snapshot: { version: 1, projects: [{ id: project, name: 'switchboard' }], chats: [chat] },
    }
    const dock = <Dock engine={engine} state={{ ...engine.getState(), commands, own: new Set(commands.map(({ id }) => id)) }} device={device} chat={chat}>{null}</Dock>
    root.render(direct ? <DirectActionsProvider transport={client}>{dock}</DirectActionsProvider> : dock)
  })
  const button = (label: StringKey) => [...container.querySelectorAll('button')].find((item) => item.textContent?.trim() === s(label))!
  const click = (label: StringKey) => act(async () => button(label).click())

  it.each(['en', 'ru'] as const)('shows every change as before and after, by scope (%s)', async (lang) => {
    setLanguage(lang)
    await render(boundary, { direct: true })
    expect([...container.querySelectorAll('h4')].map((item) => item.textContent)).toEqual([s('settingsProposalApp'), 'switchboard'])
    const rows = [...container.querySelectorAll('.settings-proposal-group li')]
    expect(rows.map((row) => [row.querySelector('strong')!.textContent, row.querySelector('del')!.textContent, row.querySelector('ins')!.textContent, row.querySelector('.tag')?.textContent])).toEqual([
      ['Semantic memory', 'off', 'on', undefined], ['Memory group', 'Isolated', 'Personal', undefined], ['Trusted command', '—', 'npm test', s('settingsProposalBoundary')],
    ])
    expect(container.querySelector('.action-head .tag')!.textContent).toBe(s('settingsProposalBoundary'))
    expect(container.querySelector('.approval-reason')!.textContent).toBe(`${s('approvalReason')}: Less <b>noise</b>`)
    expect(container.textContent).not.toContain('raw details')
  })

  it.each([true, false])('applies a safe request with one click (direct: %s)', async (direct) => {
    await render(safe, { direct })
    expect(container.querySelector('.action-head .tag')!.textContent).toBe(s('settingsProposalSafe'))
    await click('applySettings')
    expect(sent).toMatchObject([{ kind: 'allow', approval: handle, text: projectSettingsDecision }])
    expect(document.querySelector('[role="dialog"]')).toBeNull()
    await render(safe, { direct, commands: sent })
    expect([button('applySettings').disabled, button('decline').disabled]).toEqual([true, true])
    await render(safe, { direct, commands: [{ ...sent[0]!, status: 'rejected' }] })
    expect(button('applySettings').disabled).toBe(false)
  })

  it('confirms a boundary request on the Mac and applies it once', async () => {
    await render(boundary, { direct: true })
    expect(container.textContent).not.toContain(s('settingsProposalDirectHint'))
    await click('applySettings')
    const target = settingsProposalActionTarget({ chat: 'chat-1', handle, digest })
    expect(calls).toEqual([['confirm', 'apply_settings_proposal', target]])
    await act(async () => document.querySelector<HTMLButtonElement>('.direct-confirm-button')!.click())
    expect(calls[1]).toEqual(['execute', 'apply_settings_proposal', target, 't'])
    expect(sent).toEqual([])
    expect([button('applySettings').disabled, button('decline').disabled]).toEqual([true, true])
  })

  it('only declines a boundary request over the cloud', async () => {
    await render(boundary)
    expect(container.querySelector('.settings-proposal-direct')!.textContent).toBe(s('settingsProposalDirectHint'))
    expect(button('applySettings').disabled).toBe(true)
    await click('decline')
    expect(sent).toMatchObject([{ kind: 'deny', approval: handle }])
  })

  it('lists the skipped parts', async () => {
    await render({ ...safe, skipped: ['Already set', 'Unknown role'] }, { canAllow: false })
    expect(container.querySelector('.settings-proposal-skipped')!.textContent).toBe('Skipped: Already set; Unknown role')
    await render({ ...safe, skipped: [] })
    expect(container.querySelector('.settings-proposal-skipped')).toBeNull()
  })

  it.each<[string, Partial<RemoteApproval>, StringKey]>([
    ['is cut', { detailsTruncated: true }, 'settingsProposalTruncated'],
    ['the Mac does not apply remotely', { canAllow: false }, 'cannotAllowHere'],
  ])('only declines a request that %s', async (_, patch, note) => {
    for (const [proposal, direct] of [[safe, false], [boundary, true]] as const) {
      sent = []
      await render(proposal, { direct, ...patch })
      expect(container.querySelector('.action-note')!.textContent).toBe(s(note))
      expect(button('applySettings').disabled).toBe(true)
      await click('decline')
      expect(sent).toMatchObject([{ kind: 'deny' }])
    }
  })

  it('collapses to its first change', async () => {
    await render(safe)
    await click('collapse')
    expect(container.querySelector('.dock-pill')!.textContent).toContain('Semantic memory: off → on')
    await click('expand')
    expect(button('applySettings')).toBeDefined()
  })
})
