import { useEffect, useId, useMemo, useRef, useState } from 'react'
import { s } from '../i18n/strings'
import { agentTitle } from '../protocol/snapshot'
import type { RemoteModelOption, RemoteRoleOption } from '../protocol/types'
import { Icon, type IconName } from './Icon'
import { ProviderIcon, providerOf, type ProviderKind } from './ProviderIcon'
import { isCoarsePointer } from './useMediaQuery'

function blurActiveInputOnTouch() {
  if (!isCoarsePointer()) return
  const active = document.activeElement
  if (active instanceof HTMLTextAreaElement || active instanceof HTMLInputElement) active.blur()
}

function usePopoverDismiss(open: boolean, root: React.RefObject<HTMLDivElement | null>, trigger: React.RefObject<HTMLButtonElement | null>, close: () => void) {
  useEffect(() => {
    if (!open) return
    const onPointerDown = (event: PointerEvent) => {
      if (root.current && !root.current.contains(event.target as Node)) close()
    }
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key !== 'Escape') return
      event.preventDefault()
      event.stopPropagation()
      close()
      trigger.current?.focus()
    }
    document.addEventListener('pointerdown', onPointerDown)
    window.addEventListener('keydown', onKeyDown, true)
    return () => {
      document.removeEventListener('pointerdown', onPointerDown)
      window.removeEventListener('keydown', onKeyDown, true)
    }
  }, [open, root, trigger, close])
}

function Chevron() {
  return (
    <svg className="chip-chevron" width="9" height="9" viewBox="0 0 8 8" aria-hidden="true">
      <path d="M1.5 3 4 5.5 6.5 3" fill="none" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round" />
    </svg>
  )
}

/** Compact role picker popover (Developer / Operator), mirroring the Mac app's role menu. */
export function RoleMenu({
  roles,
  value,
  onChange,
  disabled = false,
}: {
  roles: readonly RemoteRoleOption[]
  value: string
  onChange: (id: string) => void
  disabled?: boolean
}) {
  const [open, setOpen] = useState(false)
  const root = useRef<HTMLDivElement>(null)
  const trigger = useRef<HTMLButtonElement>(null)
  const menuID = useId()
  usePopoverDismiss(open, root, trigger, () => setOpen(false))

  const active = roles.find((item) => item.id === value) ?? roles[0]
  if (!active) return null
  const isOperator = active.id === 'operator'

  const summaryOf = (id: string): string | null => {
    if (id === 'developer') return s('roleDeveloperSummary')
    if (id === 'operator') return s('roleOperatorSummary')
    return null
  }

  return (
    <div className="composer-menu" ref={root}>
      <button
        ref={trigger}
        type="button"
        className={'chip chip-button composer-menu-trigger' + (isOperator ? ' is-elevated' : '') + (open ? ' open' : '')}
        disabled={disabled}
        onClick={() => {
          blurActiveInputOnTouch()
          setOpen((shown) => !shown)
        }}
        aria-haspopup="menu"
        aria-expanded={open}
        aria-controls={open ? menuID : undefined}
        aria-label={`${s('role')}: ${active.name}`}
        title={s('role')}
      >
        <Icon name={isOperator ? 'lockOpen' : 'lock'} size={13} />
        <span className="ellipsis">{active.name}</span>
        <Chevron />
      </button>
      {open && (
        <div className="composer-popover composer-popover-role" id={menuID} role="menu" aria-label={s('role')}>
          <div className="composer-popover-head">{s('role')}</div>
          {roles.map((item) => {
            const selected = item.id === active.id
            const elevated = item.id === 'operator'
            const summary = summaryOf(item.id)
            return (
              <button
                key={item.id}
                type="button"
                role="menuitemradio"
                aria-checked={selected}
                className={'composer-menu-row' + (selected ? ' selected' : '') + (elevated ? ' elevated' : '')}
                onClick={() => {
                  onChange(item.id)
                  setOpen(false)
                  trigger.current?.focus()
                }}
              >
                <Icon name={elevated ? 'lockOpen' : 'lock'} size={14} className="composer-menu-row-icon" />
                <span className="composer-menu-row-text">
                  <span className="composer-menu-row-title">{item.name}</span>
                  {summary && <span className="composer-menu-row-summary">{summary}</span>}
                </span>
                {selected && <Icon name="check" size={13} className="composer-menu-row-check" />}
              </button>
            )
          })}
        </div>
      )}
    </div>
  )
}

export interface ProviderGroup {
  key: string
  title: string
  provider: ProviderKind
  models: RemoteModelOption[]
}

/** Normalized provider group key for a model option. */
export function modelGroupKey(model: Pick<RemoteModelOption, 'agent' | 'id' | 'name'>): string {
  return model.agent ? model.agent.toLowerCase() : providerOf(model)
}

/** Groups published models by their agent connection for the native-style segmented provider switcher. */
export function groupModelsByProvider(models: readonly RemoteModelOption[]): ProviderGroup[] {
  const byKey = new Map<string, ProviderGroup>()
  for (const model of models) {
    const key = modelGroupKey(model)
    let group = byKey.get(key)
    if (!group) {
      group = {
        key,
        title: model.agent ? agentTitle(model) : (key === 'claude' ? 'Claude' : key === 'gemini' ? 'Gemini' : 'Codex'),
        provider: providerOf(model),
        models: [],
      }
      byKey.set(key, group)
    }
    group.models.push(model)
  }
  return Array.from(byKey.values())
}

/** Resolves the active model and its provider group, disambiguating identical model IDs across agents. */
export function resolveActiveModel(
  models: readonly RemoteModelOption[],
  groups: readonly ProviderGroup[],
  value: string,
  agent?: string | null,
): { activeModel: RemoteModelOption | undefined; activeGroup: ProviderGroup | undefined } {
  const normalizedAgent = agent ? agent.toLowerCase() : null
  const activeModel =
    (normalizedAgent
      ? models.find((item) => item.id === value && modelGroupKey(item) === normalizedAgent)
      : undefined)
    ?? models.find((item) => item.id === value)
    ?? models[0]
  const activeGroup = activeModel
    ? groups.find((group) => group.key === modelGroupKey(activeModel)) ?? groups[0]
    : groups[0]
  return { activeModel, activeGroup }
}

export function effortLabel(value: string): string {
  switch (value) {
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

/** Unified model, provider & reasoning effort popover mirroring Switchboard's native ModelChip + AgentToggle. */
export function ModelMenu({
  models,
  value,
  agent = null,
  effort = null,
  onChange,
  onEffortChange,
  disabled = false,
}: {
  models: readonly RemoteModelOption[]
  value: string
  agent?: string | null
  effort?: string | null
  onChange: (id: string, agent?: string | null) => void
  onEffortChange?: (effort: string) => void
  disabled?: boolean
}) {
  const [open, setOpen] = useState(false)
  const root = useRef<HTMLDivElement>(null)
  const trigger = useRef<HTMLButtonElement>(null)
  const menuID = useId()
  usePopoverDismiss(open, root, trigger, () => setOpen(false))

  const groups = useMemo(() => groupModelsByProvider(models), [models])
  const { activeModel, activeGroup } = resolveActiveModel(models, groups, value, agent)
  const activeProvider: ProviderKind = activeModel ? providerOf(activeModel) : 'openai'
  const modelEfforts = activeModel?.efforts ?? []
  const activeEffort = effort || activeModel?.defaultEffort || null
  const efforts = useMemo(() => {
    if (modelEfforts.length === 0) return []
    return activeEffort && !modelEfforts.includes(activeEffort) ? [...modelEfforts, activeEffort] : modelEfforts
  }, [modelEfforts, activeEffort])
  const triggerText = activeModel
    ? (activeEffort && efforts.length > 0 ? `${activeModel.name} · ${effortLabel(activeEffort)}` : activeModel.name)
    : s('model')

  return (
    <div className="composer-menu" ref={root}>
      <button
        ref={trigger}
        type="button"
        className={'chip chip-button composer-menu-trigger composer-model-trigger' + (open ? ' open' : '')}
        disabled={disabled || models.length === 0}
        onClick={() => {
          blurActiveInputOnTouch()
          setOpen((shown) => !shown)
        }}
        aria-haspopup="menu"
        aria-expanded={open}
        aria-controls={open ? menuID : undefined}
        aria-label={`${s('model')}: ${triggerText}`}
        title={activeModel ? `${triggerText} · ${activeGroup?.title ?? ''}` : s('model')}
      >
        <ProviderIcon provider={activeProvider} size={13} tinted />
        <span className="ellipsis">{triggerText}</span>
        <Chevron />
      </button>
      {open && activeGroup && (
        <div className="composer-popover composer-popover-model" id={menuID} role="menu" aria-label={s('model')}>
          {groups.length > 1 && (
            <>
              <div className="provider-toggle" role="tablist" aria-label={s('provider')}>
                {groups.map((group) => {
                  const selected = group.key === activeGroup.key
                  return (
                    <button
                      key={group.key}
                      type="button"
                      role="tab"
                      aria-selected={selected}
                      className={'provider-segment' + (selected ? ' selected' : '')}
                      onClick={() => {
                        if (!selected && group.models[0]) onChange(group.models[0].id, group.key)
                      }}
                    >
                      <ProviderIcon provider={group.provider} size={12} tinted={selected} />
                      <span className="ellipsis">{group.title}</span>
                    </button>
                  )
                })}
              </div>
              <div className="composer-popover-divider" role="separator" />
            </>
          )}
          <div className="composer-popover-head">{activeGroup.title}</div>
          <div className="composer-popover-list">
            {activeGroup.models.map((item) => {
              const itemKey = modelGroupKey(item)
              const selected = activeModel !== undefined && item.id === activeModel.id && itemKey === modelGroupKey(activeModel)
              const itemProvider = providerOf(item)
              return (
                <button
                  key={`${itemKey}:${item.id}`}
                  type="button"
                  role="menuitemradio"
                  aria-checked={selected}
                  className={'composer-menu-row' + (selected ? ' selected' : '')}
                  onClick={() => {
                    onChange(item.id, itemKey)
                    setOpen(false)
                    trigger.current?.focus()
                  }}
                >
                  <ProviderIcon provider={itemProvider} size={13} tinted={selected} className="composer-menu-row-icon" />
                  <span className="composer-menu-row-title ellipsis">{item.name}</span>
                  {selected && <Icon name="check" size={13} className="composer-menu-row-check" />}
                </button>
              )
            })}
          </div>
          {efforts.length > 0 && onEffortChange && (
            <>
              <div className="composer-popover-divider" role="separator" />
              <div className="composer-popover-head">{s('reasoning')}</div>
              <div className="effort-options" role="group" aria-label={s('reasoning')}>
                {efforts.map((level) => {
                  const selected = level === activeEffort
                  return (
                    <button
                      key={level}
                      type="button"
                      role="menuitemradio"
                      aria-checked={selected}
                      className={'effort-option' + (selected ? ' selected' : '')}
                      onClick={() => {
                        onEffortChange(level)
                        setOpen(false)
                        trigger.current?.focus()
                      }}
                    >
                      {effortLabel(level)}
                    </button>
                  )
                })}
              </div>
            </>
          )}
        </div>
      )}
    </div>
  )
}

export interface ChoiceOption {
  id: string
  label: string
}

/** Generic styled popover menu replacing native `<select>` for project and Mac pickers. */
export function ChoiceMenu({
  icon,
  label,
  options,
  value,
  onChange,
  disabled = false,
  direction = 'up',
  triggerClassName = 'chip chip-button composer-menu-trigger',
}: {
  icon?: IconName
  label: string
  options: readonly ChoiceOption[]
  value: string
  onChange: (id: string) => void
  disabled?: boolean
  direction?: 'up' | 'down'
  triggerClassName?: string
}) {
  const [open, setOpen] = useState(false)
  const root = useRef<HTMLDivElement>(null)
  const trigger = useRef<HTMLButtonElement>(null)
  const menuID = useId()
  usePopoverDismiss(open, root, trigger, () => setOpen(false))

  const active = options.find((item) => item.id === value) ?? options[0]
  if (!active) return null

  return (
    <div className="composer-menu" ref={root}>
      <button
        ref={trigger}
        type="button"
        className={triggerClassName + (open ? ' open' : '')}
        disabled={disabled || options.length === 0}
        onClick={() => {
          blurActiveInputOnTouch()
          setOpen((shown) => !shown)
        }}
        aria-haspopup="menu"
        aria-expanded={open}
        aria-controls={open ? menuID : undefined}
        aria-label={`${label}: ${active.label}`}
        title={label}
      >
        {icon && <Icon name={icon} size={13} />}
        <span className="ellipsis">{active.label}</span>
        <Chevron />
      </button>
      {open && (
        <div
          className={'composer-popover composer-popover-choice' + (direction === 'down' ? ' below' : '')}
          id={menuID}
          role="menu"
          aria-label={label}
        >
          <div className="composer-popover-head">{label}</div>
          <div className="composer-popover-list">
            {options.map((item) => {
              const selected = item.id === active.id
              return (
                <button
                  key={item.id}
                  type="button"
                  role="menuitemradio"
                  aria-checked={selected}
                  className={'composer-menu-row' + (selected ? ' selected' : '')}
                  onClick={() => {
                    onChange(item.id)
                    setOpen(false)
                    trigger.current?.focus()
                  }}
                >
                  {icon && <Icon name={icon} size={13} className="composer-menu-row-icon" />}
                  <span className="composer-menu-row-title ellipsis">{item.label}</span>
                  {selected && <Icon name="check" size={13} className="composer-menu-row-check" />}
                </button>
              )
            })}
          </div>
        </div>
      )}
    </div>
  )
}
