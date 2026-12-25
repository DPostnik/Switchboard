import { describe, expect, it } from 'vitest'
import { strings } from '../i18n/strings'
import {
  availableHandoffAgents,
  effortMenuOptions,
  effortsForHandoffModel,
  formatHandoffModelSummary,
  handoffCommandModelFields,
  handoffSelectionIssueText,
  initialHandoffSelection,
  modelMenuOptions,
  modelsForHandoffAgent,
  reconcileHandoffSelection,
} from './handoffModelSelection'
import type { RemoteChat, RemoteModelOption, RemoteProject } from './types'

const neonModel: RemoteModelOption = {
  id: 'gemini-4-neon',
  name: 'Gemini 4 Neon',
  agent: 'antigravity',
  efforts: ['low', 'medium', 'high', 'xhigh'],
  defaultEffort: 'medium',
}

const flashModel: RemoteModelOption = {
  id: 'gemini-4-flash',
  name: 'Gemini 4 Flash',
  agent: 'antigravity',
  efforts: ['low', 'medium'],
  defaultEffort: 'medium',
}

const claudeModel: RemoteModelOption = {
  id: 'claude-fable-5-2',
  name: 'Claude Fable 5.2',
  agent: 'claude',
  efforts: ['low', 'medium', 'high'],
  defaultEffort: 'medium',
}

const projectA: RemoteProject = {
  id: '11111111-1111-4111-8111-111111111111',
  name: 'Switchboard',
  newChatModels: [neonModel, flashModel, claudeModel],
  settings: {
    options: { model: 'gemini-4-neon', effort: 'medium' },
    projectAccess: 'standard',
    canEdit: true,
  },
}

const projectB: RemoteProject = {
  id: '22222222-2222-4222-8222-222222222222',
  name: 'Other',
  newChatModels: [flashModel, claudeModel],
  settings: {
    options: { model: 'claude-fable-5-2', effort: 'low' },
    projectAccess: 'standard',
    canEdit: true,
  },
}

const emptyModelsProject: RemoteProject = {
  id: '33333333-3333-4333-8333-333333333333',
  name: 'Offline',
  newChatModels: [],
}

describe('handoffModelSelection', () => {
  it('initializes from saved approval, else current chat on same agent, else project default', () => {
    const chatOnNeonHigh: Pick<RemoteChat, 'agent' | 'settings'> = {
      agent: 'antigravity',
      settings: {
        options: { model: 'gemini-4-neon', effort: 'high' },
        projectAccess: 'standard',
        canEdit: true,
      },
    }

    // 1. Saved approval takes priority.
    expect(initialHandoffSelection({
      targetProject: projectA,
      fallbackProject: projectA,
      chat: chatOnNeonHigh,
      savedAgent: 'claude',
      savedModel: 'claude-fable-5-2',
      savedEffort: 'low',
      hasSavedApproval: true,
    })).toEqual({ agent: 'claude', model: 'claude-fable-5-2', effort: 'low' })

    // 2. Saved approval with project default stays '' / '' rather than overriding with chat settings.
    expect(initialHandoffSelection({
      targetProject: projectA,
      fallbackProject: projectA,
      chat: chatOnNeonHigh,
      savedAgent: 'antigravity',
      savedModel: null,
      savedEffort: null,
      hasSavedApproval: true,
    })).toEqual({ agent: 'antigravity', model: '', effort: '' })

    // 3. No saved approval + same agent as current chat -> pre-fills chat model & effort (Gemini Neon High).
    expect(initialHandoffSelection({
      targetProject: projectA,
      fallbackProject: projectA,
      chat: chatOnNeonHigh,
      savedAgent: 'antigravity',
      hasSavedApproval: false,
    })).toEqual({ agent: 'antigravity', model: 'gemini-4-neon', effort: 'high' })

    // 4. No saved approval + different agent -> inherits project default ('' / '').
    expect(initialHandoffSelection({
      targetProject: projectA,
      fallbackProject: projectA,
      chat: chatOnNeonHigh,
      savedAgent: 'claude',
      hasSavedApproval: false,
    })).toEqual({ agent: 'claude', model: '', effort: '' })

    // 5. Suggested selection flag prevents copying parent chat's model/effort even when defaultModel is empty (e.g. issue).
    expect(initialHandoffSelection({
      targetProject: projectA,
      fallbackProject: projectA,
      chat: chatOnNeonHigh,
      savedAgent: 'antigravity',
      savedModel: null,
      savedEffort: null,
      hasSuggestedSelection: true,
    })).toEqual({ agent: 'antigravity', model: '', effort: '' })
  })

  it.each(['claude', 'codex', 'antigravity'])('never keeps the own model of a coordinator on %s', (agent) => {
    const model = { ...neonModel, id: `${agent}-model`, agent }
    const targetProject: RemoteProject = { ...projectA, newChatModels: [model] }
    const chat: Pick<RemoteChat, 'agent' | 'settings' | 'coordinator'> = {
      agent,
      settings: { options: { model: model.id, effort: 'high' }, projectAccess: 'standard', canEdit: true },
    }
    const params = { targetProject, fallbackProject: targetProject, savedAgent: agent }
    expect(initialHandoffSelection({ ...params, chat })).toEqual({ agent, model: model.id, effort: 'high' })
    expect(initialHandoffSelection({ ...params, chat: { ...chat, coordinator: true } })).toEqual({ agent, model: '', effort: '' })
  })

  it('keeps an unavailable default agent and a named model from the coordinator', () => {
    const chat = { agent: 'claude', settings: projectB.settings, coordinator: true }
    const params = { targetProject: projectA, fallbackProject: projectA, chat }
    expect(initialHandoffSelection({ ...params, savedAgent: 'codex' })).toEqual({ agent: 'codex', model: '', effort: '' })
    expect(initialHandoffSelection({ ...params, savedAgent: 'antigravity', savedModel: 'gemini-4-neon', savedEffort: 'high', hasSuggestedSelection: true }))
      .toEqual({ agent: 'antigravity', model: 'gemini-4-neon', effort: 'high' })
  })

  it('localizes every handoff selection issue code', () => {
    for (const code of ['unknownModel', 'providerNotInstalled', 'providerNotConnected', 'modelUnavailable', 'unsupportedEffort', 'futureCode']) {
      expect(handoffSelectionIssueText(code).trim().length).toBeGreaterThan(0)
    }
  })

  it('strictly filters models by agent and preserves agents with no discovered models', () => {
    const agents = availableHandoffAgents(emptyModelsProject, emptyModelsProject, 'antigravity')
    expect(agents.map((item) => item.id)).toEqual(['antigravity'])
    expect(modelsForHandoffAgent(emptyModelsProject, emptyModelsProject, 'antigravity')).toEqual([])

    const models = modelMenuOptions(emptyModelsProject, [])
    expect(models).toHaveLength(1)
    expect(models[0]?.id).toBe('')

    const { efforts, defaultEffort } = effortsForHandoffModel(emptyModelsProject, [], '')
    expect(efforts).toEqual([])
    expect(defaultEffort).toBeNull()
    expect(effortMenuOptions(efforts, defaultEffort)).toEqual([])

    // Switching to claude never exposes antigravity models.
    expect(modelsForHandoffAgent(projectA, projectA, 'claude').map((item) => item.id)).toEqual(['claude-fable-5-2'])
  })

  it('reconciles incompatible model and effort on agent, model, and project changes', () => {
    // Switching agent from antigravity (neon + xhigh) to claude drops neon and xhigh cleanly.
    expect(reconcileHandoffSelection(
      { agent: 'claude', model: 'gemini-4-neon', effort: 'xhigh' },
      projectA,
      projectA,
    )).toEqual({ agent: 'claude', model: '', effort: '' })

    // Switching model from neon (xhigh) to flash (only low/medium) drops xhigh cleanly while keeping flash.
    expect(reconcileHandoffSelection(
      { agent: 'antigravity', model: 'gemini-4-flash', effort: 'xhigh' },
      projectA,
      projectA,
    )).toEqual({ agent: 'antigravity', model: 'gemini-4-flash', effort: '' })

    // Switching project from projectA (has neon) to projectB (no neon) drops neon & xhigh without changing agent.
    expect(reconcileHandoffSelection(
      { agent: 'antigravity', model: 'gemini-4-neon', effort: 'xhigh' },
      projectB,
      projectA,
    )).toEqual({ agent: 'antigravity', model: '', effort: '' })
  })

  it('emits useDefaultModel for default selection and explicit fields otherwise', () => {
    expect(handoffCommandModelFields({ model: '', effort: '' })).toEqual({ useDefaultModel: true })
    expect(handoffCommandModelFields({ model: 'gemini-4-neon', effort: 'high' })).toEqual({
      model: 'gemini-4-neon',
      effort: 'high',
    })
    expect(handoffCommandModelFields({ model: '', effort: 'high' })).toEqual({ effort: 'high' })
  })

  it('formats concise summaries and includes bilingual RU/EN i18n keys', () => {
    const summary = formatHandoffModelSummary({
      agent: 'antigravity',
      model: 'gemini-4-neon',
      effort: 'high',
      targetProject: projectA,
      fallbackProject: projectA,
    })
    expect(summary).toContain('Gemini 4 Neon')

    for (const key of ['reasoning', 'handoffEffortDefault', 'handoffPlanAutoChangeAndResume', 'handoffPlanAutoRejected', 'handoffPlanPauseTargetUnavailable'] as const) {
      const [ru, en] = strings[key]
      expect(ru.trim().length).toBeGreaterThan(0)
      expect(en.trim().length).toBeGreaterThan(0)
    }
  })
})
