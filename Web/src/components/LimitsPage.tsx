import { useMemo, useState } from 'react'
import { t } from '../i18n'
import { s } from '../i18n/strings'
import { commands } from '../protocol/commands'
import type { RemoteAccountLimitProvider, RemoteAccountLimits, RemoteDevice, RemoteLimitWindow } from '../protocol/types'
import { uiActions, UIElementID } from '../telemetry/uiActions'
import { EmptyState } from './EmptyState'
import type { EngineLike } from './engineLike'
import { formatDateTime } from './format'
import { Icon } from './Icon'
import { ProviderIcon, providerOf } from './ProviderIcon'
import { Toolbar } from './Toolbar'

interface Props {
  engine: EngineLike
  device: RemoteDevice
  online: boolean
}

export function findAccountLimits(device: RemoteDevice | undefined): RemoteAccountLimits | undefined {
  return device?.snapshot.projects.find((project) => project.accountLimits != null)?.accountLimits ?? undefined
}

/** Mirrors `LimitWindow.title` in `Sources/AppCore/AccountLimits.swift`. */
export function limitWindowTitle(window: RemoteLimitWindow): string {
  const minutes = window.durationMinutes
  if (minutes == null) {
    return window.id === 'primary' ? s('limitsPrimaryWindow') : s('limitsAdditionalWindow')
  }
  if (minutes % 1440 === 0) return t(`За ${minutes / 1440} д.`, `${minutes / 1440}-day window`)
  if (minutes % 60 === 0) return t(`За ${minutes / 60} ч.`, `${minutes / 60}-hour window`)
  if (minutes < 60) return t(`За ${minutes} мин.`, `${minutes}-minute window`)
  const hours = Math.floor(minutes / 60)
  const rest = minutes % 60
  return t(`За ${hours} ч. ${rest} мин.`, `${hours} hr ${rest} min window`)
}

function providerScope(id: string): string | null {
  switch (id.toLowerCase()) {
    case 'codex': return s('limitsScopeCodex')
    case 'claude': return s('limitsScopeClaude')
    case 'antigravity': return s('limitsScopeAntigravity')
    default: return null
  }
}

function providerSignIn(id: string): string {
  switch (id.toLowerCase()) {
    case 'codex': return s('limitsSignInCodex')
    case 'claude': return s('limitsSignInClaude')
    case 'antigravity': return s('limitsSignInAntigravity')
    default: return s('limitsSignInGeneric')
  }
}

function formatLocalTimestamp(iso: string | null | undefined): string | null {
  if (!iso) return null
  const date = new Date(iso)
  return Number.isNaN(date.getTime()) ? null : formatDateTime(date)
}

function canRefreshProvider(provider: RemoteAccountLimitProvider): boolean {
  if (provider.refreshing) return false
  if (provider.connectsOnDemand) return provider.authenticated || !provider.connected
  return provider.connected && provider.authenticated
}

export function LimitsPage({ engine, device, online }: Props) {
  const accountLimits = findAccountLimits(device)
  const providers = accountLimits?.providers ?? []
  const canRefresh = accountLimits?.canRefresh === true
  const commandProjectID = device.snapshot.projects[0]?.id
  const [selected, setSelected] = useState<string>('all')
  const [refreshingTarget, setRefreshingTarget] = useState<string | null>(null)

  const effectiveSelection = useMemo(() => {
    if (providers.length <= 1) return providers[0]?.id ?? 'all'
    if (selected === 'all') return 'all'
    return providers.some((item) => item.id === selected) ? selected : 'all'
  }, [providers, selected])

  const shownProviders = useMemo(() => {
    if (effectiveSelection === 'all') return providers
    return providers.filter((item) => item.id === effectiveSelection)
  }, [providers, effectiveSelection])

  const anyRefreshing = shownProviders.some((item) => item.refreshing === true) || refreshingTarget !== null
  const canTriggerToolbarRefresh = canRefresh && online && Boolean(commandProjectID) && !anyRefreshing
    && shownProviders.some(canRefreshProvider)

  const triggerRefresh = async (target: string | null) => {
    if (!canRefresh || !online || !commandProjectID || refreshingTarget !== null) return
    const key = target ?? 'all'
    uiActions.record({ element: UIElementID.limitsRefresh, action: 'click', category: 'navigation', project: commandProjectID, target: key })
    setRefreshingTarget(key)
    try {
      await engine.perform((owner) => commands.refreshAccountLimits({ owner, device: device.id, project: commandProjectID }, target))
    } finally {
      setRefreshingTarget((current) => (current === key ? null : current))
    }
  }

  const timeZone = useMemo(() => {
    try {
      return Intl.DateTimeFormat().resolvedOptions().timeZone || ''
    } catch {
      return ''
    }
  }, [])

  const toolbarRefreshTarget = effectiveSelection === 'all' ? null : effectiveSelection

  return (
    <section className="page">
      <Toolbar title={s('limitsTitle')}>
        {canRefresh && providers.length > 0 && (
          <button
            type="button"
            className="button limits-refresh-button"
            disabled={!canTriggerToolbarRefresh}
            onClick={() => void triggerRefresh(toolbarRefreshTarget)}
          >
            {anyRefreshing ? <span className="spinner small" aria-hidden="true" /> : <Icon name="refresh" size={14} />}
            <span>{anyRefreshing ? s('limitsRefreshing') : effectiveSelection === 'all' && providers.length > 1 ? s('limitsRefreshAll') : s('limitsRefresh')}</span>
          </button>
        )}
      </Toolbar>
      <div className="page-body">
        {!accountLimits ? (
          <EmptyState icon="chart" title={s('limitsUnavailableTitle')} text={s('limitsUnavailableDetail')} />
        ) : providers.length === 0 ? (
          <EmptyState icon="chart" title={s('limitsNoProviders')} />
        ) : (
          <div className="limits-page">
            {providers.length > 1 && (
              <div className="segmented limits-segmented" role="group" aria-label={s('limitsProvider')}>
                <button
                  type="button"
                  aria-pressed={effectiveSelection === 'all'}
                  onClick={() => {
                    if (effectiveSelection !== 'all') uiActions.record({ element: UIElementID.limitsProviderSelect, action: 'click', category: 'navigation', target: 'all' })
                    setSelected('all')
                  }}
                >
                  {s('limitsAllProviders')}
                </button>
                {providers.map((provider) => (
                  <button
                    key={provider.id}
                    type="button"
                    aria-pressed={effectiveSelection === provider.id}
                    onClick={() => {
                      if (effectiveSelection !== provider.id) uiActions.record({ element: UIElementID.limitsProviderSelect, action: 'click', category: 'navigation', target: provider.id })
                      setSelected(provider.id)
                    }}
                  >
                    <ProviderIcon provider={providerOf({ agent: provider.id, name: provider.name })} size={13} tinted />
                    <span>{provider.name}</span>
                  </button>
                ))}
              </div>
            )}

            <div className="limits-providers">
              {shownProviders.map((provider) => (
                <ProviderLimitsCard
                  key={provider.id}
                  provider={provider}
                  canRefresh={canRefresh && online && Boolean(commandProjectID)}
                  pendingRefresh={refreshingTarget === 'all' || refreshingTarget === provider.id}
                  onRefresh={() => void triggerRefresh(provider.id)}
                />
              ))}
            </div>

            {timeZone && (
              <p className="limits-timezone">
                {t(`Время: ${timeZone}`, `Time zone: ${timeZone}`)}
              </p>
            )}
          </div>
        )}
      </div>
    </section>
  )
}

function ProviderLimitsCard({
  provider,
  canRefresh,
  pendingRefresh,
  onRefresh,
}: {
  provider: RemoteAccountLimitProvider
  canRefresh: boolean
  pendingRefresh: boolean
  onRefresh: () => void
}) {
  const isRefreshing = provider.refreshing === true || pendingRefresh
  const isConnectingOnDemand = provider.connectsOnDemand === true && !provider.connected && provider.connecting === true
  const scope = providerScope(provider.id)
  const checkedAt = formatLocalTimestamp(provider.fetchedAt)
  const hasSnapshot = provider.fetchedAt != null || provider.buckets.length > 0 || provider.ordinaryUsageAllowed != null
  const refreshAllowed = canRefresh && !isRefreshing && canRefreshProvider(provider)

  return (
    <section className="limits-provider-card" aria-label={provider.name}>
      <header className="limits-provider-head">
        <div className="limits-provider-title">
          <ProviderIcon provider={providerOf({ agent: provider.id, name: provider.name })} size={16} tinted />
          <h2>{provider.name}</h2>
          {!provider.authenticated && !isConnectingOnDemand && (
            <span className="limits-status-pill muted">{s('limitsNotSignedIn')}</span>
          )}
          {provider.authenticated && !provider.connected && !isConnectingOnDemand && (
            <span className="limits-status-pill attention">{s('macOffline')}</span>
          )}
        </div>
        {canRefresh && (
          <button
            type="button"
            className="icon-button small"
            disabled={!refreshAllowed}
            onClick={onRefresh}
            aria-label={t(`Обновить лимиты ${provider.name}`, `Refresh ${provider.name} limits`)}
            title={s('limitsRefresh')}
          >
            {isRefreshing ? <span className="spinner small" aria-hidden="true" /> : <Icon name="refresh" size={14} />}
          </button>
        )}
      </header>

      {scope && <p className="limits-scope">{scope}</p>}

      {isConnectingOnDemand ? (
        <div className="limits-state">
          <span className="spinner small" aria-hidden="true" />
          <span>{t(`Подключаю ${provider.name}…`, `Connecting ${provider.name}…`)}</span>
        </div>
      ) : !provider.authenticated ? (
        <p className="limits-muted">{providerSignIn(provider.id)}</p>
      ) : (
        <>
          {!provider.connected && (
            <div className="limits-notice attention" role="status">
              <Icon name="warning" size={14} />
              <span>{s('limitsDisconnected')}</span>
            </div>
          )}
          {provider.error && (
            <div className="limits-notice problem" role="alert">
              <Icon name="warning" size={14} />
              <span>{provider.error}</span>
            </div>
          )}
          {hasSnapshot ? (
            <>
              {provider.ordinaryUsageAllowed === false && (
                <div className="limits-notice attention" role="status">
                  <Icon name="warning" size={14} />
                  <span>{s('limitsOrdinaryUnavailable')}</span>
                </div>
              )}
              {provider.buckets.length === 0 ? (
                <p className="limits-muted">{s('limitsNoBuckets')}</p>
              ) : (
                <div className="limits-buckets">
                  {provider.buckets.map((bucket) => (
                    <div key={bucket.id} className="limits-bucket">
                      <h3>{bucket.name}</h3>
                      {bucket.windows.length === 0 ? (
                        <p className="limits-muted">{s('limitsNoWindows')}</p>
                      ) : (
                        <div className="limits-windows">
                          {bucket.windows.map((window) => (
                            <LimitWindowRow key={window.id} window={window} />
                          ))}
                        </div>
                      )}
                    </div>
                  ))}
                </div>
              )}
              {checkedAt && (
                <p className="limits-checked">
                  {t(`Проверено: ${checkedAt}`, `Checked: ${checkedAt}`)}
                </p>
              )}
            </>
          ) : isRefreshing ? (
            <div className="limits-state">
              <span className="spinner small" aria-hidden="true" />
              <span>{s('limitsChecking')}</span>
            </div>
          ) : !provider.error ? (
            <p className="limits-muted">{s('limitsNotReceived')}</p>
          ) : null}
        </>
      )}
    </section>
  )
}

function LimitWindowRow({ window }: { window: RemoteLimitWindow }) {
  const title = limitWindowTitle(window)
  const remaining = window.remainingPercent != null ? Math.max(0, Math.min(100, Math.round(window.remainingPercent))) : null
  const low = remaining != null && remaining <= 10
  const resetsAt = formatLocalTimestamp(window.resetsAt)

  return (
    <div className="limits-window">
      <div className="limits-window-head">
        <span className="limits-window-title">{title}</span>
        <span className={'limits-window-pct' + (low ? ' low' : '')}>
          {remaining != null ? t(`${remaining}% осталось`, `${remaining}% remaining`) : s('limitsNoData')}
        </span>
      </div>
      {remaining != null && (
        <div
          className="limits-bar"
          role="progressbar"
          aria-valuenow={remaining}
          aria-valuemin={0}
          aria-valuemax={100}
          aria-label={t(`${title}: осталось ${remaining}%`, `${title}: ${remaining}% remaining`)}
        >
          <div className={'limits-bar-fill' + (low ? ' low' : '')} style={{ width: `${remaining}%` }} />
        </div>
      )}
      <div className="limits-window-reset">
        {resetsAt ? t(`Обновление: ${resetsAt}`, `Resets: ${resetsAt}`) : s('limitsResetUnknown')}
      </div>
    </div>
  )
}
