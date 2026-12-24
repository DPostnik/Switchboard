// @vitest-environment happy-dom
import { act } from 'react'
import { createRoot } from 'react-dom/client'
import { afterEach, describe, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import type { TranscriptMessage } from '../protocol/messages'
import {
  buildMinimapEntries,
  buildMinimapTicks,
  computeVisibleTickRange,
  formatMinimapCounter,
  formatMinimapPreview,
  maxTicksForHeight,
  tickIndexFromClientY,
} from './minimapModel'
import { ChatMinimap } from './ChatMinimap'

;(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true

function makeMessages(roles: Array<'user' | 'assistant'>, prefix = 'm'): TranscriptMessage[] {
  return roles.map((role, index) => ({
    id: `${prefix}-${index}`,
    role,
    text: `${role} message ${index}`,
    truncated: false,
    full: true,
  }))
}

describe('chatMinimap pure logic', () => {
  it('groups consecutive assistant messages into one entry targeting the final non-empty reply', () => {
    const messages: TranscriptMessage[] = [
      { id: 'u1', role: 'user', text: 'First prompt', truncated: false, full: true },
      { id: 'a1', role: 'assistant', text: 'Checking files…', truncated: false, full: true },
      { id: 'a2', role: 'assistant', text: '## Done\n- Updated minimap', truncated: false, full: true },
      { id: 'u2', role: 'user', text: 'Second prompt', truncated: false, full: true },
    ]
    const entries = buildMinimapEntries(messages, { user: 'You', assistant: 'Codex' })
    expect(entries).toHaveLength(3)
    expect(entries[0]).toMatchObject({ id: 'u1', isUser: true, speaker: 'You', messageIDs: ['u1'] })
    expect(entries[1]).toMatchObject({
      id: 'a2',
      isUser: false,
      speaker: 'Codex',
      preview: 'Done Updated minimap',
      messageIDs: ['a1', 'a2'],
    })
    expect(entries[2]).toMatchObject({ id: 'u2', isUser: true, messageIDs: ['u2'] })
  })

  it('caps and buckets long chats into contiguous ticks without gaps', () => {
    const roles: Array<'user' | 'assistant'> = Array.from({ length: 140 }, (_, i) => (i % 2 === 0 ? 'user' : 'assistant'))
    const entries = buildMinimapEntries(makeMessages(roles), { user: 'You', assistant: 'Claude' })
    expect(buildMinimapTicks(entries.slice(0, 1), 60)).toEqual([])
    expect(buildMinimapTicks(entries, 1)).toEqual([])

    const exact = buildMinimapTicks(entries.slice(0, 10), 60)
    expect(exact).toHaveLength(10)
    expect(exact.every((tick) => !tick.isBucketed)).toBe(true)

    const bucketed = buildMinimapTicks(entries, 28)
    expect(bucketed).toHaveLength(28)
    expect(bucketed.every((tick) => tick.isBucketed)).toBe(true)
    expect(bucketed[0]!.entryStart).toBe(0)
    expect(bucketed[bucketed.length - 1]!.entryEnd).toBe(139)
    expect(bucketed[bucketed.length - 1]!.targetID).toBe('m-139')
    for (let i = 1; i < bucketed.length; i += 1) {
      expect(bucketed[i]!.entryStart).toBe(bucketed[i - 1]!.entryEnd + 1)
    }
    expect(formatMinimapCounter(bucketed[0]!, 140)).toBe('1–5 / 140')
  })

  it('computes visible tick ranges, hit coordinates, and preview formatting', () => {
    const entries = buildMinimapEntries(makeMessages(['user', 'assistant', 'user', 'assistant']), {
      user: 'You',
      assistant: 'Codex',
    })
    const ticks = buildMinimapTicks(entries, 60)
    expect(computeVisibleTickRange(ticks, new Set(['m-1', 'm-2']))).toEqual({ start: 1, end: 2 })
    expect(computeVisibleTickRange(ticks, new Set())).toBeNull()

    expect(maxTicksForHeight(800)).toBe(60)
    expect(maxTicksForHeight(200)).toBe(18)
    expect(maxTicksForHeight(20)).toBe(0)

    expect(tickIndexFromClientY(105, 100, 10, 4, false)).toBe(0)
    expect(tickIndexFromClientY(125, 100, 10, 4, false)).toBe(2)
    expect(tickIndexFromClientY(95, 100, 10, 4, false)).toBeNull()
    expect(tickIndexFromClientY(95, 100, 10, 4, true)).toBe(0)
    expect(tickIndexFromClientY(999, 100, 10, 4, true)).toBe(3)

    const preview = formatMinimapPreview('```ts\nconst x = 1\n```\n> # Title\n- Point ' + 'word '.repeat(30), 40)
    expect(preview.startsWith('Title Point')).toBe(true)
    expect(preview.length).toBeLessThanOrEqual(40)
    expect(preview.endsWith('…')).toBe(true)
    expect(formatMinimapPreview('```\nlet x = 1\n\n  let   y\n```\n')).toBe('let x = 1 let y')
    expect(formatMinimapPreview(' \r\n\n')).toBe('')
    expect(formatMinimapPreview('One\r\n\r\n* two\tthree')).toBe('One two three')
    const start = 'word '.repeat(40)
    expect(formatMinimapPreview(start + '\n' + 'tail\n'.repeat(5000))).toBe(formatMinimapPreview(start))
    // Prose behind a code block is found within 64 more lines or 4,096 characters once the code fills the preview.
    const behindCode = (lines: number, width: number) =>
      '```\n' + 'x'.repeat(97) + '\n' + ('y'.repeat(width) + '\n').repeat(lines) + '```\nProse'
    expect(formatMinimapPreview(behindCode(60, 10))).toBe('Prose')
    expect(formatMinimapPreview(behindCode(64, 10))).toMatch(/^xxx/)
    expect(formatMinimapPreview(behindCode(1, 4000))).toBe('Prose')
    expect(formatMinimapPreview(behindCode(1, 5000))).toMatch(/^xxx/)
  })
})

describe('ChatMinimap component', () => {
  const mounted: Array<() => void> = []

  afterEach(() => {
    while (mounted.length > 0) mounted.pop()!()
    setLanguage('en')
  })

  it('renders localized ticks, highlights visible range, previews on hover, and jumps on click', () => {
    setLanguage('ru')
    const host = document.createElement('div')
    document.body.appendChild(host)
    const scroller = document.createElement('div')
    Object.defineProperty(scroller, 'clientWidth', { configurable: true, value: 1000 })
    Object.defineProperty(scroller, 'clientHeight', { configurable: true, value: 600 })
    scroller.getBoundingClientRect = () =>
      ({ top: 0, bottom: 600, left: 0, right: 1000, width: 1000, height: 600, x: 0, y: 0, toJSON: () => ({}) }) as DOMRect

    const messages = makeMessages(['user', 'assistant', 'user', 'assistant'])
    const tops = [0, 200, 700, 1000]
    messages.forEach((msg, index) => {
      const node = document.createElement('article')
      node.dataset.messageId = msg.id
      node.getBoundingClientRect = () =>
        ({
          top: tops[index]!,
          bottom: tops[index]! + 150,
          left: 0,
          right: 760,
          width: 760,
          height: 150,
          x: 0,
          y: tops[index]!,
          toJSON: () => ({}),
        }) as DOMRect
      scroller.appendChild(node)
    })
    host.appendChild(scroller)

    const mountPoint = document.createElement('div')
    host.appendChild(mountPoint)
    const onJump = vi.fn()
    const root = createRoot(mountPoint)
    mounted.push(() => {
      act(() => root.unmount())
      host.remove()
    })

    act(() => {
      root.render(
        <ChatMinimap
          scrollerRef={{ current: scroller }}
          messages={messages}
          author="Codex"
          lang="ru"
          onJump={onJump}
        />,
      )
    })

    const nav = mountPoint.querySelector('nav.chat-minimap')
    expect(nav?.getAttribute('aria-label')).toBe('Навигация по сообщениям чата')

    const buttons = mountPoint.querySelectorAll<HTMLButtonElement>('button.minimap-tick')
    expect(buttons).toHaveLength(4)
    // First two messages are inside 0..600 viewport; last two are below.
    expect(buttons[0]!.classList.contains('visible')).toBe(true)
    expect(buttons[1]!.classList.contains('visible')).toBe(true)
    expect(buttons[2]!.classList.contains('visible')).toBe(false)
    expect(buttons[3]!.classList.contains('visible')).toBe(false)

    // Keyboard activation jumps to target message.
    act(() => {
      buttons[3]!.click()
    })
    expect(onJump).toHaveBeenCalledWith('m-3', false)

    // Focus shows preview tooltip with speaker and counter.
    act(() => {
      buttons[2]!.focus()
    })
    const preview = mountPoint.querySelector('.minimap-preview')
    expect(preview?.textContent).toContain('Ты · 3 / 4')
    expect(preview?.textContent).toContain('user message 2')
  })

  it('follows prose behind a streamed code block and hides the preview when a drag ends outside', () => {
    const host = document.createElement('div')
    document.body.appendChild(host)
    const scroller = document.createElement('div')
    Object.defineProperty(scroller, 'clientWidth', { configurable: true, value: 1000 })
    Object.defineProperty(scroller, 'clientHeight', { configurable: true, value: 600 })
    const mountPoint = document.createElement('div')
    host.append(scroller, mountPoint)
    const root = createRoot(mountPoint)
    mounted.push(() => {
      act(() => root.unmount())
      host.remove()
    })
    const scrollerRef = { current: scroller }
    const onJump = vi.fn()
    const render = (text: string) => {
      const messages = makeMessages(['user', 'assistant'])
      messages[1]!.text = text
      act(() => {
        root.render(<ChatMinimap scrollerRef={scrollerRef} messages={messages} author="Codex" lang="en" onJump={onJump} />)
      })
    }
    const code = '```\n' + 'x'.repeat(200) + '\n```\n'
    render(code)
    render(code + 'Prose')
    const label = mountPoint.querySelectorAll('button.minimap-tick')[1]!.getAttribute('aria-label')
    expect(label).toContain('Codex: Prose')

    const box = { top: 0, bottom: 36, left: 0, right: 26, width: 26, height: 36, x: 0, y: 0, toJSON: () => ({}) } as DOMRect
    const nav = mountPoint.querySelector<HTMLElement>('nav.chat-minimap')!
    const list = mountPoint.querySelector<HTMLElement>('.minimap-ticks')!
    nav.getBoundingClientRect = () => box
    list.getBoundingClientRect = () => box
    const fire = (type: string, clientX: number, clientY: number) =>
      act(() => {
        list.dispatchEvent(new PointerEvent(type, { bubbles: true, button: 0, clientX, clientY, pointerId: 1 }))
      })
    const preview = () => mountPoint.querySelector('.minimap-preview')
    for (const [type, x, y, open] of [
      ['pointerup', 10, 12, true],
      ['pointerup', 200, 12, false],
      ['pointerup', 10, 300, false],
      ['pointercancel', 10, 12, false],
    ] as const) {
      fire('pointerdown', 10, 12)
      expect(preview()).not.toBeNull()
      fire(type, x, y)
      expect(preview() !== null).toBe(open)
    }
  })

  it('hides on narrow viewports where left margin is unavailable', () => {
    const host = document.createElement('div')
    document.body.appendChild(host)
    const scroller = document.createElement('div')
    Object.defineProperty(scroller, 'clientWidth', { configurable: true, value: 600 })
    Object.defineProperty(scroller, 'clientHeight', { configurable: true, value: 600 })
    host.appendChild(scroller)

    const mountPoint = document.createElement('div')
    host.appendChild(mountPoint)
    const root = createRoot(mountPoint)
    mounted.push(() => {
      act(() => root.unmount())
      host.remove()
    })

    act(() => {
      root.render(
        <ChatMinimap
          scrollerRef={{ current: scroller }}
          messages={makeMessages(['user', 'assistant', 'user'])}
          author="Codex"
          lang="en"
          onJump={() => {}}
        />,
      )
    })

    expect(mountPoint.querySelector('nav.chat-minimap')).toBeNull()
  })
})
