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

  it('tracks screen_view transitions with from:<prevScreen> and deduplicates identical views', () => {
    let now = 1_760_000_000_000
    const tracker = new UIActionTracker({ sessionID: 'sess-5', now: () => now })
    const projectID = '11111111-1111-1111-1111-111111111111'

    const first = tracker.recordScreenView(UIElementID.screenOverviewProjects, { project: projectID })
    expect(first?.screen).toBe(UIElementID.screenOverviewProjects)
    expect(first?.outcome).toBeUndefined()

    // Identical screen view is deduplicated (e.g. React re-render).
    now += 500
    const dup = tracker.recordScreenView(UIElementID.screenOverviewProjects, { project: projectID })
    expect(dup).toBeNull()

    // Navigating to Settings records outcome from:overview.projects.
    now += 1000
    const second = tracker.recordScreenView(UIElementID.screenSettings, { project: projectID })
    expect(second?.screen).toBe(UIElementID.screenSettings)
    expect(second?.outcome).toBe(`from:${UIElementID.screenOverviewProjects}`)
    expect(second?.durationMs).toBe(1500)

    // Subsequent clicks inherit the new screen.
    now += 400
    const click = tracker.record({ element: UIElementID.settingsThemeSelect, action: 'click', category: 'navigation', target: 'light' })
    expect(click.screen).toBe(UIElementID.screenSettings)
    expect(tracker.pendingCount()).toBe(3)
    tracker.dispose()
  })

  it('flags quick_back_navigation friction when navigating back within 5 seconds', () => {
    let now = 1_760_000_000_000
    const tracker = new UIActionTracker({ sessionID: 'sess-6', now: () => now })

    tracker.recordScreenView(UIElementID.screenChat, { chat: 'chat-1' })
    now += 2_000
    const quick = tracker.recordBackNavigation({ outcome: 'browser_back' })
    expect(quick.element).toBe(UIElementID.navBack)
    expect(quick.friction).toBe('quick_back_navigation')

    now += 6_000
    const normal = tracker.recordBackNavigation({ outcome: 'browser_back' })
    expect(normal.element).toBe(UIElementID.navBack)
    expect(normal.friction).toBeUndefined()
    tracker.dispose()
  })
})
