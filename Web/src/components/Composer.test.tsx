// @vitest-environment happy-dom
import { readFileSync } from 'node:fs'
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it } from 'vitest'
import { setLanguage } from '../i18n'
import { PreviewEngine } from '../preview/PreviewEngine'
import type { RemoteChat, RemoteDevice } from '../protocol/types'
import { Composer } from './Composer'

describe('Composer chips', () => {
  let container: HTMLElement
  let style: HTMLStyleElement
  let root: Root

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    setLanguage('en')
    style = document.head.appendChild(document.createElement('style'))
    style.textContent = readFileSync('src/styles.css', 'utf8')
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })

  afterEach(() => {
    act(() => root.unmount())
    container.remove()
    style.remove()
  })

  it.each([['editable', true], ['read-only', false]])('keeps the %s role and model in one row that never wraps', (_name, canEdit) => {
    const engine = new PreviewEngine()
    const state = engine.getState()
    const models = [{ id: 'opus', name: 'Opus 5.6', agent: 'claude', efforts: ['low', 'medium'], defaultEffort: 'medium' }]
    const roles = [{ id: 'developer', name: 'Developer' }, { id: 'routine-operator', name: 'Routine operator' }]
    const settings = {
      options: { model: 'opus', effort: 'medium', access: 'standard', role: 'routine-operator' },
      projectAccess: 'standard', projectRole: 'developer', canEdit, roles,
    } as RemoteChat['settings']
    const chat = { id: 'c', project: 'p', title: 'Chat', running: false, web: true, messages: [], approvals: [], settings } as unknown as RemoteChat
    const device: RemoteDevice = {
      ...state.devices[0]!,
      snapshot: { version: 1, projects: [{ id: 'p', name: 'Project', models, canUseWeb: true, supportsVerifyBuild: true }], chats: [chat] },
    }
    act(() => root.render(<Composer engine={engine} state={state} device={device} chat={chat} />))

    const pair = container.querySelector('.composer-chip-pair')!
    expect([...pair.children].map((item) => item.textContent)).toEqual(['Routine operator', 'Opus 5.6 · Medium'])
    expect(getComputedStyle(pair).display).toBe('flex')
    expect(getComputedStyle(pair).flexWrap).not.toBe('wrap')
    // The extra chip stays outside, so it can move to the next row on its own.
    expect(pair.nextElementSibling?.textContent).toBe('Skip verify build')
  })
})
