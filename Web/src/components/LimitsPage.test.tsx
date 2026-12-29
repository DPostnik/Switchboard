// @vitest-environment happy-dom
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import type { RemoteAccountLimits, RemoteCommand, RemoteDevice } from '../protocol/types'
import type { EngineLike } from './engineLike'
import { LimitsPage, limitWindowTitle } from './LimitsPage'

const owner = '11111111-1111-4111-8111-111111111111'
const deviceID = '22222222-2222-4222-8222-222222222222'
const projectID = '33333333-3333-4333-8333-333333333333'

function makeDevice(accountLimits?: RemoteAccountLimits | null): RemoteDevice {
  return {
    id: deviceID,
    owner,
    name: 'Mac',
    seen: '2026-12-29T12:00:00Z',
    revision: 1,
    projects: [projectID],
    snapshot: {
      version: 1,
      projects: [{ id: projectID, name: 'Switchboard', accountLimits }],
      chats: [],
    },
  }
}

function makeEngine(sent: RemoteCommand[]): EngineLike {
  return {
    perform: vi.fn(async (build: (owner: string) => RemoteCommand) => {
      sent.push(build(owner))
    }),
  } as unknown as EngineLike
}

describe('LimitsPage', () => {
  let root: Root
  let container: HTMLElement
  let sent: RemoteCommand[]

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    setLanguage('en')
    sent = []
    container = document.createElement('div')
    document.body.appendChild(container)
    root = createRoot(container)
  })

  afterEach(async () => {
    await act(async () => {
      root.unmount()
    })
    container.remove()
  })

  it('formats window titles identically in English and Russian', () => {
    setLanguage('en')
    expect(limitWindowTitle({ id: 'primary', durationMinutes: 300 })).toBe('5-hour window')
    expect(limitWindowTitle({ id: 'secondary', durationMinutes: 10080 })).toBe('7-day window')
    expect(limitWindowTitle({ id: 'primary', durationMinutes: 45 })).toBe('45-minute window')
    expect(limitWindowTitle({ id: 'primary', durationMinutes: 90 })).toBe('1 hr 30 min window')
    expect(limitWindowTitle({ id: 'primary' })).toBe('Primary limit')
    expect(limitWindowTitle({ id: 'secondary' })).toBe('Additional limit')

    setLanguage('ru')
    expect(limitWindowTitle({ id: 'primary', durationMinutes: 300 })).toBe('За 5 ч.')
    expect(limitWindowTitle({ id: 'secondary', durationMinutes: 10080 })).toBe('За 7 д.')
    expect(limitWindowTitle({ id: 'primary', durationMinutes: 45 })).toBe('За 45 мин.')
    expect(limitWindowTitle({ id: 'primary', durationMinutes: 90 })).toBe('За 1 ч. 30 мин.')
    expect(limitWindowTitle({ id: 'primary' })).toBe('Основной лимит')
    expect(limitWindowTitle({ id: 'secondary' })).toBe('Дополнительный лимит')
  })

  it('shows all providers, switches tabs, and sends refresh commands', async () => {
    const limits: RemoteAccountLimits = {
      canRefresh: true,
      providers: [
        {
          id: 'codex',
          name: 'Codex',
          connected: true,
          authenticated: true,
          fetchedAt: '2026-12-29T12:00:00Z',
          buckets: [{
            id: 'codex',
            name: 'Codex',
            windows: [
              { id: 'primary', remainingPercent: 84, durationMinutes: 300, resetsAt: '2026-12-29T17:00:00Z' },
              { id: 'secondary', remainingPercent: 8, durationMinutes: 10080 },
            ],
          }],
        },
        {
          id: 'claude',
          name: 'Claude Code',
          connected: false,
          authenticated: false,
          connectsOnDemand: true,
          buckets: [],
        },
        {
          id: 'antigravity',
          name: 'Antigravity',
          connected: true,
          authenticated: true,
          fetchedAt: '2026-12-29T12:05:00Z',
          ordinaryUsageAllowed: false,
          buckets: [{
            id: 'gemini',
            name: 'Gemini',
            windows: [{ id: 'primary', remainingPercent: 92, durationMinutes: 300 }],
          }],
        },
      ],
    }

    const engine = makeEngine(sent)
    await act(async () => {
      root.render(<LimitsPage engine={engine} device={makeDevice(limits)} online={true} />)
    })

    // Shows all 3 providers by default
    expect(container.querySelectorAll('.limits-provider-card')).toHaveLength(3)
    expect(container.textContent).toContain('84% remaining')
    expect(container.textContent).toContain('8% remaining')
    expect(container.querySelector('.limits-bar-fill.low')).not.toBeNull()
    expect(container.textContent).toContain('Sign in to Claude in Switchboard settings on your Mac')
    expect(container.textContent).toContain('ordinary usage is currently unavailable')

    // Toolbar refresh all
    const refreshAllBtn = container.querySelector<HTMLButtonElement>('.limits-refresh-button')!
    expect(refreshAllBtn.disabled).toBe(false)
    await act(async () => {
      refreshAllBtn.click()
    })
    expect(sent).toHaveLength(1)
    expect(sent[0]!.kind).toBe('control')
    expect(sent[0]!.chat).toBe('account-limits:all')
    expect(JSON.parse(sent[0]!.text)).toEqual({ action: 'refresh_account_limits' })

    // Filter to Antigravity tab and refresh only Antigravity
    const tabs = [...container.querySelectorAll<HTMLButtonElement>('.limits-segmented button')]
    const antigravityTab = tabs.find((btn) => btn.textContent?.includes('Antigravity'))!
    await act(async () => {
      antigravityTab.click()
    })
    expect(container.querySelectorAll('.limits-provider-card')).toHaveLength(1)
    expect(container.textContent).toContain('Gemini')
    expect(container.textContent).not.toContain('84% remaining')

    const refreshOneBtn = container.querySelector<HTMLButtonElement>('.limits-refresh-button')!
    await act(async () => {
      refreshOneBtn.click()
    })
    expect(sent).toHaveLength(2)
    expect(sent[1]!.chat).toBe('account-limits:antigravity')
    expect(JSON.parse(sent[1]!.text)).toEqual({ action: 'refresh_account_limits', input: 'antigravity' })
  })

  it('shows unavailable empty state for older Mac hosts without accountLimits', async () => {
    const engine = makeEngine(sent)
    await act(async () => {
      root.render(<LimitsPage engine={engine} device={makeDevice(undefined)} online={true} />)
    })

    expect(container.textContent).toContain('Account limits are not shared by this Mac yet')
    expect(container.querySelector('.limits-refresh-button')).toBeNull()
  })

  it('disables refresh when Mac is offline', async () => {
    const limits: RemoteAccountLimits = {
      canRefresh: true,
      providers: [{
        id: 'codex',
        name: 'Codex',
        connected: true,
        authenticated: true,
        fetchedAt: '2026-12-29T12:00:00Z',
        buckets: [],
      }],
    }
    const engine = makeEngine(sent)
    await act(async () => {
      root.render(<LimitsPage engine={engine} device={makeDevice(limits)} online={false} />)
    })

    const refreshBtn = container.querySelector<HTMLButtonElement>('.limits-refresh-button')!
    expect(refreshBtn.disabled).toBe(true)
  })
})
