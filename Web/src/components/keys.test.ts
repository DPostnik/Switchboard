import { afterEach, describe, expect, it, vi } from 'vitest'
import type { KeyboardEvent } from 'react'
import { shouldSubmitOnEnter, submitOnEnter } from './keys'

describe('shouldSubmitOnEnter', () => {
  it('submits on plain Enter on desktop pointers and inserts newline with modifiers or IME', () => {
    expect(shouldSubmitOnEnter({ key: 'Enter' }, false)).toBe(true)
    expect(shouldSubmitOnEnter({ key: 'Enter', metaKey: true }, false)).toBe(true)
    expect(shouldSubmitOnEnter({ key: 'Enter', ctrlKey: true }, false)).toBe(true)
    expect(shouldSubmitOnEnter({ key: 'Enter', shiftKey: true }, false)).toBe(false)
    expect(shouldSubmitOnEnter({ key: 'Enter', altKey: true }, false)).toBe(false)
    expect(shouldSubmitOnEnter({ key: 'Enter', nativeEvent: { isComposing: true } }, false)).toBe(false)
    expect(shouldSubmitOnEnter({ key: 'Enter', isComposing: true }, false)).toBe(false)
    expect(shouldSubmitOnEnter({ key: 'a' }, false)).toBe(false)
  })

  it('inserts a newline on plain Enter on mobile coarse-pointer keyboards', () => {
    expect(shouldSubmitOnEnter({ key: 'Enter' }, true)).toBe(false)
    expect(shouldSubmitOnEnter({ key: 'Enter', shiftKey: true }, true)).toBe(false)
    expect(shouldSubmitOnEnter({ key: 'Enter', altKey: true }, true)).toBe(false)
    expect(shouldSubmitOnEnter({ key: 'Enter', nativeEvent: { isComposing: true } }, true)).toBe(false)
    // Hardware keyboards attached to touch devices can still submit with Cmd+Enter or Ctrl+Enter.
    expect(shouldSubmitOnEnter({ key: 'Enter', metaKey: true }, true)).toBe(true)
    expect(shouldSubmitOnEnter({ key: 'Enter', ctrlKey: true }, true)).toBe(true)
  })
})

describe('submitOnEnter', () => {
  const originalWindow = globalThis.window

  afterEach(() => {
    if (originalWindow === undefined) {
      delete (globalThis as { window?: unknown }).window
    } else {
      globalThis.window = originalWindow
    }
  })

  function setCoarsePointer(matches: boolean) {
    ;(globalThis as { window: unknown }).window = {
      matchMedia: (query: string) => ({ matches: query === '(pointer: coarse)' ? matches : false }),
    }
  }

  function makeEvent() {
    const preventDefault = vi.fn()
    const requestSubmit = vi.fn()
    const event = {
      key: 'Enter',
      shiftKey: false,
      altKey: false,
      ctrlKey: false,
      metaKey: false,
      nativeEvent: { isComposing: false },
      preventDefault,
      currentTarget: { form: { requestSubmit } },
    } as unknown as KeyboardEvent<HTMLTextAreaElement>
    return { event, preventDefault, requestSubmit }
  }

  it('submits the enclosing form on desktop Enter', () => {
    setCoarsePointer(false)
    const { event, preventDefault, requestSubmit } = makeEvent()
    submitOnEnter(event)
    expect(preventDefault).toHaveBeenCalledOnce()
    expect(requestSubmit).toHaveBeenCalledOnce()
  })

  it('does not prevent newline or submit on mobile Enter', () => {
    setCoarsePointer(true)
    const { event, preventDefault, requestSubmit } = makeEvent()
    submitOnEnter(event)
    expect(preventDefault).not.toHaveBeenCalled()
    expect(requestSubmit).not.toHaveBeenCalled()
  })
})
