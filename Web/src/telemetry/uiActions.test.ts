import { describe, expect, it, vi } from 'vitest'
import { UIActionTracker, UIElementID, type RemoteUIActionEvent } from './uiActions'

describe('UIActionTracker', () => {
  it('computes inter-action duration and detects repeated click friction', () => {
    let now = 1_760_000_000_000
    const tracker = new UIActionTracker({ sessionID: 'sess-1', now: () => now })

    const e1 = tracker.record({
      screen: UIElementID.screenOverviewProjects,
      element: UIElementID.navScreenView,
      action: 'screen_view',
      category: 'navigation',
    })
    expect(e1.durationMs).toBeUndefined()
    expect(e1.friction).toBeUndefined()

    now += 1500
    const e2 = tracker.record({
      element: UIElementID.overviewCardAction,
      action: 'click',
      category: 'card',
      target: 'card-1:run',
    })
    expect(e2.screen).toBe(UIElementID.screenOverviewProjects)
    expect(e2.durationMs).toBe(1500)
    expect(e2.friction).toBeUndefined()

    now += 800
    const e3 = tracker.record({
      element: UIElementID.overviewCardAction,
      action: 'click',
      category: 'card',
      target: 'card-1:run',
    })
    expect(e3.durationMs).toBe(800)
    expect(e3.friction).toBe('repeated_click')
  })

  it('sanitizes fields and drops invalid project UUIDs', () => {
    const tracker = new UIActionTracker({ sessionID: 'sess-2' })
    const event = tracker.record({
      screen: 'chat\n\tsecret',
      element: 'x'.repeat(200),
      action: 'click',
      category: 'chat',
      project: 'not-a-uuid',
      target: 'line1\nline2',
    })
    expect(event.screen).toBe('chatsecret')
    expect(event.element.length).toBe(128)
    expect(event.project).toBeUndefined()
    expect(event.target).toBe('line1line2')
  })

  it('batches and flushes to attached sender without throwing on failure', () => {
    const sent: Array<{ session: string; batch: RemoteUIActionEvent[] }> = []
    const tracker = new UIActionTracker({ sessionID: 'sess-3' })
    tracker.attach((session, batch) => {
      sent.push({ session, batch })
      return Promise.reject(new Error('offline'))
    })

    tracker.record({ element: UIElementID.chatSend, action: 'submit', category: 'chat' })
    tracker.record({ element: UIElementID.chatInterrupt, action: 'cancel', category: 'chat', friction: 'turn_interrupted' })
    expect(tracker.pendingCount()).toBe(2)

    tracker.flush()
    expect(tracker.pendingCount()).toBe(0)
    expect(sent).toHaveLength(1)
    expect(sent[0].session).toBe('sess-3')
    expect(sent[0].batch).toHaveLength(2)
    tracker.dispose()
  })

  it('auto-flushes at 20 events and caps buffer at 100 when detached', () => {
    const tracker = new UIActionTracker({ sessionID: 'sess-4' })
    for (let i = 0; i < 120; i++) {
      tracker.record({ element: `el.${i}`, action: 'click', category: 'card' })
    }
    expect(tracker.pendingCount()).toBe(100)

    const sender = vi.fn()
    tracker.attach(sender)
    tracker.flush()
    expect(sender).toHaveBeenCalledTimes(1)
    expect(sender.mock.calls[0][1]).toHaveLength(50)
    expect(tracker.pendingCount()).toBe(50)
    tracker.dispose()
  })
})
