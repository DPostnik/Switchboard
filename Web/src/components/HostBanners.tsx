import type { ReactNode } from 'react'
import { t } from '../i18n'
import { s } from '../i18n/strings'
import { commands, hostHealthDismissPrefix, hostNoticeDismissPrefix } from '../protocol/commands'
import type { RemoteCommand, RemoteDevice, RemoteHostHealthAlert } from '../protocol/types'
import { uiActions, UIElementID } from '../telemetry/uiActions'
import { ControlNotice, useControlCommand } from './ControlNotice'
import type { EngineLike } from './engineLike'
import { formatClockTime, formatFullDateTime } from './format'
import { Icon } from './Icon'

type Base = { owner: string; device: string; project: string }

/** What the Mac reports outside the chats: a crash loop of a macOS service, then the error and the warning of its window. */
export function HostBanners({ engine, device }: { engine: EngineLike; device: RemoteDevice }) {
  const { projects } = device.snapshot
  const sick = projects.find((project) => project.hostHealthAlert)
  const noticed = projects.find((project) => project.hostNotices)
  const { error, warning } = noticed?.hostNotices ?? {}
  const health = sick?.hostHealthAlert
  return (
    <>
      {sick && health && (
        <HostBanner key={health.id} engine={engine} device={device.id} project={sick.id} column={hostHealthDismissPrefix} about={health.id} tone="problem" title={s('hostHealthTitle')}
          make={(base) => commands.dismissHostHealthAlert(base, health.id)}>
          <HealthDetails alert={health} />
        </HostBanner>
      )}
      {noticed && error && (
        <HostBanner key={'error' + error} engine={engine} device={device.id} project={noticed.id} column={hostNoticeDismissPrefix} about={error} tone="problem" title={s('hostErrorTitle')}
          make={(base) => commands.dismissHostNotice(base, 'error', error)}>
          <span className="host-banner-text">{error}</span>
        </HostBanner>
      )}
      {noticed && warning && (
        <HostBanner key={'warning' + warning} engine={engine} device={device.id} project={noticed.id} column={hostNoticeDismissPrefix} about={warning} tone="attention" title={s('hostWarningTitle')}
          make={(base) => commands.dismissHostNotice(base, 'warning', warning)}>
          <span className="host-banner-text">{warning}</span>
        </HostBanner>
      )}
    </>
  )
}

function HealthDetails({ alert }: { alert: RemoteHostHealthAlert }) {
  const time = formatClockTime(alert.latestCrashAt)
  return (
    <>
      <span>{t(`Сбоев службы macOS syspolicyd за час: ${alert.crashCount}`, `Crashes of the macOS service syspolicyd within an hour: ${alert.crashCount}`)}</span>
      <span className="host-banner-text">
        {t('Последний отчёт: ', 'Latest report: ')}<code>{alert.latestReportName}</code>
        {time && <time dateTime={alert.latestCrashAt} title={formatFullDateTime(alert.latestCrashAt) ?? undefined}>{` · ${time}`}</time>}
      </span>
      {alert.lastFixture && <span className="host-banner-text">{t('Последняя тестовая программа: ', 'Last test program: ')}<code>{alert.lastFixture}</code></span>}
    </>
  )
}

function HostBanner({ engine, device, project, column, about, tone, title, make, children }: {
  engine: EngineLike
  device: string
  project: string
  /** Prefix of the synthetic chat column. */
  column: string
  about: string
  tone: 'problem' | 'attention'
  title: string
  make: (base: Base) => RemoteCommand
  children: ReactNode
}) {
  const control = useControlCommand(engine, device, column + project.toLowerCase(), about)
  const dismiss = () => {
    uiActions.record({ element: UIElementID.hostNoticeDismiss, action: 'dismiss', category: 'navigation', project })
    void engine.perform((owner) => make({ owner, device, project }))
  }
  return (
    <div className={'banner host-banner ' + tone} role="alert">
      <Icon name="warning" />
      <div className="banner-body">
        <strong>{title}</strong>
        {children}
        <ControlNotice engine={engine} control={control} />
      </div>
      <div className="banner-actions">
        <button type="button" className="icon-button" disabled={control.busy} onClick={dismiss} aria-label={s('dismiss')} title={s('dismiss')}>
          {control.busy ? <span className="spinner small" aria-hidden="true" /> : <Icon name="close" size={14} />}
        </button>
      </div>
    </div>
  )
}
