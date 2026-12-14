import { describe, expect, it } from 'vitest'
import { groupModelsByProvider, resolveActiveModel } from './ComposerMenus'
import { providerOf } from './ProviderIcon'

describe('provider branding and model grouping', () => {
  it('detects Claude, Gemini/Antigravity, and ChatGPT/Codex from agent tags or model IDs', () => {
    expect(providerOf({ agent: 'claude', id: 'opus' })).toBe('claude')
    expect(providerOf({ agent: 'antigravity', id: 'gemini-4-neon' })).toBe('gemini')
    expect(providerOf({ agent: 'gemini', id: 'gemini-2.5-pro' })).toBe('gemini')
    expect(providerOf({ agent: 'codex', id: 'gpt-5.5-codex' })).toBe('openai')
    expect(providerOf({ agent: null, id: 'claude-sonnet-4' })).toBe('claude')
    expect(providerOf({ agent: null, id: 'gemini-4-neon' })).toBe('gemini')
    expect(providerOf({ agent: null, id: 'gpt-5.5' })).toBe('openai')
  })

  it('groups models by provider in first-seen order', () => {
    const groups = groupModelsByProvider([
      { id: 'gemini-4-neon', name: 'Gemini 4 Neon', agent: 'antigravity' },
      { id: 'claude-opus', name: 'Opus 5.5', agent: 'claude' },
      { id: 'gemini-3-pro', name: 'Gemini 3 Pro', agent: 'antigravity' },
      { id: 'gpt-codex', name: 'GPT-5.5 Codex', agent: 'codex' },
    ])
    expect(groups.map((group) => [group.key, group.title, group.provider, group.models.map((m) => m.id)])).toEqual([
      ['antigravity', 'Antigravity', 'gemini', ['gemini-4-neon', 'gemini-3-pro']],
      ['claude', 'Claude', 'claude', ['claude-opus']],
      ['codex', 'Codex', 'openai', ['gpt-codex']],
    ])
  })

  it('disambiguates identical model IDs shared by Antigravity and Claude when switching families', () => {
    const models = [
      { id: 'gemini-4-neon', name: 'Gemini 4 Neon', agent: 'antigravity' },
      { id: 'claude-opus-5-5', name: 'Claude Opus 5.5', agent: 'antigravity' },
      { id: 'gpt-5.5-codex', name: 'GPT-5.5 Codex', agent: 'codex' },
      { id: 'claude-opus-5-5', name: 'Opus 5.5', agent: 'claude' },
      { id: 'claude-sonnet-5-5', name: 'Sonnet 5.5', agent: 'claude' },
    ]
    const groups = groupModelsByProvider(models)

    const claudeSelection = resolveActiveModel(models, groups, 'claude-opus-5-5', 'claude')
    expect(claudeSelection.activeGroup?.key).toBe('claude')
    expect(claudeSelection.activeModel).toEqual({ id: 'claude-opus-5-5', name: 'Opus 5.5', agent: 'claude' })

    const antigravitySelection = resolveActiveModel(models, groups, 'claude-opus-5-5', 'antigravity')
    expect(antigravitySelection.activeGroup?.key).toBe('antigravity')
    expect(antigravitySelection.activeModel).toEqual({ id: 'claude-opus-5-5', name: 'Claude Opus 5.5', agent: 'antigravity' })

    const fallbackSelection = resolveActiveModel(models, groups, 'claude-opus-5-5')
    expect(fallbackSelection.activeGroup?.key).toBe('antigravity')
    expect(fallbackSelection.activeModel).toEqual({ id: 'claude-opus-5-5', name: 'Claude Opus 5.5', agent: 'antigravity' })
  })
})
