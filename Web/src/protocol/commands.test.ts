import { describe, expect, it } from 'vitest'
import { classifyInsert } from './api'
import { InvalidAnswerError, InvalidCommandError, allowChatDecision, allowTurnDecision, attentionChatPrefix, attentionResolvePrefix, chatReadPrefix, commandRow, commands, createsChat, crossReviewDismissPrefix, handoffCommandProposalID, handoffDismissPrefix, handoffLaunchPrefix, invalidBackupField, isAttentionControlText, isChatReadControlText, isCrossReviewDismissControlText, isHandoffControlText, isHandoffDismissText, isHandoffLaunchText, isProgressRefreshControlText, isQueueControlText, isUUID, progressRefreshPrefix, projectSettingsDecision, validateAnswers, validateCommand } from './commands'
import type { RemoteBackupConfig, RemoteCommand, RemoteInteraction } from './types'
import { assistantModeTarget, assistantRedoTarget } from './directTransport'

const base = { owner: '6f1c2a3b-0000-4000-8000-000000000001', device: '0a1b2c3d-1111-4222-8333-444455556666', project: 'A1B2C3D4-0000-4000-8000-0000000000AA' }
const approval = '11111111-2222-4333-8444-555555555555'

function invalid(command: RemoteCommand) {
  expect(() => validateCommand(command)).toThrow(InvalidCommandError)
}

describe('command construction', () => {
  it('creates a web chat whose ID is the command ID', () => {
    const command = commands.create(base, 'Hello', { model: 'gpt-5', role: 'developer' })
    expect(isUUID(command.id)).toBe(true)
    expect(command.id).toBe(command.id.toLowerCase())
    expect(command.chat).toBe('web:' + command.id)
    expect(command.kind).toBe('create')
    expect(command.status).toBe('pending')
    expect(command.settings).toEqual({ options: { model: 'gpt-5', role: 'developer' } })
    expect(createsChat(command)).toBe(true)
    validateCommand(command)
  })

  it('omits an empty role from create settings', () => {
    const command = commands.create(base, 'Hello', { model: 'claude-opus', role: null })
    expect(command.settings).toEqual({ options: { model: 'claude-opus' } })
  })

  it('builds a search chat with no settings', () => {
    const command = commands.search(base, 'the Vercel deploy chat')
    expect(command.chat).toBe('web:' + command.id)
    expect(command.kind).toBe('search')
    expect(command.settings).toBeUndefined()
    validateCommand(command)
  })

  it('restores an existing chat with empty text', () => {
    const command = commands.restore(base, '019a7b2c-desktop-chat')
    expect(command).toMatchObject({ kind: 'restore', chat: '019a7b2c-desktop-chat', text: '' })
    validateCommand(command)
  })

  it('omits null fields from the inserted row', () => {
    const row = commandRow(commands.send(base, 'web:x', 'hi', null))
    expect(Object.keys(row).sort()).toEqual(['chat', 'device', 'id', 'kind', 'owner', 'project', 'status', 'text'])
    const stop = commandRow(commands.stop(base, 'web:x', 'turn-1'))
    expect(stop.turn).toBe('turn-1')
    expect('approval' in stop).toBe(false)
  })

  it('generates a new ID for every command', () => {
    expect(commands.send(base, 'c', 'a').id).not.toBe(commands.send(base, 'c', 'a').id)
  })
})

describe('command validation mirrors RemoteCommand.validate()', () => {
  it('accepts the phone kinds', () => {
    validateCommand(commands.send(base, 'web:a', 'hello', 'turn'))
    validateCommand(commands.stop(base, 'web:a', 'turn'))
    validateCommand(commands.allow(base, 'web:a', approval))
    const settingsAllow = commands.allow(base, 'web:a', approval, null, projectSettingsDecision)
    expect(settingsAllow.text).toBe('project-settings')
    validateCommand(settingsAllow)
    const turnAllow = commands.allow(base, 'web:a', approval, 'turn', allowTurnDecision)
    expect(turnAllow.text).toBe('allow-turn')
    validateCommand(turnAllow)
    const chatAllow = commands.allow(base, 'web:a', approval, 'turn', allowChatDecision)
    expect(chatAllow.text).toBe('allow-chat')
    validateCommand(chatAllow)
    validateCommand(commands.deny(base, 'web:a', approval))
    validateCommand(commands.queue(base, 'web:a', 'next'))
    validateCommand(commands.interrupt(base, 'web:a', 'turn-7', 'now'))
    const promoted = commands.interruptQueued(base, 'web:a', 'turn-7', 'q-1')
    expect(promoted.kind).toBe('interrupt')
    expect(promoted.text).toBe('queue-promote:q-1')
    validateCommand(promoted)
    const edited = commands.editQueued(base, 'web:a', 'q-1', 'Updated text')
    expect(edited.kind).toBe('queue')
    expect(edited.text).toBe('queue-edit:q-1\nUpdated text')
    validateCommand(edited)
    const editedFull = commands.editQueued(base, 'web:a', 'q-1', 'Two\nlines', 'abc123')
    expect(editedFull).toMatchObject({ kind: 'queue', text: 'queue-edit-v2:q-1\nabc123\nTwo\nlines' })
    const sentNow = commands.sendQueuedNow(base, 'web:a', 'q-1')
    expect(sentNow).toMatchObject({ kind: 'queue', text: 'queue-send-now:q-1' })
    const sentAll = commands.sendAllQueuedNow(base, 'web:a')
    expect(sentAll).toMatchObject({ kind: 'queue', text: 'queue-send-all-now' })
    const promotedAll = commands.interruptAllQueued(base, 'web:a', 'turn-7')
    expect(promotedAll).toMatchObject({ kind: 'interrupt', text: 'queue-promote-all', turn: 'turn-7' })
    for (const command of [editedFull, sentNow, sentAll, promotedAll]) {
      validateCommand(command)
      expect(isQueueControlText(command.text)).toBe(true)
    }
    expect(isQueueControlText('queue-promote-all fails for me')).toBe(false)
    const removed = commands.removeQueued(base, 'web:a', 'q-1')
    expect(removed.kind).toBe('queue')
    expect(removed.text).toBe('queue-remove:q-1')
    validateCommand(removed)
    const keepActive = commands.setKeepActive(base, 'web:a', true)
    expect(keepActive.kind).toBe('queue')
    expect(keepActive.text).toBe('chat-keep-active:1')
    validateCommand(keepActive)
    const unkeep = commands.setKeepActive(base, 'web:a', false)
    expect(unkeep.text).toBe('chat-keep-active:0')
    validateCommand(unkeep)
    const pin = commands.setPinned(base, 'web:a', true)
    expect(pin.kind).toBe('queue')
    expect(pin.text).toBe('chat-pin:1')
    validateCommand(pin)
    validateCommand(commands.answer(base, 'web:a', approval, { q1: 'Yes' }))
  })

  it('rejects empty messages, bad identities and oversize text', () => {
    invalid(commands.send(base, 'web:a', '   '))
    invalid(commands.queue(base, 'web:a', ''))
    invalid(commands.search(base, ' '))
    invalid(commands.send({ ...base, project: 'not-a-uuid' }, 'web:a', 'hi'))
    invalid(commands.send({ ...base, device: 'mac' }, 'web:a', 'hi'))
    invalid(commands.send(base, '', 'hi'))
    invalid(commands.send(base, 'x'.repeat(501), 'hi'))
    invalid(commands.send(base, 'web:a', 'я'.repeat(500_001)))
    validateCommand(commands.send(base, 'web:a', 'я'.repeat(500_000)))
    invalid({ ...commands.send(base, 'web:a', 'hi'), kind: 'delete' })
    invalid({ ...commands.send(base, 'web:a', 'hi'), status: 'claimed' })
  })

  it('requires a UUID approval for allow, deny and answer', () => {
    invalid(commands.allow(base, 'web:a', 'nope'))
    invalid(commands.deny(base, 'web:a', ''))
    invalid(commands.answer(base, 'web:a', 'nope', { a: 'b' }))
  })

  it('requires a turn for interrupt and no approval for queue or interrupt', () => {
    invalid(commands.interrupt(base, 'web:a', '', 'now'))
    invalid({ ...commands.queue(base, 'web:a', 'x'), approval })
    invalid(commands.stop(base, 'web:a', 't'.repeat(501)))
  })

  it('checks answers', () => {
    invalid({ ...commands.answer(base, 'web:a', approval, { a: 'b' }), text: 'x' })
    invalid({ ...commands.answer(base, 'web:a', approval, { a: 'b' }), turn: 't' })
    const many = Object.fromEntries(Array.from({ length: 9 }, (_, index) => ['q' + index, 'a']))
    invalid(commands.answer(base, 'web:a', approval, many))
    invalid(commands.answer(base, 'web:a', approval, { '': 'a' }))
    invalid(commands.answer(base, 'web:a', approval, { q: 'x'.repeat(8001) }))
    const big = Object.fromEntries(Array.from({ length: 4 }, (_, index) => ['q' + index, 'x'.repeat(7000)]))
    invalid(commands.answer(base, 'web:a', approval, big))
    invalid({ ...commands.send(base, 'web:a', 'hi'), answers: { a: 'b' } })
  })

  it('checks create settings and the reserved chat ID', () => {
    const command = commands.create(base, 'Hello', { model: 'm', effort: 'high' })
    expect(command.settings?.options.effort).toBe('high')
    validateCommand(command)
    invalid({ ...command, chat: 'web:other' })
    invalid({ ...command, settings: null })
    invalid({ ...command, settings: { options: { model: '' } } })
    invalid({ ...command, settings: { options: { model: 'm', effort: '' } } })
    invalid({ ...command, settings: { options: { model: 'm', effort: 'x'.repeat(65) } } })
    const seen = { options: { model: 'm', effort: 'medium' }, projectAccess: 'standard' as const, canEdit: true }
    const sameEffort = commands.configure(base, 'web:a', { model: 'n', effort: 'medium' }, seen)
    expect(sameEffort.settings?.options.effort).toBeUndefined()
    expect(sameEffort.settings?.expected?.effort).toBeUndefined()
    const changedEffort = commands.configure(base, 'web:a', { model: 'm', effort: 'high' }, seen)
    validateCommand(changedEffort)
    expect(changedEffort.settings?.options.effort).toBe('high')
    expect(changedEffort.settings?.expected?.effort).toBe('medium')
    invalid({ ...command, settings: { options: { model: 'm', role: '' } } })
    invalid({ ...command, settings: { options: { model: 'x'.repeat(201) } } })
    invalid({ ...command, settings: { options: { model: 'm' }, expected: { model: 'm' } } })
    invalid({ ...command, turn: 't' })
    validateCommand({ ...command, chat: 'mobile:' + command.id })
    invalid({ ...commands.send(base, 'web:a', 'hi'), settings: { options: { model: 'm' } } })
  })

  it('builds and validates configure commands matching RemoteCommand.configure', () => {
    const expected = {
      options: { model: 'gpt-5', access: 'standard' as const, role: 'developer', addOns: ['browser'] },
      projectAccess: 'standard' as const,
      canEdit: true,
      projectRole: 'developer',
      addOns: [{ id: 'browser', name: 'Browser' }],
    }
    const modelChange = commands.configure(base, 'web:a', { model: 'gpt-5-mini', access: 'standard', role: 'developer', addOns: ['browser'] }, expected)
    expect(modelChange.kind).toBe('configure')
    expect(modelChange.text).toBe('')
    expect(modelChange.settings).toEqual({
      options: { model: 'gpt-5-mini', access: 'standard', role: 'developer' },
      expected: { model: 'gpt-5', access: 'standard', role: 'developer' },
      expectedProjectAccess: 'standard',
    })
    validateCommand(modelChange)

    const addOnChange = commands.configure(base, 'web:a', { model: 'gpt-5', access: 'standard', role: 'developer', addOns: [] }, expected)
    expect(addOnChange.settings?.options.addOns).toEqual([])
    expect(addOnChange.settings?.expected?.addOns).toEqual(['browser'])
    validateCommand(addOnChange)

    const createdWithAddOns = commands.create(base, 'hello', { model: 'gpt-5', role: 'developer', addOns: ['mail', 'userChrome'] })
    expect(createdWithAddOns.settings?.options.addOns).toEqual(['mail', 'userChrome'])
    validateCommand(createdWithAddOns)
    const createdWithoutAddOns = commands.create(base, 'hello', { model: 'gpt-5', addOns: null })
    expect(createdWithoutAddOns.settings?.options.addOns).toBeUndefined()
    validateCommand(createdWithoutAddOns)
    invalid(commands.create(base, 'hello', { model: 'gpt-5', addOns: ['mail', 'mail'] }))

    invalid({ ...modelChange, text: 'extra' })
    invalid({ ...modelChange, settings: { options: { model: 'gpt-5-mini' }, expectedProjectAccess: 'standard' } })
  })

  it('checks search and restore shapes', () => {
    const search = commands.search(base, 'find')
    invalid({ ...search, chat: 'mobile:' + search.id })
    invalid({ ...search, chat: 'web:' + 'f'.repeat(8) })
    validateCommand({ ...search, text: 'ж'.repeat(2000) })
    invalid({ ...search, text: 'ж'.repeat(2001) })
    invalid({ ...commands.restore(base, 'chat'), text: 'x' })
    invalid({ ...commands.restore(base, 'chat'), approval })
    invalid(commands.restore(base, ''))
  })

  it('builds a run of a scheduled job as a control command and nothing else', () => {
    const command = commands.runJob(base, '5B1F2C1E-0000-4000-8000-000000000001')
    expect(command.kind).toBe('control')
    expect(command.chat).toBe('job:5b1f2c1e-0000-4000-8000-000000000001')
    expect(JSON.parse(command.text)).toEqual({ action: 'run_job', job: '5b1f2c1e-0000-4000-8000-000000000001' })
    validateCommand(command)

    invalid({ ...command, text: 'run_job' })
    invalid({ ...command, text: 'null' })
    invalid({ ...command, text: '{"action":"Run Job"}' })
    invalid({ ...command, turn: 'turn-1' })
  })

  it('builds the other routine actions, each in its own chat column', () => {
    const job = '5b1f2c1e-0000-4000-8000-000000000001', run = '6b1f2c1e-0000-4000-8000-000000000002'
    const built = [
      commands.toggleJob(base, job.toUpperCase(), false), commands.deleteJob(base, job.toUpperCase()),
      commands.stopJobRun(base, job.toUpperCase(), run.toUpperCase()), commands.checkJobQuota(base, job.toUpperCase(), run.toUpperCase()),
    ]
    expect(built.map(({ kind, chat, text }) => [kind, chat, JSON.parse(text)])).toEqual([
      ['control', 'job-toggle:' + job, { action: 'toggle_job', job, enabled: false }],
      ['control', 'job-delete:' + job, { action: 'delete_job', job }],
      ['control', 'job-stop:' + run, { action: 'stop_job_run', job, request: run }],
      ['control', 'job-quota:' + run, { action: 'check_job_quota', job, request: run }],
    ])
    for (const command of built) {
      validateCommand(command)
      const control = JSON.parse(command.text) as Record<string, unknown>
      invalid({ ...command, chat: 'job:' + job })
      invalid({ ...command, text: JSON.stringify({ ...control, job: 'no' }) })
      if (control.request) invalid({ ...command, text: JSON.stringify({ ...control, request: undefined }) })
    }
    invalid({ ...built[0]!, text: JSON.stringify({ action: 'toggle_job', job }) })
  })

  it('builds a card action with the card version the user saw', () => {
    const digest = 'a'.repeat(64)
    const send = commands.cardAction(base, 'R-0172', digest, 'send_reply', 'Hello')
    expect(send.chat).toBe('card:' + digest)
    expect(JSON.parse(send.text)).toEqual({ action: 'card_action', card: 'R-0172', digest, cardAction: 'send_reply', input: 'Hello' })
    expect(JSON.parse(commands.cardAction(base, 'R-0172', digest, 'dismiss', null).text)).not.toHaveProperty('input')
    const unlock = commands.unlockCard(base, digest, 'request-1')
    expect(JSON.parse(unlock.text)).toEqual({ action: 'unlock_card', digest, request: 'request-1' })
    for (const command of [send, unlock]) validateCommand(command)
  })

  it('builds and validates resolveAttention commands', () => {
    const attentionID = '55555555-6666-4777-8888-999999999999'
    const command = commands.resolveAttention(base, attentionID.toUpperCase())
    expect(command.kind).toBe('queue')
    expect(command.chat).toBe(attentionChatPrefix + attentionID)
    expect(command.text).toBe(attentionResolvePrefix + attentionID)
    expect(isAttentionControlText(command.text)).toBe(true)
    expect(isQueueControlText(command.text)).toBe(true)
    validateCommand(command)

    invalid({ ...command, chat: 'other-chat' })
    invalid({ ...command, text: attentionResolvePrefix + 'not-a-uuid' })
    invalid({ ...command, turn: 'turn-1' })
  })

  it('builds and validates refreshProgress commands', () => {
    const command = commands.refreshProgress(base, 'chat-ag-1', 'turn-42')
    expect(command.kind).toBe('queue')
    expect(command.chat).toBe('chat-ag-1')
    expect(command.text).toBe(progressRefreshPrefix + 'turn-42')
    expect(isProgressRefreshControlText(command.text)).toBe(true)
    expect(isQueueControlText(command.text)).toBe(true)
    validateCommand(command)

    invalid({ ...command, text: progressRefreshPrefix + '   ' })
    invalid({ ...command, text: progressRefreshPrefix + 'turn\n42' })
    invalid({ ...command, turn: 'turn-42' })
  })

  it('builds and validates markRead commands', () => {
    const command = commands.markRead(base, 'chat-1', 'turn:chat-1:turn-42')
    expect(command.kind).toBe('queue')
    expect(command.chat).toBe('chat-1')
    expect(command.text).toBe(chatReadPrefix + 'turn:chat-1:turn-42')
    expect(isChatReadControlText(command.text)).toBe(true)
    expect(isQueueControlText(command.text)).toBe(true)
    validateCommand(command)

    invalid({ ...command, text: chatReadPrefix + '   ' })
    invalid({ ...command, text: chatReadPrefix + 'turn\n42' })
    invalid({ ...command, text: chatReadPrefix + 'turn\u000042' })
    invalid({ ...command, text: chatReadPrefix + 'x'.repeat(513) })
    invalid({ ...command, turn: 'turn-42' })
  })

  it('builds and validates dismissCrossReview commands', () => {
    const command = commands.dismissCrossReview(base, 'chat-ag-1', 'review-uuid-1')
    expect(command.kind).toBe('queue')
    expect(command.chat).toBe('chat-ag-1')
    expect(command.text).toBe(crossReviewDismissPrefix + 'review-uuid-1')
    expect(isCrossReviewDismissControlText(command.text)).toBe(true)
    expect(isQueueControlText(command.text)).toBe(true)
    validateCommand(command)

    invalid({ ...command, text: crossReviewDismissPrefix + '   ' })
    invalid({ ...command, text: crossReviewDismissPrefix + 'id\n1' })
    invalid({ ...command, turn: 'turn-1' })
  })

  it('builds and validates handoff dismiss and launch commands', () => {
    const targetProject = '66666666-7777-4888-9999-aaaaaaaaaaaa'
    const dismiss = commands.dismissHandoff(base, 'chat-1', 'handoff_1-abc')
    expect(dismiss.kind).toBe('queue')
    expect(dismiss.text).toBe(handoffDismissPrefix + 'handoff_1-abc')
    expect(isHandoffDismissText(dismiss.text)).toBe(true)
    expect(isHandoffControlText(dismiss.text)).toBe(true)
    expect(isQueueControlText(dismiss.text)).toBe(true)
    expect(handoffCommandProposalID(dismiss)).toBe('handoff_1-abc')
    validateCommand(dismiss)

    invalid({ ...dismiss, text: handoffDismissPrefix + '../escape' })
    invalid({ ...dismiss, turn: 'turn-1' })

    const launch = commands.launchHandoff(base, 'chat-1', {
      id: 'handoff_1-abc',
      project: targetProject,
      agent: 'claude',
      role: 'developer',
      model: 'claude-sonnet-4-6',
      effort: 'high',
      title: 'Follow up',
      prompt: 'Implement feature',
      worktree: true,
    })
    const launchDefault = commands.launchHandoff(base, 'chat-1', {
      id: 'handoff_1-abc',
      project: targetProject,
      agent: 'claude',
      useDefaultModel: true,
      title: 'Follow up',
      prompt: 'Implement feature',
    })
    expect(launch.kind).toBe('queue')
    expect(launch.text.startsWith(handoffLaunchPrefix)).toBe(true)
    expect(isHandoffLaunchText(launch.text)).toBe(true)
    expect(isHandoffControlText(launch.text)).toBe(true)
    expect(isQueueControlText(launch.text)).toBe(true)
    expect(handoffCommandProposalID(launch)).toBe('handoff_1-abc')
    validateCommand(launch)
    validateCommand(launchDefault)

    invalid({ ...launch, text: handoffLaunchPrefix + '{bad-json' })
    invalid({ ...launch, text: handoffLaunchPrefix + JSON.stringify({ id: 'h1', project: 'not-a-uuid', agent: 'codex', title: 'T', prompt: 'P' }) })
    invalid({ ...launch, text: handoffLaunchPrefix + JSON.stringify({ id: 'h1', project: targetProject, agent: 'codex', title: '   ', prompt: 'P' }) })
    invalid({ ...launch, text: handoffLaunchPrefix + JSON.stringify({ id: 'h1', project: targetProject, agent: 'codex', title: 'T', prompt: 'x'.repeat(65_537) }) })
    invalid({ ...launch, text: handoffLaunchPrefix + JSON.stringify({ id: 'h1', project: targetProject, agent: 'codex', model: 'm', useDefaultModel: true, title: 'T', prompt: 'P' }) })
    invalid({ ...launch, text: handoffLaunchPrefix + JSON.stringify({ id: 'h1', project: targetProject, agent: 'codex', model: 'bad\nmodel', title: 'T', prompt: 'P' }) })
    invalid({ ...launch, text: handoffLaunchPrefix + JSON.stringify({ id: 'h1', project: targetProject, agent: 'codex', effort: 'x'.repeat(65), title: 'T', prompt: 'P' }) })
    invalid({ ...launch, turn: 'turn-1' })
  })
})

describe('insert outcome', () => {
  it('never treats an unknown outcome as not stored', () => {
    expect(classifyInsert(201)).toBe('stored')
    expect(classifyInsert(409)).toBe('stored')
    expect(classifyInsert(400)).toBe('notStored')
    expect(classifyInsert(403)).toBe('notStored')
    expect(classifyInsert(408)).toBe('uncertain')
    expect(classifyInsert(0)).toBe('uncertain')
    expect(classifyInsert(500)).toBe('uncertain')
    expect(classifyInsert(503)).toBe('uncertain')
  })
})

describe('answers mirror RemoteInteraction.validate(answers:)', () => {
  const questions: RemoteInteraction = {
    id: approval, kind: 'questions', canAnswer: true, canDecline: false,
    questions: [
      { id: 'color', text: 'Color?', options: [{ label: 'Red' }, { label: 'Blue' }], allowsOther: false, required: true },
      { id: 'note', text: 'Note?', options: [{ label: 'None' }], allowsOther: true, required: false },
    ],
  }

  it('accepts an option label and free text where allowed', () => {
    validateAnswers(questions, { color: 'Red', note: 'anything' })
    validateAnswers(questions, { color: 'Blue', note: '' })
  })

  it('needs every question of a questions request', () => {
    expect(() => validateAnswers(questions, { color: 'Red' })).toThrow(InvalidAnswerError)
  })

  it('rejects unknown keys, other text without allowsOther, blank required answers', () => {
    expect(() => validateAnswers(questions, { color: 'Red', note: '', extra: 'x' })).toThrow(InvalidAnswerError)
    expect(() => validateAnswers(questions, { color: 'Green', note: '' })).toThrow(InvalidAnswerError)
    expect(() => validateAnswers(questions, { color: '  ', note: '' })).toThrow(InvalidAnswerError)
  })

  it('lets a form leave optional fields out and refuses Mac-only requests', () => {
    const form: RemoteInteraction = { ...questions, kind: 'form' }
    validateAnswers(form, { color: 'Red' })
    expect(() => validateAnswers({ ...questions, canAnswer: false, macOnly: 'secret' }, { color: 'Red', note: '' })).toThrow(InvalidCommandError)
    expect(() => validateAnswers({ ...questions, kind: 'link' }, {})).toThrow(InvalidCommandError)
  })
})

describe('photo delivery', () => {
  const photo = { id: approval, data: btoa('\xff\xd8\xff\xd9') }
  it('preserves photo payloads in cloud rows, including photo-only messages', () => {
    for (const command of [commands.send(base, 'web:x', ''), commands.queue(base, 'web:x', ''), commands.interrupt(base, 'web:x', 'turn', '')]) {
      command.photos = [photo]
      validateCommand(command)
      expect(commandRow(command).photos).toEqual([photo])
    }
  })
  it('rejects malformed, oversized, duplicate and non-message attachments', () => {
    for (const photos of [[{ ...photo, data: 'broken' }], [{ ...photo, data: btoa('x'.repeat(524289)) }], [photo, photo]]) {
      invalid({ ...commands.send(base, 'c', 'hi'), photos })
    }
    invalid({ ...commands.stop(base, 'c'), photos: [photo] })
  })
})

describe('handoff plan commands', () => {
  const planID = '11111111-1111-4111-8111-111111111111'
  const stepID = '22222222-2222-4222-8222-222222222222'
  const digest = 'a'.repeat(64)

  it('builds and validates handoff-plan-auto, pause, cancel, and stage-next commands', () => {
    const enable = commands.handoffPlanAuto(base, 'chat-1', {
      planID, action: 'enable', planDigest: digest, agent: 'antigravity', model: 'gemini-4-neon', effort: 'high', openChat: true,
    })
    const reapproveDefault = commands.handoffPlanAuto(base, 'chat-1', {
      planID, action: 'reapprove', planDigest: digest, agent: 'claude', useDefaultModel: true, openChat: false,
    })
    const resume = commands.handoffPlanAuto(base, 'chat-1', { planID, action: 'resume', planDigest: digest })
    const disable = commands.handoffPlanAuto(base, 'chat-1', { planID, action: 'disable' })
    const pause = commands.handoffPlanPause(base, 'chat-1', planID)
    const cancel = commands.handoffPlanCancel(base, 'chat-1', planID)
    const stageNext = commands.handoffPlanStageNext(base, 'chat-1', { planID, stepID, summary: 'Done manually' })
    const stepConfig = commands.handoffPlanStepConfig(base, 'chat-1', {
      planID, stepID, model: 'gemini-4-neon', effort: 'high', roleAddOns: ['mail', 'userChrome'], skipVerifyBuild: true,
    })
    const perStepEnable = commands.handoffPlanAuto(base, 'chat-1', {
      planID, action: 'enable', planDigest: digest, agent: 'antigravity', useDefaultModel: true,
      stepSelections: [
        { stepID, agent: 'antigravity', model: 'gemini-4-neon', effort: 'high', roleAddOns: ['userChrome'], skipVerifyBuild: true },
      ],
    })
    const launchWithAddOns = commands.launchHandoff(base, 'chat-1', {
      id: 'hp-123', project: planID, agent: 'claude', title: 'Step 1', prompt: 'Do 1', roleAddOns: ['mail', 'userChrome'], skipVerifyBuild: true,
    })
    const skipVerifyChat = commands.setSkipVerifyBuild(base, 'chat-1', true)

    for (const command of [enable, reapproveDefault, resume, disable, pause, cancel, stageNext, stepConfig, perStepEnable, launchWithAddOns, skipVerifyChat]) {
      validateCommand(command)
      expect(isQueueControlText(command.text)).toBe(true)
    }
  })

  it('rejects malformed handoff-plan commands and missing digests', () => {
    invalid(commands.handoffPlanAuto(base, 'chat-1', { planID, action: 'enable', agent: 'claude' }))
    invalid(commands.handoffPlanAuto(base, 'chat-1', { planID, action: 'enable', planDigest: 'short', agent: 'claude' }))
    invalid(commands.handoffPlanAuto(base, 'chat-1', { planID, action: 'enable', planDigest: digest }))
    invalid(commands.handoffPlanAuto(base, 'chat-1', { planID, action: 'enable', planDigest: digest, agent: 'claude', model: 'm', useDefaultModel: true }))
    invalid(commands.handoffPlanAuto(base, 'chat-1', { planID, action: 'enable', planDigest: digest, agent: 'claude', effort: 'high', useDefaultModel: true }))
    invalid(commands.handoffPlanAuto(base, 'chat-1', { planID, action: 'enable', planDigest: digest, agent: 'claude', model: 'bad\0model' }))
    invalid(commands.handoffPlanAuto(base, 'chat-1', { planID, action: 'enable', planDigest: digest, agent: 'claude', effort: 'x'.repeat(65) }))
    invalid(commands.handoffPlanAuto(base, 'chat-1', { planID, action: 'enable', planDigest: digest, agent: 'claude', roleAddOns: ['unknown'] }))
    invalid(commands.handoffPlanAuto(base, 'chat-1', {
      planID, action: 'enable', planDigest: digest, agent: 'claude',
      stepSelections: [{ stepID, roleAddOns: ['bad'] }],
    }))
    invalid(commands.handoffPlanStepConfig(base, 'chat-1', { planID, stepID, model: 'm', useDefaultModel: true }))
    invalid(commands.handoffPlanStepConfig(base, 'chat-1', { planID, stepID, roleAddOns: ['mail'], inheritProjectAddOns: true }))
    invalid(commands.handoffPlanStepConfig(base, 'chat-1', { planID, stepID, roleAddOns: ['bogus'] }))
    invalid(commands.launchHandoff(base, 'chat-1', {
      id: 'hp-123', project: planID, agent: 'claude', title: 'Step 1', prompt: 'Do 1', roleAddOns: ['invalid'],
    }))
    invalid(commands.handoffPlanAuto(base, 'chat-1', { planID, action: 'resume' }))
    invalid(commands.handoffPlanAuto(base, 'chat-1', { planID, action: 'resume', planDigest: digest, model: 'm' }))
    invalid(commands.handoffPlanAuto(base, 'chat-1', { planID, action: 'disable', useDefaultModel: true }))
    invalid(commands.handoffPlanPause(base, 'chat-1', 'not-a-uuid'))
    invalid(commands.handoffPlanCancel(base, 'chat-1', 'not-a-uuid'))
    invalid(commands.handoffPlanStageNext(base, 'chat-1', { planID: 'bad', stepID }))
    invalid(commands.handoffPlanStageNext(base, 'chat-1', { planID, stepID, summary: 'x'.repeat(2049) }))
  })

  it.each([
    ['retry_queue', 'queue-retry:', commands.retryQueue],
    ['clear_queue', 'queue-clear:', commands.clearQueue],
    ['archive_chat', 'archive-chat:', commands.archiveChat],
    ['compact_chat', 'compact-chat:', commands.compactChat],
  ] as const)('validates %s against its chat column', (action, prefix, make) => {
    const command = make(base, 'chat-1')
    expect(command.kind).toBe('control')
    expect(command.chat).toBe(prefix + 'chat-1')
    expect(JSON.parse(command.text)).toEqual({ action, chat: 'chat-1' })
    validateCommand(command)
    invalid({ ...command, chat: 'chat-1' })
    invalid({ ...command, chat: prefix + 'chat-2' })
    invalid({ ...command, text: JSON.stringify({ action }) })
    invalid(make(base, ''))
  })

  it('names the project of set_project_hidden in lower case', () => {
    const mixed = { ...base, project: base.project.toUpperCase() }
    for (const hidden of [true, false]) {
      const command = commands.setProjectHidden(mixed, hidden)
      expect([command.kind, command.project, command.chat]).toEqual(['control', mixed.project, 'project-hidden:' + base.project.toLowerCase()])
      expect(JSON.parse(command.text)).toEqual({ action: 'set_project_hidden', hidden })
      validateCommand(command)
      invalid({ ...command, chat: 'project-hidden:other' })
      invalid({ ...command, text: JSON.stringify({ action: 'set_project_hidden' }) })
    }
  })

  it('validates set_default_model as the Mac does', () => {
    const column = 'default-model:' + base.project.toLowerCase()
    const command = commands.setDefaultModel(base, 'opus', 'high', true)
    expect([command.kind, command.chat]).toEqual(['control', column])
    expect(JSON.parse(command.text)).toEqual({ action: 'set_default_model', model: 'opus', effort: 'high', projectOnly: true })
    validateCommand(command)
    const everywhere = commands.setDefaultModel(base, 'm'.repeat(200), null, false)
    expect(JSON.parse(everywhere.text)).toEqual({ action: 'set_default_model', model: 'm'.repeat(200), projectOnly: false })
    validateCommand(everywhere)
    validateCommand(commands.setDefaultModel(base, 'opus', 'e'.repeat(64), true))
    invalid(commands.setDefaultModel(base, ' ', null, true))
    invalid(commands.setDefaultModel(base, 'ж'.repeat(101), null, true))
    invalid(commands.setDefaultModel(base, 'opus', 'e'.repeat(65), true))
    invalid({ ...command, chat: 'default-model:other' })
    invalid({ ...command, text: JSON.stringify({ action: 'set_default_model', model: 'opus' }) })
    invalid({ ...command, text: JSON.stringify({ action: 'set_default_model', projectOnly: true }) })
  })

  it('sends delete_chat only with a confirmation', () => {
    const command = commands.deleteChat(base, 'chat-1', true)
    expect([command.kind, command.chat]).toEqual(['control', 'delete-chat:chat-1'])
    expect(JSON.parse(command.text)).toEqual({ action: 'delete_chat', chat: 'chat-1', confirmed: true })
    validateCommand(command)
    invalid(commands.deleteChat(base, 'chat-1', false))
    invalid({ ...command, text: JSON.stringify({ action: 'delete_chat', chat: 'chat-1' }) })
    invalid({ ...command, chat: 'delete-chat:chat-2' })
    invalid({ ...command, chat: 'archive-chat:chat-1' })
  })

  it('validates presence_heartbeat and set_idle_takeover_opt_out control commands', () => {
    const hb = commands.presenceHeartbeat(base, 'chat-1', true)
    expect(hb.kind).toBe('control')
    expect(hb.chat).toBe('presence:chat-1')
    expect(JSON.parse(hb.text)).toEqual({ action: 'presence_heartbeat', chat: 'chat-1', typing: true })
    validateCommand(hb)

    const optOut = commands.setIdleTakeoverOptOut(base, 'chat-1', true)
    expect(optOut.kind).toBe('control')
    expect(optOut.chat).toBe('takeover-opt-out:chat-1')
    expect(JSON.parse(optOut.text)).toEqual({ action: 'set_idle_takeover_opt_out', chat: 'chat-1', disabled: true })
    validateCommand(optOut)

    const hide = commands.setHandoffHidden(base, 'chat-1', 'handoff_1-abc', true)
    expect(hide.kind).toBe('control')
    expect(hide.chat).toBe('handoff-hidden:handoff_1-abc')
    expect(JSON.parse(hide.text)).toEqual({ action: 'set_handoff_hidden', chat: 'chat-1', proposalID: 'handoff_1-abc', hidden: true })
    validateCommand(hide)
    invalid({ ...hide, chat: 'handoff-hidden:other' })
    invalid(commands.setHandoffHidden(base, 'chat-1', '../escape', true))
    invalid({ ...hide, text: JSON.stringify({ action: 'set_handoff_hidden', chat: '', proposalID: 'handoff_1-abc', hidden: true }) })
    invalid({ ...hide, text: JSON.stringify({ action: 'set_handoff_hidden', chat: 'chat-1', proposalID: 'handoff_1-abc', hidden: 'yes' }) })

    const uiBatch = commands.uiActions(base, 'web-sess-1', [{
      ts: 1760000000000,
      session: 'web-sess-1',
      screen: 'chat',
      element: 'chat.send',
      action: 'submit',
      category: 'chat',
    }])
    expect(uiBatch.kind).toBe('control')
    expect(uiBatch.chat).toBe('ui-actions:web-sess-1')
    expect(JSON.parse(uiBatch.text).action).toBe('ui_actions')
    validateCommand(uiBatch)

    const refreshAll = commands.refreshAccountLimits(base)
    expect(refreshAll.kind).toBe('control')
    expect(refreshAll.chat).toBe('account-limits:all')
    expect(JSON.parse(refreshAll.text)).toEqual({ action: 'refresh_account_limits' })
    validateCommand(refreshAll)

    const refreshClaude = commands.refreshAccountLimits(base, 'claude')
    expect(refreshClaude.kind).toBe('control')
    expect(refreshClaude.chat).toBe('account-limits:claude')
    expect(JSON.parse(refreshClaude.text)).toEqual({ action: 'refresh_account_limits', input: 'claude' })
    validateCommand(refreshClaude)

    invalid({ ...refreshClaude, chat: 'account-limits:codex' })
    invalid(commands.refreshAccountLimits(base, '../bad'))
  })
})

describe('backup commands', () => {
  const config: RemoteBackupConfig = {
    localEnabled: true, remoteEnabled: true, endpoint: 'https://account.r2.cloudflarestorage.com', bucket: 'my-backups', region: 'auto', prefix: 'switchboard-backups/', nightlyHour: 3,
  }

  it('builds run_backup_now', () => {
    const run = commands.runBackupNow(base)
    expect(run.kind).toBe('control')
    expect(run.chat).toBe('backup:now')
    expect(JSON.parse(run.text)).toEqual({ action: 'run_backup_now' })
    validateCommand(run)
    invalid({ ...run, chat: 'backup:config' })
    invalid({ ...run, text: JSON.stringify({ action: 'run_backup_now', backupConfig: config }) })
  })

  it('normalizes configure_backup like the Mac and sends the known fields only', () => {
    const typed = { ...config, endpoint: ' https://account.r2.cloudflarestorage.com/ ', bucket: ' my-backups ', region: ' ', prefix: '/mac', secretAccessKey: 'secret' }
    const configure = commands.configureBackup(base, typed)
    expect(configure.kind).toBe('control')
    expect(configure.chat).toBe('backup:config')
    expect(JSON.parse(configure.text)).toEqual({ action: 'configure_backup', backupConfig: { ...config, prefix: 'mac/' } })
    validateCommand(configure)
    invalid({ ...configure, chat: 'backup:now' })
    invalid({ ...configure, text: JSON.stringify({ action: 'configure_backup' }) })
    invalid({ ...configure, text: JSON.stringify({ action: 'configure_backup', backupConfig: { ...config, secretAccessKey: 'secret' } }) })
    invalid({ ...configure, text: JSON.stringify({ action: 'configure_backup', backupConfig: { ...config, nightlyHour: '3' } }) })
  })

  it('names the field that the Mac would refuse', () => {
    expect(invalidBackupField(config)).toBeNull()
    expect(invalidBackupField({ ...config, endpoint: 'https://s3.example.com:9000' })).toBeNull()
    expect(invalidBackupField({ ...config, remoteEnabled: false, endpoint: '', bucket: '' })).toBeNull()
    for (const nightlyHour of [-1, 24, 1.5, Number.NaN]) expect(invalidBackupField({ ...config, nightlyHour })).toBe('nightlyHour')
    for (const endpoint of ['', 'http://a.example.com', 'https://a.example.com/path', 'https://a.example.com?x=1', 'https://a.example.com#x', 'https://user:pass@a.example.com', 'https://*.example.com', 'https://localhost', 'https://a.example.com:0', 'https://a.example.com:70000']) {
      expect(invalidBackupField({ ...config, endpoint }), endpoint).toBe('endpoint')
    }
    expect(invalidBackupField({ ...config, remoteEnabled: false, endpoint: 'nope' })).toBe('endpoint')
    for (const bucket of ['', 'ab', 'Upper', 'a..b', '-abc', 'abc-', 'a'.repeat(64)]) expect(invalidBackupField({ ...config, bucket }), bucket).toBe('bucket')
    for (const region of ['US', 'a_b', 'a'.repeat(33)]) expect(invalidBackupField({ ...config, region }), region).toBe('region')
    for (const prefix of ['a/../b', 'a//b', 'папка', 'a b', 'a'.repeat(128)]) expect(invalidBackupField({ ...config, prefix }), prefix).toBe('prefix')
    invalid(commands.configureBackup(base, { ...config, nightlyHour: 24 }))
  })

  it('takes Google Drive without a bucket and never a secret', () => {
    const drive: RemoteBackupConfig = { ...config, endpoint: '', bucket: '', remoteProvider: 'google_drive', googleDriveRootPath: 'Switchboard', remoteRetentionDays: 14 }
    const configure = commands.configureBackup(base, { ...drive, googleDriveRootPath: ' /Switchboard/ ', keyExportConfirmedKeyID: 'k' } as RemoteBackupConfig)
    expect(JSON.parse(configure.text)).toEqual({ action: 'configure_backup', backupConfig: drive })
    validateCommand(configure)
    for (const extra of [{ secretAccessKey: 'x' }, { keyExportConfirmedKeyID: 'k' }, { encryptionKey: 'k' }, { rcloneRemoteName: 'x' }, { remoteProvider: 'ftp' }, { remoteRetentionDays: '14' }, { googleDriveRootPath: null }]) {
      invalid({ ...configure, text: JSON.stringify({ action: 'configure_backup', backupConfig: { ...drive, ...extra } }) })
    }
    expect(invalidBackupField({ ...drive, remoteProvider: 's3' })).toBe('endpoint')
    for (const remoteRetentionDays of [0, 3651, 1.5, Number.NaN]) expect(invalidBackupField({ ...drive, remoteRetentionDays })).toBe('remoteRetentionDays')
    for (const googleDriveRootPath of ['a/../b', 'a//b', '..', 'a:b', 'a,b', 'a'.repeat(129)]) expect(invalidBackupField({ ...drive, googleDriveRootPath }), googleDriveRootPath).toBe('googleDriveRootPath')
    expect(invalidBackupField({ ...drive, googleDriveRootPath: 'Мой Mac/Копии' })).toBeNull()
  })

  it('sends the offload settings only when they are set, and checks their days', () => {
    const offload: RemoteBackupConfig = { ...config, coldOffloadEnabled: false, coldOffloadInactivityDays: 30 }
    const configure = commands.configureBackup(base, offload)
    expect(JSON.parse(configure.text).backupConfig).toEqual(offload)
    validateCommand(configure)
    expect(JSON.parse(commands.configureBackup(base, config).text).backupConfig).toEqual(config)
    for (const coldOffloadInactivityDays of [1, 3650]) expect(invalidBackupField({ ...offload, coldOffloadInactivityDays })).toBeNull()
    for (const coldOffloadInactivityDays of [0, 3651, 1.5, Number.NaN]) {
      expect(invalidBackupField({ ...offload, coldOffloadInactivityDays })).toBe('coldOffloadInactivityDays')
      invalid(commands.configureBackup(base, { ...offload, coldOffloadInactivityDays }))
    }
    for (const extra of [{ coldOffloadEnabled: 'yes' }, { coldOffloadInactivityDays: '30' }]) {
      invalid({ ...configure, text: JSON.stringify({ action: 'configure_backup', backupConfig: { ...offload, ...extra } }) })
    }
  })

  it('builds the cold session commands in their own columns', () => {
    const restore = commands.restoreColdSession(base, 'web:c')
    expect([restore.kind, restore.chat, JSON.parse(restore.text)]).toEqual(['control', 'cold-restore:web:c', { action: 'restore_cold_session', chat: 'web:c' }])
    validateCommand(restore)
    invalid({ ...restore, chat: 'cold-restore:other' })
    invalid({ ...restore, text: JSON.stringify({ action: 'restore_cold_session' }) })
    for (const [command, chat, action] of [
      [commands.runColdOffloadNow(base), 'cold-offload:run', 'run_cold_offload_now'],
      [commands.cancelColdOffload(base), 'cold-offload:cancel', 'cancel_cold_offload'],
      [commands.resetSkippedColdSessions(base), 'cold-offload:reset', 'reset_skipped_cold_sessions'],
    ] as const) {
      expect([command.kind, command.chat, JSON.parse(command.text)]).toEqual(['control', chat, { action }])
      validateCommand(command)
      invalid({ ...command, chat: 'cold-offload:other' })
    }
  })
})

describe('plan steps, plan queue, events and loaded cards', () => {
  const [planID, stepID] = ['AAAAAAAA-0000-4000-8000-000000000001', 'BBBBBBBB-0000-4000-8000-000000000002']

  it('sends each action of a plan as a control command with lower-case IDs', () => {
    for (const action of ['reset_uncertain', 'restore_dismissed', 'skip', 'unskip'] as const) {
      const command = commands.handoffPlanStepAction(base, 'chat', { planID, stepID, action })
      expect(command.kind).toBe('queue')
      expect(JSON.parse(command.text.slice('handoff-plan-step-action:'.length))).toEqual({ planID: planID.toLowerCase(), stepID: stepID.toLowerCase(), action })
      expect(isHandoffControlText(command.text)).toBe(true)
    }
    expect(commands.handoffPlanDequeue(base, 'chat', planID).text).toBe('handoff-plan-dequeue:' + planID.toLowerCase())
    expect(commands.handoffPlanClose(base, 'chat', planID).text).toBe('handoff-plan-close:' + planID.toLowerCase())
    expect(isHandoffControlText('handoff-plan-dequeue:x') && isHandoffControlText('handoff-plan-close:x')).toBe(true)
  })

  it('sets the delivery policy of a plan and refuses an unknown one', () => {
    for (const deliveryPolicy of ['plan_branch', 'per_step'] as const) {
      const command = commands.handoffPlanDeliveryPolicy(base, 'chat', { planID, deliveryPolicy })
      expect(command.kind).toBe('queue')
      expect(JSON.parse(command.text.slice('handoff-plan-delivery-policy:'.length))).toEqual({ planID: planID.toLowerCase(), deliveryPolicy })
      expect(isHandoffControlText(command.text)).toBe(true)
      expect(() => validateCommand(command)).not.toThrow()
      invalid({ ...command, turn: 'turn' })
    }
    const command = commands.handoffPlanDeliveryPolicy(base, 'chat', { planID, deliveryPolicy: 'plan_branch' })
    for (const value of ['{', 'null', JSON.stringify({ planID: 'plan', deliveryPolicy: 'per_step' }), JSON.stringify({ planID, deliveryPolicy: 'other' }), JSON.stringify({ planID })]) {
      invalid({ ...command, text: 'handoff-plan-delivery-policy:' + value })
    }
  })

  it('refuses a malformed plan action', () => {
    const command = commands.handoffPlanClose(base, 'chat', planID)
    const action = (value: unknown) => ({ ...command, text: 'handoff-plan-step-action:' + JSON.stringify(value) })
    for (const text of ['handoff-plan-close:plan', 'handoff-plan-dequeue:', 'handoff-plan-step-action:{']) invalid({ ...command, text })
    invalid(action(null))
    invalid(action({ planID, stepID: 'step', action: 'skip' }))
    invalid(action({ planID, stepID, action: 'launch' }))
    invalid({ ...command, turn: 'turn' })
  })

  it('resolves an autonomy event and tells the Mac when the whole card text was loaded', () => {
    const resolved = commands.resolveAutonomyEvent(base, 'event-1')
    expect([resolved.chat, resolved.kind, JSON.parse(resolved.text)]).toEqual(['autonomy-event:event-1', 'control', { action: 'resolve_autonomy_event', eventID: 'event-1' }])
    const digest = 'a'.repeat(64), sent = (...loaded: boolean[]) => JSON.parse(commands.cardAction(base, 'M-1', digest, 'send', null, ...loaded).text) as unknown
    expect(sent(true)).toEqual({ action: 'card_action', card: 'M-1', digest, cardAction: 'send', bodyLoaded: true })
    expect(sent()).toEqual({ action: 'card_action', card: 'M-1', digest, cardAction: 'send' })
  })
})

describe('stops, retries and notices of the Mac', () => {
  const base = { owner: 'o', device: '22222222-2222-4222-8222-222222222222', project: '3333333A-3333-4333-8333-333333333333' }
  const lower = base.project.toLowerCase()

  it('builds the exact control rows', () => {
    const rows = [
      commands.stopCrossReview(base, 'c'), commands.retryStuckTurn(base, 'c', 't1'), commands.limitResume(base, 'c', 'arm'),
      commands.stopBackgroundTask(base, 'c', 'b1'), commands.stopBackgroundTask(base, 'c'), commands.stopCodingWorker(base, 'c'),
      commands.setTurnProgressAutoSummary(base, false), commands.dismissHostNotice(base, 'error', 'Disk full'), commands.dismissHostNotice(base, 'warning'),
      commands.dismissHostHealthAlert(base, 'e1'), commands.setLanguage(base, 'en'), commands.flushVerificationPool(base, 'a'.repeat(64)),
      commands.dismissPoolFailure(base, 'f1'),
    ]
    for (const row of rows) expect(() => validateCommand(row)).not.toThrow()
    expect(rows.map((row) => [row.kind, row.chat, JSON.parse(row.text)])).toEqual([
      ['control', 'cross-review-stop:c', { action: 'stop_cross_review', chat: 'c' }],
      ['control', 'retry-stuck-turn:c', { action: 'retry_stuck_turn', chat: 'c', digest: 't1' }],
      ['control', 'limit-resume:c', { action: 'limit_resume', chat: 'c', input: 'arm' }],
      ['control', 'stop-task:c', { action: 'stop_background_task', chat: 'c', input: 'b1' }],
      ['control', 'stop-task:c', { action: 'stop_background_task', chat: 'c' }],
      ['control', 'stop-coding-worker:c', { action: 'stop_coding_worker', chat: 'c' }],
      ['control', 'turn-progress-auto:' + lower, { action: 'set_turn_progress_auto_summary', enabled: false }],
      ['control', 'host-notice-dismiss:' + lower, { action: 'dismiss_host_notice', input: 'error', digest: 'Disk full' }],
      ['control', 'host-notice-dismiss:' + lower, { action: 'dismiss_host_notice', input: 'warning' }],
      ['control', 'host-health-dismiss:' + lower, { action: 'dismiss_host_health_alert', digest: 'e1' }],
      ['control', 'app-language:' + lower, { action: 'set_language', language: 'en' }],
      ['control', 'flush-verification-pool:' + lower, { action: 'flush_verification_pool', digest: 'a'.repeat(64) }],
      ['control', 'pool-failure-dismiss:' + lower, { action: 'dismiss_pool_failure', digest: 'f1' }],
    ])
  })

  it('refuses what the Mac would refuse', () => {
    const changed = (command: RemoteCommand, patch: Record<string, unknown>) => ({ ...command, text: JSON.stringify({ ...JSON.parse(command.text), ...patch }) })
    for (const bad of [
      commands.retryStuckTurn(base, 'c', ''), changed(commands.limitResume(base, 'c', 'arm'), { input: 'later' }),
      changed(commands.stopCrossReview(base, 'c'), { chat: 'other' }), commands.stopBackgroundTask(base, 'c', 'x'.repeat(201)),
      changed(commands.setTurnProgressAutoSummary(base, true), { enabled: 'yes' }), changed(commands.dismissHostNotice(base, 'error'), { input: 'info' }),
      commands.dismissHostHealthAlert(base, ''), { ...commands.dismissHostHealthAlert(base, 'e1'), chat: 'host-health-dismiss:other' },
      changed(commands.setLanguage(base, 'ru'), { language: 'de' }), { ...commands.setLanguage(base, 'ru'), chat: 'app-language:other' },
      commands.flushVerificationPool(base, ''), commands.flushVerificationPool(base, 'x'), { ...commands.flushVerificationPool(base, 'a'.repeat(64)), chat: 'flush-verification-pool:other' },
      commands.dismissPoolFailure(base, ''), { ...commands.dismissPoolFailure(base, 'f1'), chat: 'pool-failure-dismiss:other' },
    ]) expect(() => validateCommand(bad)).toThrow(InvalidCommandError)
  })

  it('builds and checks the autonomy and coordinator commands', () => {
    const changed = (command: RemoteCommand, patch: Record<string, unknown>) => ({ ...command, text: JSON.stringify({ ...JSON.parse(command.text), ...patch }) })
    const rows = [
      commands.setAutonomyEnabled(base, false), commands.setProjectAutonomyMode(base, 'branchOnly'), commands.setCoordinatorAgent(base, 'codex', 'c'), commands.setCoordinatorAgent(base, 'codex'),
      commands.handOffAutonomousTasks(base, true), commands.handOffAutonomousTasks(base, false), commands.startCoordinator(base, 'Hi', 'c', 'claude'), commands.startCoordinator(base, 'Hi'),
    ]
    for (const row of rows) expect(() => validateCommand(row)).not.toThrow()
    expect(rows.map((row) => [row.kind, row.chat, JSON.parse(row.text)])).toEqual([
      ['control', 'autonomy-enabled:' + lower, { action: 'set_autonomy_enabled', enabled: false }],
      ['control', 'autonomy-mode:' + lower, { action: 'set_project_autonomy_mode', input: 'branchOnly' }],
      ['control', 'coordinator-agent:' + lower, { action: 'set_coordinator_agent', agent: 'codex', chat: 'c' }],
      ['control', 'coordinator-agent:' + lower, { action: 'set_coordinator_agent', agent: 'codex' }],
      ['control', 'autonomy-handoff:all', { action: 'hand_off_autonomous_tasks', scope: 'all' }],
      ['control', 'autonomy-handoff:' + lower, { action: 'hand_off_autonomous_tasks', scope: lower }],
      ['control', 'coordinator:new', { action: 'start_coordinator', input: 'Hi', chat: 'c', agent: 'claude' }],
      ['control', 'coordinator:new', { action: 'start_coordinator', input: 'Hi' }],
    ])
    for (const row of rows) invalid({ ...row, chat: row.chat + 'x' })
    invalid(changed(rows[0]!, { enabled: 'no' }))
    invalid(changed(rows[1]!, { input: 'everything' }))
    invalid(changed(rows[2]!, { agent: '' }))
    invalid(changed(rows[4]!, { scope: lower }))
    invalid(changed(rows[5]!, { scope: base.device }))
    invalid(changed(rows[6]!, { agent: '' }))
  })

  it('builds and checks the commands of the assistant', () => {
    const changed = (command: RemoteCommand, patch: Record<string, unknown>) => ({ ...command, text: JSON.stringify({ ...JSON.parse(command.text), ...patch }) })
    const id = approval.toUpperCase().replace(/5/g, 'B'), digest = 'a'.repeat(64)
    const rows = [
      commands.assistantBriefingDismiss(base, 'item', { id: 'i', episodeKey: 'plan:1' }), commands.assistantBriefingDismiss(base, 'item', { id: 'i' }),
      commands.assistantBriefingDismiss(base, 'decision', { id: 'groomer:k', projectOnly: true }), commands.assistantBriefingDismiss(base, 'allViewed', { projectOnly: false }),
      commands.assistantPlanAction(base, id, 'approve', 'd'), commands.assistantDecisionFeedback(base, id, 'Good', 'Why'), commands.assistantRedoDecision(base, id, 'Again', digest),
      commands.setAssistantMode(base, 'off'), commands.setOfflineBacklogWorker(base, true),
      commands.backlogAction(base, { id: 'run-ready:r', digest: 't' }, 'deliver'), commands.backlogAction(base, { id: 'run-stopped:r', digest: 't' }, 'retryPublish'),
    ]
    for (const row of rows) expect(() => validateCommand(row)).not.toThrow()
    expect(rows.map((row) => [row.chat, JSON.parse(row.text)])).toEqual([
      ['assistant-dismiss:plan:1', { action: 'assistant_briefing_dismiss', scope: 'item', id: 'i', episodeKey: 'plan:1' }],
      ['assistant-dismiss:i', { action: 'assistant_briefing_dismiss', scope: 'item', id: 'i' }],
      ['assistant-dismiss:groomer:k', { action: 'assistant_briefing_dismiss', scope: 'decision', id: 'groomer:k', projectOnly: true }],
      ['assistant-dismiss:allViewed', { action: 'assistant_briefing_dismiss', scope: 'allViewed', projectOnly: false }],
      ['assistant-plan:' + id.toLowerCase(), { action: 'assistant_plan_action', runID: id, planAction: 'approve', digest: 'd' }],
      ['assistant-decision:' + id.toLowerCase(), { action: 'assistant_decision_feedback', decisionID: id, input: 'Good', overrideReason: 'Why' }],
      ['assistant-redo:' + id.toLowerCase(), { action: 'assistant_redo_decision', decisionID: id, input: 'Again', digest }],
      ['assistant-mode:' + lower, { action: 'set_assistant_mode', mode: 'off' }],
      ['offline-backlog-worker:' + lower, { action: 'set_offline_backlog_worker', enabled: true }],
      ['backlog-card:run-ready:r', { action: 'backlog_action', card: 'run-ready:r', cardAction: 'deliver', digest: 't' }],
      ['backlog-card:run-stopped:r', { action: 'backlog_action', card: 'run-stopped:r', cardAction: 'retryPublish', digest: 't' }],
    ])
    for (const row of rows.slice(0, 9)) invalid({ ...row, chat: row.chat + 'x' })
    for (const bad of [
      commands.assistantBriefingDismiss(base, 'item'), commands.assistantBriefingDismiss(base, 'decision', { episodeKey: 'e' }), changed(rows[3]!, { scope: 'everything' }),
      commands.assistantPlanAction(base, 'run', 'approve', 'd'), commands.assistantPlanAction(base, id, 'approve', ''), changed(rows[4]!, { planAction: 'later' }),
      commands.assistantDecisionFeedback(base, id, ' '), commands.assistantDecisionFeedback(base, id, 'x'.repeat(2001)), commands.assistantDecisionFeedback(base, id, 'x', 'x'.repeat(2001)),
      commands.assistantRedoDecision(base, id, 'x', 'z'.repeat(64)), commands.assistantRedoDecision(base, id, '', digest),
      changed(rows[7]!, { mode: 'fast' }), changed(rows[8]!, { enabled: 'yes' }),
    ]) invalid(bad)
  })

  it('builds and checks the delivery boundary and the assistant of a project', () => {
    const rows = [
      commands.setProjectDeliveryBoundary(base, 'client'), commands.setProjectDeliveryBoundary(base, 'own'),
      commands.setAssistantProjectEnabled(base, false), commands.setAssistantProjectEnabled(base, true),
    ]
    for (const row of rows) expect(() => validateCommand(row)).not.toThrow()
    expect(rows.map((row) => [row.kind, row.chat, JSON.parse(row.text)])).toEqual([
      ['control', 'project-delivery-boundary:' + lower, { action: 'set_project_delivery_boundary', deliveryBoundary: 'client' }],
      ['control', 'project-delivery-boundary:' + lower, { action: 'set_project_delivery_boundary', deliveryBoundary: 'own' }],
      ['control', 'assistant-project:' + lower, { action: 'set_assistant_project_enabled', enabled: false }],
      ['control', 'assistant-project:' + lower, { action: 'set_assistant_project_enabled', enabled: true }],
    ])
    for (const row of rows) invalid({ ...row, chat: row.chat + 'x' })
    for (const deliveryBoundary of [undefined, null, '', 'Client', 'team', true]) invalid({ ...rows[0]!, text: JSON.stringify({ action: 'set_project_delivery_boundary', deliveryBoundary }) })
    for (const enabled of [undefined, null, 'false', 0]) invalid({ ...rows[2]!, text: JSON.stringify({ action: 'set_assistant_project_enabled', enabled }) })
  })

  it('writes the targets of the assistant as the Mac does', () => {
    expect([assistantModeTarget('shadow'), assistantModeTarget('live', false), assistantModeTarget('live', true)]).toEqual(['{"mode":"shadow"}', '{"mode":"live"}', '{"earlyLive":true,"mode":"live"}'])
    expect(assistantRedoTarget({ feedback: 'Say "no"', expectedDigest: 'd', decisionID: 'i' })).toBe('{"decisionID":"i","expectedDigest":"d","feedback":"Say \\"no\\""}')
  })

  it('stops a chat without a turn', () => {
    const row = commands.stop(base, 'c', undefined)
    expect(() => validateCommand(row)).not.toThrow()
    expect(commandRow(row)).not.toHaveProperty('turn')
  })
})
