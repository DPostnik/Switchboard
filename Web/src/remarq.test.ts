// @vitest-environment happy-dom
import { act, createElement } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { setLanguage } from './i18n'
import { SettingsPage } from './components/SettingsPage'
import type { ThemeController } from './components/theme'
import { isRemarqEnabled, remarqEnabled, setRemarqEnabled, startRemarq } from './remarq'

const initMock = vi.fn(() => {
  if (document.querySelector('.remarq-toolbar')) return
  const bar = document.createElement('div')
  bar.className = 'remarq-toolbar'
  document.body.appendChild(bar)
})

const destroyMock = vi.fn(() => {
  document.querySelector('.remarq-toolbar')?.remove()
})

const speechCtor = vi.fn()

vi.mock('web-remarq', () => ({
  WebRemarq: {
    init: initMock,
    destroy: destroyMock,
  },
  WebSpeechAdapter: class {
    constructor(lang: string) {
      speechCtor(lang)
    }
  },
}))

const happyDOM = (window as unknown as { happyDOM: { setURL(url: string): void } }).happyDOM
const noop = () => {}
const theme: ThemeController = { preference: 'system', resolved: 'swiss-zinc', isDark: false, setPreference: noop }

describe('remarqEnabled', () => {
  beforeEach(() => localStorage.clear())

  it('is off by default and for unknown values', () => {
    expect(remarqEnabled('')).toBe(false)
    expect(remarqEnabled('?remarq=yes')).toBe(false)
  })

  it('stays on after `?remarq=1` until `?remarq=0`', () => {
    expect(remarqEnabled('?remarq=1')).toBe(true)
    expect(remarqEnabled('')).toBe(true)
    expect(remarqEnabled('?remarq=0')).toBe(false)
    expect(remarqEnabled('')).toBe(false)
  })
})

describe('setRemarqEnabled and URL sync', () => {
  beforeEach(() => {
    localStorage.clear()
    document.body.innerHTML = ''
    initMock.mockClear()
    destroyMock.mockClear()
    speechCtor.mockClear()
    happyDOM.setURL('http://localhost/')
  })

  it('mounts and removes the toolbar without deleting saved annotations', async () => {
    localStorage.setItem('remarq:annotations', JSON.stringify({ version: 1, annotations: [{ id: 'a1', comment: 'keep me' }] }))

    expect(isRemarqEnabled()).toBe(false)
    await setRemarqEnabled(true)

    expect(isRemarqEnabled()).toBe(true)
    expect(initMock).toHaveBeenCalledTimes(1)
    expect(speechCtor).toHaveBeenCalledWith('ru-RU')
    const bar = document.querySelector<HTMLElement>('.remarq-toolbar')
    expect(bar).not.toBeNull()
    expect(bar!.style.bottom).toBe('200px')

    await setRemarqEnabled(false)

    expect(isRemarqEnabled()).toBe(false)
    expect(destroyMock).toHaveBeenCalledTimes(1)
    expect(document.querySelector('.remarq-toolbar')).toBeNull()
    expect(localStorage.getItem('remarq:annotations')).toContain('keep me')
  })

  it('clears the remarq URL parameter when toggled so reloads keep the switch choice', async () => {
    happyDOM.setURL('http://localhost/?preview=1&remarq=1#/settings')
    await startRemarq()
    expect(isRemarqEnabled()).toBe(true)
    expect(document.querySelector('.remarq-toolbar')).not.toBeNull()

    await setRemarqEnabled(false)
    expect(location.search).toBe('?preview=1')
    expect(location.hash).toBe('#/settings')
    expect(remarqEnabled(location.search)).toBe(false)

    happyDOM.setURL('http://localhost/?remarq=0#/settings')
    expect(remarqEnabled(location.search)).toBe(false)

    await setRemarqEnabled(true)
    expect(location.search).toBe('')
    expect(location.hash).toBe('#/settings')
    expect(remarqEnabled(location.search)).toBe(true)
  })
})

describe('SettingsPage WebRemarq switch', () => {
  let host: HTMLElement
  let root: Root

  beforeEach(() => {
    ;(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    localStorage.clear()
    document.body.innerHTML = ''
    initMock.mockClear()
    destroyMock.mockClear()
    happyDOM.setURL('http://localhost/#/settings')
    host = document.body.appendChild(document.createElement('div'))
    root = createRoot(host)
  })

  afterEach(() => {
    act(() => root.unmount())
    host.remove()
  })

  it('renders RU and EN labels and toggles WebRemarq on and off', async () => {
    setLanguage('ru')
    act(() => root.render(createElement(SettingsPage, {
      lang: 'ru', theme, connection: 'connected', error: null, device: undefined, devices: [], online: true,
      onChooseDevice: noop, onToggleLanguage: noop, onSignOut: noop,
    })))

    expect(host.textContent).toContain('Инструменты')
    expect(host.textContent).toContain('Панель WebRemarq')
    expect(host.textContent).toContain('Разметка интерфейса в этом браузере')

    const toggle = host.querySelector<HTMLButtonElement>('button[role="switch"][aria-label="Панель WebRemarq"]')
    expect(toggle).not.toBeNull()
    expect(toggle!.getAttribute('aria-checked')).toBe('false')

    await act(async () => {
      toggle!.click()
      await Promise.resolve()
    })
    expect(toggle!.getAttribute('aria-checked')).toBe('true')
    expect(document.querySelector('.remarq-toolbar')).not.toBeNull()

    setLanguage('en')
    act(() => root.render(createElement(SettingsPage, {
      lang: 'en', theme, connection: 'connected', error: null, device: undefined, devices: [], online: true,
      onChooseDevice: noop, onToggleLanguage: noop, onSignOut: noop,
    })))
    expect(host.textContent).toContain('Tools')
    expect(host.textContent).toContain('WebRemarq overlay')
    expect(host.textContent).toContain('Design feedback in this browser')

    const toggleEn = host.querySelector<HTMLButtonElement>('button[role="switch"][aria-label="WebRemarq overlay"]')
    expect(toggleEn).not.toBeNull()
    await act(async () => {
      toggleEn!.click()
      await Promise.resolve()
    })
    expect(toggleEn!.getAttribute('aria-checked')).toBe('false')
    expect(document.querySelector('.remarq-toolbar')).toBeNull()
  })
})
