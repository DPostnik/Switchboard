import { useEffect, useId, useLayoutEffect, useMemo, useRef, useState, type CSSProperties, type ReactNode, type RefObject } from 'react'
import { createPortal } from 'react-dom'
import { makeDefaultInProject, s } from '../i18n/strings'
import { agentTitle } from '../protocol/snapshot'
import type { RemoteAddOnOption, RemoteModelOption, RemoteRoleOption } from '../protocol/types'
import { Icon, type IconName } from './Icon'
import { ProviderIcon, providerOf, type ProviderKind } from './ProviderIcon'
import { isCoarsePointer, useMediaQuery } from './useMediaQuery'

export const mobileSheetQuery = '(max-width: 640px)'

export function blurActiveInputOnTouch() {
  if (!isCoarsePointer()) return
  const active = document.activeElement
  if (active instanceof HTMLTextAreaElement || active instanceof HTMLInputElement) active.blur()
}

export function usePopoverDismiss(
  open: boolean,
  root: RefObject<HTMLDivElement | null>,
  popover: RefObject<HTMLDivElement | null>,
  trigger: RefObject<HTMLButtonElement | null>,
  close: () => void,
) {
  useEffect(() => {
    if (!open) return
    const onPointerDown = (event: PointerEvent) => {
      const target = event.target as Node
      if (root.current?.contains(target) || popover.current?.contains(target)) return
      close()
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
  }, [open, root, popover, trigger, close])
}

/** Renders a popover in `document.body` via portal so overflow/scroll containers (like `.composer-chips` on iOS)
 *  never clip it. On narrow screens (`<= 640px`), renders a full-width bottom sheet with a dimmed backdrop. */
export function MenuPortal({
  open,
  trigger,
  popoverRef,
  className,
  id,
  label,
  direction = 'up',
  width,
  role = 'menu',
  onClose,
  children,
}: {
  open: boolean
  trigger: RefObject<HTMLButtonElement | null>
  popoverRef: RefObject<HTMLDivElement | null>
  className: string
  id: string
  label: string
  direction?: 'up' | 'down'
  width: number
  role?: 'menu' | 'dialog'
  onClose: () => void
  children: ReactNode
}) {
  const mobile = useMediaQuery(mobileSheetQuery)
  const [style, setStyle] = useState<CSSProperties | undefined>(undefined)

  useLayoutEffect(() => {
    if (!open || mobile) {
      setStyle(undefined)
      return
    }
    const position = () => {
      const rect = trigger.current?.getBoundingClientRect()
      if (!rect) return
      const margin = 12
      const clampedWidth = Math.min(width, window.innerWidth - margin * 2)
      const left = Math.max(margin, Math.min(rect.left, window.innerWidth - clampedWidth - margin))
      const preferDown = direction === 'down' && rect.bottom + 140 <= window.innerHeight
      if (preferDown) {
        setStyle({ position: 'fixed', left, top: rect.bottom + 6, width: clampedWidth })
      } else {
        setStyle({ position: 'fixed', left, bottom: window.innerHeight - rect.top + 8, width: clampedWidth })
      }
    }
    position()
    window.addEventListener('resize', position)
    window.addEventListener('scroll', position, true)
    return () => {
      window.removeEventListener('resize', position)
      window.removeEventListener('scroll', position, true)
    }
  }, [open, mobile, trigger, direction, width])

  if (!open || typeof document === 'undefined') return null

  return createPortal(
    <>
      {mobile && <div className="sheet-backdrop" onClick={onClose} aria-hidden="true" />}
      <div
        ref={popoverRef}
        className={'composer-popover ' + className + (mobile ? ' composer-sheet' : '')}
        style={mobile ? undefined : style}
        id={id}
        role={role}
        aria-label={label}
      >
        {mobile && (
          <div className="sheet-header">
            <span className="sheet-title">{label}</span>
            <button type="button" className="icon-button small" onClick={onClose} aria-label={s('close')} title={s('close')}>
              <Icon name="close" size={14} />
            </button>
          </div>
        )}
        {children}
      </div>
    </>,
    document.body,
  )
}

function Chevron() {
  return (
    <svg className="chip-chevron" width="9" height="9" viewBox="0 0 8 8" aria-hidden="true">
      <path d="M1.5 3 4 5.5 6.5 3" fill="none" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round" />
    </svg>
  )
}

export function addOnIcon(option: Pick<RemoteAddOnOption, 'id' | 'symbol'>): IconName {
  if (option.symbol === 'envelope' || option.id === 'mail') return 'mail'
  if (option.symbol === 'globe' || option.id === 'userChrome') return 'globe'
  if (option.symbol === 'terminal' || option.id === 'ssh') return 'terminal'
  return 'sparkle'
}

export function addOnTitle(option: Pick<RemoteAddOnOption, 'id' | 'name'>): string {
  if (option.id === 'mail') return s('handoffAddOnMail')
  if (option.id === 'userChrome') return s('handoffAddOnUserChrome')
  if (option.id === 'ssh') return s('addOnSSH')
  return option.name
}

export function addOnSummary(option: Pick<RemoteAddOnOption, 'id' | 'summary'>): string | null {
  if (option.id === 'mail') return s('addOnMailSummary')
  if (option.id === 'userChrome') return s('addOnUserChromeSummary')
  if (option.id === 'ssh') return s('addOnSSHMacOnlySummary')
  return option.summary ?? null
}

/** Compact role & connector add-on picker popover, mirroring the Mac app's role menu. */
export function RoleMenu({
  roles,
  value,
  onChange,
  addOns = [],
  selectedAddOns = [],
  onToggleAddOn,
  closeOnToggleAddOn = true,
  disabled = false,
}: {
  roles: readonly RemoteRoleOption[]
  value: string
  onChange: (id: string) => void
  addOns?: readonly RemoteAddOnOption[]
  selectedAddOns?: readonly string[]
  onToggleAddOn?: (id: string) => void
  closeOnToggleAddOn?: boolean
  disabled?: boolean
}) {
  const [open, setOpen] = useState(false)
  const root = useRef<HTMLDivElement>(null)
  const popover = useRef<HTMLDivElement>(null)
  const trigger = useRef<HTMLButtonElement>(null)
  const menuID = useId()
  usePopoverDismiss(open, root, popover, trigger, () => setOpen(false))

  const active = roles.find((item) => item.id === value) ?? roles[0]
  if (!active) return null
  const isOperator = active.id === 'operator'
  const activeAddOnOptions = addOns.filter((item) => selectedAddOns.includes(item.id))
  const hasAddOns = addOns.length > 0 && Boolean(onToggleAddOn)

  const summaryOf = (id: string): string | null => {
    if (id === 'developer') return s('roleDeveloperSummary')
    if (id === 'operator') return s('roleOperatorSummary')
    return null
  }

  const label = activeAddOnOptions.length > 0
    ? `${s('role')}: ${active.name} (${activeAddOnOptions.map(addOnTitle).join(', ')})`
    : `${s('role')}: ${active.name}`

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
        aria-label={label}
        title={label}
      >
        <Icon name={isOperator ? 'lockOpen' : 'lock'} size={13} />
        <span className="ellipsis">{active.name}</span>
        {activeAddOnOptions.map((item) => (
          <Icon key={item.id} name={addOnIcon(item)} size={12} />
        ))}
        <Chevron />
      </button>
      <MenuPortal open={open} trigger={trigger} popoverRef={popover} className="composer-popover-role" id={menuID} label={s('role')} width={hasAddOns ? 284 : 244} onClose={() => setOpen(false)}>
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
              disabled={disabled}
              className={'composer-menu-row' + (selected ? ' selected' : '') + (elevated ? ' elevated' : '')}
              onClick={() => {
                if (disabled) return
                onChange(item.id)
                setOpen(false)
                if (!isCoarsePointer()) trigger.current?.focus()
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
        {hasAddOns && (
          <>
            <div className="composer-popover-divider" role="separator" />
            <div className="composer-popover-head">{s('addToRole')}</div>
            {addOns.map((item) => {
              const checked = selectedAddOns.includes(item.id)
              const title = addOnTitle(item)
              const summary = addOnSummary(item)
              // SSH is turned on only on the Mac; here it can only be turned off.
              const rowDisabled = disabled || (item.id === 'ssh' && !checked)
              return (
                <button
                  key={item.id}
                  type="button"
                  role="menuitemcheckbox"
                  aria-checked={checked}
                  disabled={rowDisabled}
                  className={'composer-menu-row' + (checked ? ' selected' : '')}
                  onClick={() => {
                    if (rowDisabled) return
                    onToggleAddOn?.(item.id)
                    if (closeOnToggleAddOn) {
                      setOpen(false)
                      if (!isCoarsePointer()) trigger.current?.focus()
                    }
                  }}
                >
                  <Icon name={addOnIcon(item)} size={14} className="composer-menu-row-icon" />
                  <span className="composer-menu-row-text">
                    <span className="composer-menu-row-title">{title}</span>
                    {summary && <span className="composer-menu-row-summary">{summary}</span>}
                  </span>
                  {checked && <Icon name="check" size={13} className="composer-menu-row-check" />}
                </button>
              )
            })}
          </>
        )}
      </MenuPortal>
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

/** Makes the menu's choice the default of new chats: the project's, or every project's when `projectOnly` is false. */
export interface DefaultModelScope {
  projectName: string
  onMakeDefault: (projectOnly: boolean, model: string, agent: string | null, effort: string | null) => void
  disabled?: boolean
}

/** Unified model, provider & reasoning effort popover mirroring Switchboard's native ModelChip + AgentToggle. */
export function ModelMenu({
  models,
  value,
  agent = null,
  effort = null,
  onChange,
  onEffortChange,
  onApply,
  defaultScope,
  disabled = false,
}: {
  models: readonly RemoteModelOption[]
  value: string
  agent?: string | null
  effort?: string | null
  onChange?: (id: string, agent?: string | null) => void
  onEffortChange?: (effort: string) => void
  onApply?: (id: string, agent: string | null, effort: string | null) => void
  defaultScope?: DefaultModelScope
  disabled?: boolean
}) {
  const [open, setOpen] = useState(false)
  const [draft, setDraft] = useState<{ id: string; agent: string | null; effort: string | null } | null>(null)
  /** `projectOnly` of the default just saved; null after another choice. */
  const [savedDefault, setSavedDefault] = useState<boolean | null>(null)
  const root = useRef<HTMLDivElement>(null)
  const popover = useRef<HTMLDivElement>(null)
  const trigger = useRef<HTMLButtonElement>(null)
  const menuID = useId()
  const close = () => {
    setOpen(false)
    setDraft(null)
  }
  usePopoverDismiss(open, root, popover, trigger, close)

  const groups = useMemo(() => groupModelsByProvider(models), [models])
  const committed = resolveActiveModel(models, groups, value, agent)
  const committedEfforts = committed.activeModel?.efforts ?? []
  const committedEffort = effort || committed.activeModel?.defaultEffort || null
  const activeProvider: ProviderKind = committed.activeModel ? providerOf(committed.activeModel) : 'openai'
  const triggerText = committed.activeModel
    ? (committedEffort && committedEfforts.length > 0 ? `${committed.activeModel.name} · ${effortLabel(committedEffort)}` : committed.activeModel.name)
    : s('model')

  const shown = open && draft
    ? resolveActiveModel(models, groups, draft.id, draft.agent)
    : committed
  const shownModel = shown.activeModel
  const shownGroup = shown.activeGroup
  const modelEfforts = shownModel?.efforts ?? []
  const shownEffort = (open && draft ? draft.effort : committedEffort) || shownModel?.defaultEffort || null
  const efforts = useMemo(() => {
    if (modelEfforts.length === 0) return []
    return shownEffort && !modelEfforts.includes(shownEffort) ? [...modelEfforts, shownEffort] : modelEfforts
  }, [modelEfforts, shownEffort])

  const openMenu = () => {
    blurActiveInputOnTouch()
    if (open) {
      close()
      return
    }
    setDraft({
      id: committed.activeModel?.id ?? value,
      agent: committed.activeModel ? modelGroupKey(committed.activeModel) : agent,
      effort: committedEffort,
    })
    setSavedDefault(null)
    setOpen(true)
  }

  const pickModel = (item: RemoteModelOption, itemKey: string) => {
    const nextEfforts = item.efforts ?? []
    const currentEffort = draft?.effort ?? committedEffort
    const nextEffort = nextEfforts.length === 0
      ? null
      : (currentEffort && nextEfforts.includes(currentEffort) ? currentEffort : (item.defaultEffort ?? nextEfforts[0] ?? null))
    setDraft({ id: item.id, agent: itemKey, effort: nextEffort })
    setSavedDefault(null)
  }

  const targetModel = shownModel?.id ?? draft?.id ?? value
  const targetAgent = shownModel ? modelGroupKey(shownModel) : (draft?.agent ?? agent)
  const targetEffort = efforts.length > 0 ? shownEffort : null
  const commit = () => {
    if (onApply) {
      onApply(targetModel, targetAgent, targetEffort)
    } else {
      if (targetModel !== value || targetAgent !== agent) onChange?.(targetModel, targetAgent)
      if (targetEffort && targetEffort !== committedEffort) onEffortChange?.(targetEffort)
    }
    close()
    if (!isCoarsePointer()) trigger.current?.focus()
  }

  return (
    <div className="composer-menu" ref={root}>
      <button
        ref={trigger}
        type="button"
        className={'chip chip-button composer-menu-trigger composer-model-trigger' + (open ? ' open' : '')}
        disabled={disabled || models.length === 0}
        onClick={openMenu}
        aria-haspopup="menu"
        aria-expanded={open}
        aria-controls={open ? menuID : undefined}
        aria-label={`${s('model')}: ${triggerText}`}
        title={committed.activeModel ? `${triggerText} · ${committed.activeGroup?.title ?? ''}` : s('model')}
      >
        <ProviderIcon provider={activeProvider} size={13} tinted />
        <span className="ellipsis">{triggerText}</span>
        <Chevron />
      </button>
      {shownGroup && (
        <MenuPortal open={open} trigger={trigger} popoverRef={popover} className="composer-popover-model" id={menuID} label={s('model')} width={312} onClose={close}>
          {groups.length > 1 && (
            <>
              <div className="provider-toggle" role="tablist" aria-label={s('provider')}>
                {groups.map((group) => {
                  const selected = group.key === shownGroup.key
                  return (
                    <button
                      key={group.key}
                      type="button"
                      role="tab"
                      aria-selected={selected}
                      className={'provider-segment' + (selected ? ' selected' : '')}
                      onClick={() => {
                        if (!selected && group.models[0]) pickModel(group.models[0], group.key)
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
          <div className="composer-popover-head">{shownGroup.title}</div>
          <div className="composer-popover-list">
            {shownGroup.models.map((item) => {
              const itemKey = modelGroupKey(item)
              const selected = shownModel !== undefined && item.id === shownModel.id && itemKey === modelGroupKey(shownModel)
              const itemProvider = providerOf(item)
              return (
                <button
                  key={`${itemKey}:${item.id}`}
                  type="button"
                  role="menuitemradio"
                  aria-checked={selected}
                  className={'composer-menu-row' + (selected ? ' selected' : '')}
                  onClick={() => pickModel(item, itemKey)}
                >
                  <ProviderIcon provider={itemProvider} size={13} tinted={selected} className="composer-menu-row-icon" />
                  <span className="composer-menu-row-title ellipsis">{item.name}</span>
                  {selected && <Icon name="check" size={13} className="composer-menu-row-check" />}
                </button>
              )
            })}
          </div>
          {efforts.length > 0 && (onApply || onEffortChange) && (
            <>
              <div className="composer-popover-divider" role="separator" />
              <div className="composer-popover-head">{s('reasoning')}</div>
              <div className="effort-options" role="group" aria-label={s('reasoning')}>
                {efforts.map((level) => {
                  const selected = level === shownEffort
                  return (
                    <button
                      key={level}
                      type="button"
                      role="menuitemradio"
                      aria-checked={selected}
                      className={'effort-option' + (selected ? ' selected' : '')}
                      onClick={() => {
                        setDraft((prev) => ({
                          id: prev?.id ?? shownModel?.id ?? value,
                          agent: prev?.agent ?? (shownModel ? modelGroupKey(shownModel) : agent),
                          effort: level,
                        }))
                        setSavedDefault(null)
                      }}
                    >
                      {effortLabel(level)}
                    </button>
                  )
                })}
              </div>
            </>
          )}
          <div className="composer-popover-footer">
            <button type="button" className="button primary wide" onClick={commit}>
              {s('confirm')}
            </button>
          </div>
          {defaultScope && (
            <>
              <div className="composer-popover-divider" role="separator" />
              <div className="composer-popover-head">{s('forNewChats')}</div>
              {[true, false].map((projectOnly) => (
                <button
                  key={String(projectOnly)}
                  type="button"
                  role="menuitem"
                  className="composer-menu-row default-model-row"
                  disabled={defaultScope.disabled}
                  onClick={() => {
                    defaultScope.onMakeDefault(projectOnly, targetModel, targetAgent, targetEffort)
                    setSavedDefault(projectOnly)
                  }}
                >
                  <span className="composer-menu-row-title">{projectOnly ? makeDefaultInProject(defaultScope.projectName) : s('makeDefaultEverywhere')}</span>
                  {savedDefault === projectOnly && <Icon name="check" size={13} className="composer-menu-row-check" />}
                </button>
              ))}
            </>
          )}
        </MenuPortal>
      )}
    </div>
  )
}

export interface ActionMenuItem {
  id: string
  label: string
  danger?: boolean
  disabled?: boolean
  onSelect: () => void
}

/** Compact `…` overflow menu using `MenuPortal` (dropdown on desktop, bottom sheet on phone). */
export function ActionMenu({
  label,
  items,
  disabled = false,
}: {
  label: string
  items: readonly ActionMenuItem[]
  disabled?: boolean
}) {
  const [open, setOpen] = useState(false)
  const root = useRef<HTMLDivElement>(null)
  const popover = useRef<HTMLDivElement>(null)
  const trigger = useRef<HTMLButtonElement>(null)
  const menuID = useId()
  usePopoverDismiss(open, root, popover, trigger, () => setOpen(false))

  if (items.length === 0) return null

  return (
    <div className="composer-menu action-overflow-menu" ref={root}>
      <button
        ref={trigger}
        type="button"
        className={'button small icon-only action-overflow-trigger' + (open ? ' open' : '')}
        disabled={disabled}
        onClick={() => {
          blurActiveInputOnTouch()
          setOpen((shown) => !shown)
        }}
        aria-haspopup="menu"
        aria-expanded={open}
        aria-controls={open ? menuID : undefined}
        aria-label={label}
        title={label}
      >
        <Icon name="more" size={14} />
      </button>
      <MenuPortal open={open} trigger={trigger} popoverRef={popover} className="composer-popover-choice" id={menuID} label={label} direction="down" width={220} onClose={() => setOpen(false)}>
        <div className="composer-popover-head">{label}</div>
        <div className="composer-popover-list">
          {items.map((item) => (
            <button
              key={item.id}
              type="button"
              role="menuitem"
              disabled={item.disabled}
              className={'composer-menu-row' + (item.danger ? ' danger' : '')}
              onClick={() => {
                setOpen(false)
                item.onSelect()
                if (!isCoarsePointer()) trigger.current?.focus()
              }}
            >
              <span className="composer-menu-row-title ellipsis">{item.label}</span>
            </button>
          ))}
        </div>
      </MenuPortal>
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
  const popover = useRef<HTMLDivElement>(null)
  const trigger = useRef<HTMLButtonElement>(null)
  const menuID = useId()
  usePopoverDismiss(open, root, popover, trigger, () => setOpen(false))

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
      <MenuPortal open={open} trigger={trigger} popoverRef={popover} className="composer-popover-choice" id={menuID} label={label} direction={direction} width={220} onClose={() => setOpen(false)}>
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
                  if (!isCoarsePointer()) trigger.current?.focus()
                }}
              >
                {icon && <Icon name={icon} size={13} className="composer-menu-row-icon" />}
                <span className="composer-menu-row-title ellipsis">{item.label}</span>
                {selected && <Icon name="check" size={13} className="composer-menu-row-check" />}
              </button>
            )
          })}
        </div>
      </MenuPortal>
    </div>
  )
}
