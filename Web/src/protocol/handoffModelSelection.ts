// Pure model & reasoning selection helpers shared by HandoffPlanCard and HandoffCard.
import { t } from '../i18n'
import { s } from '../i18n/strings'
import { agentTitle, newChatModels } from './snapshot'
import type { RemoteChat, RemoteModelOption, RemoteProject } from './types'

export interface HandoffChoiceOption {
  id: string
  label: string
}

export interface HandoffModelSelection {
  agent: string
  /** '' means inherit the target project's default model. */
  model: string
  /** '' means inherit the target project's default reasoning effort. */
  effort: string
}

export interface HandoffModelCommandFields {
  model?: string
  effort?: string
  useDefaultModel?: true
}

export function normalizeSelection(value: string | null | undefined): string {
  return typeof value === 'string' ? value.trim() : ''
}

export function effortDisplayLabel(value: string): string {
  switch (value.toLowerCase()) {
    case 'none': return s('effortNone')
    case 'minimal': return s('effortMinimal')
    case 'low': return s('effortLow')
    case 'medium': return s('effortMedium')
    case 'high': return s('effortHigh')
    case 'xhigh': return s('effortXHigh')
    case 'max': return s('effortMax')
    default: return value
  }
}

/** Available agent tags from the project's published new-chat models, preserving any preferred/saved agent. */
export function availableHandoffAgents(
  targetProject: RemoteProject | undefined,
  fallbackProject: RemoteProject | undefined,
  preferredAgent?: string | null,
): HandoffChoiceOption[] {
  const seen = new Set<string>()
  const ids: string[] = []
  const models = newChatModels(targetProject).length > 0 ? newChatModels(targetProject) : newChatModels(fallbackProject)
  for (const model of models) {
    const tag = (model.agent || 'codex').toLowerCase()
    if (!seen.has(tag)) {
      seen.add(tag)
      ids.push(tag)
    }
  }
  const preferred = normalizeSelection(preferredAgent).toLowerCase()
  if (preferred && !seen.has(preferred)) {
    seen.add(preferred)
    ids.unshift(preferred)
  }
  if (ids.length === 0) ids.push('codex')
  return ids.map((id) => ({ id, label: agentTitle({ agent: id }) }))
}

/** Models strictly belonging to `agent` (never falls back to another provider's models). */
export function modelsForHandoffAgent(
  targetProject: RemoteProject | undefined,
  fallbackProject: RemoteProject | undefined,
  agent: string,
): RemoteModelOption[] {
  const target = normalizeSelection(agent).toLowerCase()
  const models = newChatModels(targetProject).length > 0 ? newChatModels(targetProject) : newChatModels(fallbackProject)
  return models.filter((model) => (model.agent || 'codex').toLowerCase() === target)
}

/** Resolves the project's default model option for `agent` when present in `agentModels`. */
export function projectDefaultModelForAgent(
  targetProject: RemoteProject | undefined,
  agentModels: readonly RemoteModelOption[],
): RemoteModelOption | undefined {
  const configured = normalizeSelection(targetProject?.settings?.options.model)
  if (configured) {
    const match = agentModels.find((item) => item.id === configured)
    if (match) return match
  }
  return agentModels[0]
}

/** Efforts available for `(agent, model)` given `targetProject` and `agentModels`. */
export function effortsForHandoffModel(
  targetProject: RemoteProject | undefined,
  agentModels: readonly RemoteModelOption[],
  modelID: string,
): { efforts: string[]; defaultEffort: string | null } {
  const normalized = normalizeSelection(modelID)
  const chosen = normalized
    ? agentModels.find((item) => item.id === normalized)
    : projectDefaultModelForAgent(targetProject, agentModels)
  const efforts = chosen?.efforts ?? []
  if (efforts.length === 0) return { efforts: [], defaultEffort: null }
  const projectConfigured = targetProject?.settings?.options.model === chosen?.id
    ? normalizeSelection(targetProject?.settings?.options.effort)
    : ''
  const defaultEffort = (projectConfigured && efforts.includes(projectConfigured) ? projectConfigured : null)
    ?? (chosen?.defaultEffort && efforts.includes(chosen.defaultEffort) ? chosen.defaultEffort : null)
    ?? efforts[0]
    ?? null
  return { efforts, defaultEffort }
}

/** Builds the Model `ChoiceMenu` options with explicit `"Project default"` (`''`) first. */
export function modelMenuOptions(
  targetProject: RemoteProject | undefined,
  agentModels: readonly RemoteModelOption[],
): HandoffChoiceOption[] {
  const defaultModel = projectDefaultModelForAgent(targetProject, agentModels)
  const defaultLabel = defaultModel
    ? t(`По умолчанию (${defaultModel.name})`, `Default (${defaultModel.name})`)
    : s('handoffProjectDefault')
  return [
    { id: '', label: defaultLabel },
    ...agentModels.map((item) => ({ id: item.id, label: item.name })),
  ]
}

/** Builds the Reasoning `ChoiceMenu` options with explicit `"Default"` (`''`) first. */
export function effortMenuOptions(
  efforts: readonly string[],
  defaultEffort: string | null,
): HandoffChoiceOption[] {
  if (efforts.length === 0) return []
  const defaultLabel = defaultEffort
    ? t(`По умолчанию (${effortDisplayLabel(defaultEffort)})`, `Default (${effortDisplayLabel(defaultEffort)})`)
    : s('handoffEffortDefault')
  return [
    { id: '', label: defaultLabel },
    ...efforts.map((id) => ({ id, label: effortDisplayLabel(id) })),
  ]
}

export function handoffSelectionIssueText(code: string): string {
  switch (code) {
    case 'unknownModel':
      return t('Запрошенная модель не найдена. Выбери модель вручную.', 'Requested model is unknown. Choose a model manually.')
    case 'providerNotInstalled':
      return t('Провайдер для запрошенной модели не установлен на этом Mac. Выбери другого агента.', 'The provider for the requested model is not installed on this Mac. Choose another agent.')
    case 'providerNotConnected':
      return t('Провайдер для запрошенной модели не подключён или не выполнен вход. Подключи его на Mac или выбери другого агента.', 'The provider for the requested model is not connected or not signed in. Connect it on the Mac or choose another agent.')
    case 'modelUnavailable':
      return t('Запрошенная модель недоступна у выбранного агента. Выбери другую модель.', 'The requested model is not available for this agent. Choose another model.')
    case 'unsupportedEffort':
      return t('Запрошенный уровень рассуждения недоступен для этой модели. Выбери другой уровень.', 'The requested reasoning effort is not supported for this model. Choose another effort.')
    default:
      return t('Запрошенная модель или уровень рассуждения недоступны. Выбери их вручную.', 'The requested model or reasoning effort is unavailable. Choose them manually.')
  }
}

/** Computes initial `(agent, model, effort)`: saved/approved selection -> current chat (same agent) -> project default. */
export function initialHandoffSelection(params: {
  targetProject: RemoteProject | undefined
  fallbackProject: RemoteProject | undefined
  chat?: Pick<RemoteChat, 'agent' | 'settings'>
  savedAgent?: string | null
  savedModel?: string | null
  savedEffort?: string | null
  hasSavedApproval?: boolean
  hasSuggestedSelection?: boolean
}): HandoffModelSelection {
  const { targetProject, fallbackProject, chat, savedAgent, savedModel, savedEffort, hasSavedApproval, hasSuggestedSelection } = params
  const agents = availableHandoffAgents(targetProject, fallbackProject, savedAgent)
  const preferredAgent = normalizeSelection(savedAgent).toLowerCase()
  const agent = agents.some((item) => item.id === preferredAgent) ? preferredAgent : (agents[0]?.id ?? 'codex')
  const agentModels = modelsForHandoffAgent(targetProject, fallbackProject, agent)

  const explicitModel = normalizeSelection(savedModel)
  const explicitEffort = normalizeSelection(savedEffort)
  if (hasSavedApproval || hasSuggestedSelection || explicitModel || explicitEffort) {
    return reconcileHandoffSelection(
      { agent, model: explicitModel, effort: explicitEffort },
      targetProject,
      fallbackProject,
      agents,
    )
  }

  const chatAgent = normalizeSelection(chat?.agent).toLowerCase()
  if (chatAgent && chatAgent === agent && chat?.settings?.options) {
    const chatModel = normalizeSelection(chat.settings.options.model)
    const validChatModel = chatModel && agentModels.some((item) => item.id === chatModel) ? chatModel : ''
    const { efforts } = effortsForHandoffModel(targetProject, agentModels, validChatModel)
    const chatEffort = normalizeSelection(chat.settings.options.effort)
    const validChatEffort = chatEffort && efforts.includes(chatEffort) ? chatEffort : ''
    return { agent, model: validChatModel, effort: validChatEffort }
  }

  return { agent, model: '', effort: '' }
}

/** Reconciles `(agent, model, effort)` after changing project, agent, or model; drops incompatible values to `''`. */
export function reconcileHandoffSelection(
  current: HandoffModelSelection,
  targetProject: RemoteProject | undefined,
  fallbackProject: RemoteProject | undefined,
  agentOptions?: readonly HandoffChoiceOption[],
): HandoffModelSelection {
  const agents = agentOptions ?? availableHandoffAgents(targetProject, fallbackProject, current.agent)
  const normalizedAgent = normalizeSelection(current.agent).toLowerCase()
  const agent = agents.some((item) => item.id === normalizedAgent) ? normalizedAgent : (agents[0]?.id ?? 'codex')
  const agentModels = modelsForHandoffAgent(targetProject, fallbackProject, agent)

  const normalizedModel = normalizeSelection(current.model)
  const model = normalizedModel && agentModels.some((item) => item.id === normalizedModel) ? normalizedModel : ''

  const { efforts } = effortsForHandoffModel(targetProject, agentModels, model)
  const normalizedEffort = normalizeSelection(current.effort)
  const effort = normalizedEffort && efforts.includes(normalizedEffort) ? normalizedEffort : ''

  return { agent, model, effort }
}

/** Converts UI selection into wire payload fields (`useDefaultModel: true` when both model and effort inherit default). */
export function handoffCommandModelFields(selection: Pick<HandoffModelSelection, 'model' | 'effort'>): HandoffModelCommandFields {
  const model = normalizeSelection(selection.model)
  const effort = normalizeSelection(selection.effort)
  if (!model && !effort) {
    return { useDefaultModel: true }
  }
  const fields: HandoffModelCommandFields = {}
  if (model) fields.model = model
  if (effort) fields.effort = effort
  return fields
}

/** Concise display label `<Agent> · <Model> · <Effort>` for review summaries and active auto-advance status. */
export function formatHandoffModelSummary(params: {
  agent: string
  model: string
  effort: string
  targetProject: RemoteProject | undefined
  fallbackProject: RemoteProject | undefined
}): string {
  const { agent, model, effort, targetProject, fallbackProject } = params
  const agentModels = modelsForHandoffAgent(targetProject, fallbackProject, agent)
  const resolvedModel = model
    ? (agentModels.find((item) => item.id === model)?.name ?? model)
    : (projectDefaultModelForAgent(targetProject, agentModels)?.name ?? s('handoffProjectDefault'))
  const { efforts, defaultEffort } = effortsForHandoffModel(targetProject, agentModels, model)
  const resolvedEffort = effort
    ? effortDisplayLabel(effort)
    : (efforts.length > 0 && defaultEffort ? effortDisplayLabel(defaultEffort) : null)
  const parts = [agentTitle({ agent }), resolvedModel]
  if (resolvedEffort) parts.push(resolvedEffort)
  return parts.join(' · ')
}
