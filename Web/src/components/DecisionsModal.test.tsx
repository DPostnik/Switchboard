// @vitest-environment happy-dom
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { readFileSync } from 'node:fs'
import { afterEach, beforeEach, describe, expect, it } from 'vitest'
import { setLanguage } from '../i18n'
import type { RemoteBacklogDetail, RemoteDevice, RemoteProject } from '../protocol/types'
import { DecisionsModal } from './DecisionsModal'
import type { EngineLike } from './engineLike'
import type { OverviewItem } from './OverviewCards'

const project: RemoteProject = { id: '33333333-3333-4333-8333-333333333333', name: 'Shop' }
const device: RemoteDevice = { id: 'mac', owner: 'o', name: 'Mac', seen: '', revision: 1, projects: [project.id], snapshot: { version: 1, chats: [], projects: [project] } }
const detail: RemoteBacklogDetail = { project: project.id, item: 'one', sourceText: 'The whole task\n'.repeat(60), predictedFiles: ['a.swift', 'guarded.swift'], protectedFiles: ['guarded.swift'] }

describe('the expanded card of the review', () => {
  let root: Root, container: HTMLElement, style: HTMLStyleElement
  const render = (patch: Partial<OverviewItem>, source: RemoteBacklogDetail | null = null) => act(async () => {
    const item: OverviewItem = { key: 'one', category: 'decisions', kind: 'Decision', title: 'One', detail: 'Short', project, actions: () => <button type="button">Approve</button>, ...patch }
    const engine = { fetchBacklogDetail: async () => source } as unknown as EngineLike
    root.render(<DecisionsModal engine={engine} device={device} online title="Decisions" items={[item]} inline={false} now={0} onChat={() => {}} onClose={() => {}} />)
  })
  const dialog = () => document.querySelector<HTMLElement>('[role="dialog"]')!
  const toggle = () => dialog().querySelector<HTMLButtonElement>('.expand-details')

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    style = document.head.appendChild(document.createElement('style'))
    style.textContent = readFileSync('src/styles.css', 'utf8')
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })
  afterEach(() => { act(() => root.unmount()); container.remove(); style.remove(); setLanguage('en') })

  it.each([['en', 'Show full plan', 'Worker role'], ['ru', 'Полный план', 'Роль исполнителя']] as const)('shows the whole plan before the approval in %s', async (lang, label, role) => {
    setLanguage(lang)
    await render({
      fullDetail: 'The long description', workerRoleID: 'developer', affectedFiles: ['x.swift', 'y.swift'],
      planSteps: [{ title: 'First', instructions: 'Do this\nthen that', files: ['x.swift'] }, { title: 'Second', instructions: 'Finish', files: [] }],
    })
    expect([toggle()!.textContent, toggle()!.getAttribute('aria-expanded')]).toEqual([label, 'false'])
    expect(dialog().textContent).not.toContain('Do this')
    // The plan can be read before the buttons that approve it.
    expect(toggle()!.compareDocumentPosition(dialog().querySelector('.decision-actions')!) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
    await act(async () => toggle()!.click())
    expect(toggle()!.getAttribute('aria-expanded')).toBe('true')
    expect([...dialog().querySelectorAll('.briefing-plan-steps > li')].map((step) => step.textContent)).toEqual(['FirstDo this\nthen thatx.swift', 'SecondFinish'])
    for (const text of ['The long description', 'y.swift', `${role}: developer`]) expect(dialog().textContent).toContain(text)
    await act(async () => toggle()!.click())
    expect(dialog().querySelector('.decision-expanded')).toBeNull()
  })

  it.each([['en', 'Expand full details', 'protected'], ['ru', 'Подробнее', 'защищён']] as const)('unclips the source of a task and names each file once in %s', async (lang, label, mark) => {
    setLanguage(lang)
    await render({ source: { item: 'one', version: 'v1' }, affectedFiles: ['a.swift', 'extra.swift'] }, detail)
    const text = () => dialog().querySelector('.backlog-source .overview-card-body')!
    expect(text().textContent).toBe(detail.sourceText)
    expect(getComputedStyle(text()).maxHeight).toBe('320px')
    expect(toggle()!.textContent).toBe(label)
    await act(async () => toggle()!.click())
    expect(text().textContent).toBe(detail.sourceText)
    expect(getComputedStyle(text()).maxHeight).toBe('none')
    expect([...dialog().querySelectorAll('.backlog-files li')].map((file) => file.textContent)).toEqual(['extra.swift', 'a.swift', 'guarded.swift' + mark])
  })

  it('has no button when there is nothing more to show', async () => {
    await render({})
    expect(toggle()).toBeNull()
  })
})
