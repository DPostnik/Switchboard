import { useState } from 'react'
import { s, type StringKey } from '../i18n/strings'
import type { RemoteAppVersion } from '../protocol/types'
import { usePwaUpdate } from '../pwa'
import { checkLatestWeb, webBuild } from '../version'
import { formatDateTime } from './format'
import { Icon } from './Icon'

type Check = 'checking' | 'latest' | 'outdated' | 'failed'
const checkText: Record<Check, StringKey> = {
  checking: 'versionChecking', latest: 'versionLatest', outdated: 'versionOutdated', failed: 'versionCheckFailed',
}

function describeBuild(version: string, commit?: string | null, builtAt?: string | null): string {
  const built = builtAt ? new Date(builtAt) : null
  return [version, commit, built && !Number.isNaN(built.getTime()) ? formatDateTime(built) : null].filter(Boolean).join(' · ')
}

/** The loaded web build and the Mac app's build; opening it compares the loaded web build with the server. */
export function VersionInfo({ mac }: { mac: RemoteAppVersion | null | undefined }) {
  const [open, setOpen] = useState(false)
  const [check, setCheck] = useState<Check>('checking')
  const { applyUpdate } = usePwaUpdate()
  const web = webBuild()

  const toggle = () => {
    setOpen(!open)
    if (open) return
    setCheck('checking')
    checkLatestWeb().then((latest) => setCheck(latest ? 'latest' : 'outdated'), () => setCheck('failed'))
  }

  return (
    <div className="version-info">
      <button type="button" className="version-toggle" aria-expanded={open} title={s('versionDetails')} onClick={toggle}>
        <Icon name="chevronRight" size={12} className={'chevron' + (open ? ' open' : '')} />
        <span className="ellipsis">{s('versionWeb')} {web?.version ?? s('versionUnknown')} · {s('mac')} {mac?.label ?? s('versionUnknown')}</span>
      </button>
      {open && (
        <div className="version-details">
          <dl>
            <dt>{s('versionWeb')}</dt>
            <dd>{web ? describeBuild(web.version, web.commit, web.builtAt) : s('versionUnknown')}</dd>
            <dt>{s('mac')}</dt>
            <dd>{mac ? describeBuild(mac.label, mac.commit, mac.builtAt) : s('versionUnknown')}</dd>
          </dl>
          <p role="status">{s(checkText[check])}</p>
          {check === 'outdated' && <button type="button" className="button primary" onClick={applyUpdate}>{s('updateReload')}</button>}
        </div>
      )}
    </div>
  )
}
