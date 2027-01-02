import { useState } from 'react'
import { s, settingsProposalSkipped } from '../i18n/strings'
import { commands, projectSettingsDecision } from '../protocol/commands'
import { settingsProposalActionTarget } from '../protocol/directTransport'
import { chatKey } from '../protocol/receipts'
import type { RemoteApproval, RemoteChat, RemoteDevice, RemoteSettingsProposalItem, RemoteSettingsProposalPayload } from '../protocol/types'
import type { EngineState } from '../sync/engine'
import { uiActions, UIElementID } from '../telemetry/uiActions'
import { DirectConfirmDialog, useDirectActions } from './DirectActionsContext'
import { CollapseButton, CollapsedCard } from './Dock'
import type { EngineLike } from './engineLike'
import { commandStatusText, statusTone } from './format'
import { Icon } from './Icon'
import { approvalCommand } from './selectors'

interface ItemGroup {
  key: string
  title: string
  items: RemoteSettingsProposalItem[]
}

/** The changes by what they apply to: the whole app, then each project. */
function groupItems(items: readonly RemoteSettingsProposalItem[]): ItemGroup[] {
  const groups = new Map<string, ItemGroup>()
  for (const item of items) {
    const key = item.scope === 'app' ? 'app' : 'project:' + (item.projectID ?? item.projectName ?? '')
    const group = groups.get(key) ?? { key, title: item.scope === 'app' ? s('settingsProposalApp') : item.projectName ?? s('project'), items: [] }
    group.items.push(item)
    groups.set(key, group)
  }
  return [...groups.values()]
}

/** A settings request of an agent: every change as before -> after. A change that may widen access is applied only over the direct connection. */
export function SettingsProposalCard({ engine, state, device, chat, approval, proposal }: {
  engine: EngineLike
  state: EngineState
  device: RemoteDevice
  chat: RemoteChat
  approval: RemoteApproval
  proposal: RemoteSettingsProposalPayload
}) {
  const [collapsed, setCollapsed] = useState(false)
  const [confirming, setConfirming] = useState(false)
  /** The Mac applied it over the direct connection, and the snapshot still lists it. */
  const [applied, setApplied] = useState(false)
  const direct = useDirectActions() !== null
  const response = approvalCommand(state, device.id, chat.id, approval.id)
  const locked = applied || engine.isBlocked(chatKey(device.id, chat.id)) || (response !== undefined && response.status !== 'rejected')
  const base = { owner: engine.owner, device: device.id, project: chat.project }
  const truncated = approval.detailsTruncated === true
  const applicable = approval.canAllow && !truncated
  const needsDirect = proposal.directRequired && !direct
  const reason = proposal.reason || approval.reason
  const first = proposal.items[0]

  const record = (kind: 'allow' | 'deny') => uiActions.record({
    element: kind === 'allow' ? UIElementID.approvalAllow : UIElementID.approvalDeny,
    action: kind === 'allow' ? 'click' : 'dismiss',
    category: 'approval',
    friction: kind === 'deny' ? 'proposal_denied' : undefined,
    project: chat.project,
    chat: chat.id,
    target: approval.id,
  })
  const apply = () => {
    record('allow')
    if (proposal.directRequired) setConfirming(true)
    else void engine.perform(() => commands.allow(base, chat.id, approval.id, chat.turn, projectSettingsDecision))
  }
  const reject = () => {
    record('deny')
    void engine.perform(() => commands.deny(base, chat.id, approval.id, chat.turn))
  }

  if (collapsed) {
    return <CollapsedCard title={s('settingsProposalTitle')} onExpand={() => setCollapsed(false)}
      detail={response ? commandStatusText(response) : first ? `${first.label}: ${first.before} → ${first.after}` : reason ?? ''} />
  }
  return (
    <div className="action-card approval-card settings-proposal" role="group" aria-label={s('settingsProposalTitle')}>
      <div className="action-head">
        <Icon name="gear" size={17} className="action-icon" />
        <div className="action-title settings-proposal-title">
          <strong>{s('settingsProposalTitle')}</strong>
          <span className={'tag settings-proposal-risk ' + proposal.risk}>{s(proposal.risk === 'boundary' ? 'settingsProposalBoundary' : 'settingsProposalSafe')}</span>
        </div>
        <CollapseButton onClick={() => setCollapsed(true)} />
      </div>
      {reason && <div className="approval-reason"><strong>{s('approvalReason')}:</strong> {reason}</div>}
      <div className="settings-proposal-changes">
        {groupItems(proposal.items).map((group) => (
          <section key={group.key} className="settings-proposal-group">
            <h4>{group.title}</h4>
            <ul>
              {group.items.map((item, index) => (
                <li key={index}>
                  <div className="settings-proposal-label">
                    <strong>{item.label}</strong>
                    {item.risk === 'boundary' && <span className="tag settings-proposal-risk boundary">{s('settingsProposalBoundary')}</span>}
                  </div>
                  <div className="settings-proposal-diff">
                    <del>{item.before || '—'}</del>
                    <span aria-hidden="true">→</span>
                    <ins>{item.after || '—'}</ins>
                  </div>
                </li>
              ))}
            </ul>
          </section>
        ))}
      </div>
      {proposal.skipped && proposal.skipped.length > 0 && <div className="settings-proposal-skipped">{settingsProposalSkipped(proposal.skipped)}</div>}
      {!applicable ? <div className="action-note">{s(truncated ? 'settingsProposalTruncated' : 'cannotAllowHere')}</div>
        : needsDirect && <div className="settings-proposal-direct" role="note"><Icon name="warning" size={14} /><span>{s('settingsProposalDirectHint')}</span></div>}
      <div className="approval-buttons">
        <div className="approval-row main">
          <button type="button" className="button primary" disabled={locked || !applicable || needsDirect} onClick={apply}>{s('applySettings')}</button>
          <button type="button" className="button" disabled={locked} onClick={reject}>{s('decline')}</button>
        </div>
      </div>
      {applied && <div className="status-line ok" role="status">{s('settingsProposalApplied')}</div>}
      {response && <div className={'status-line ' + statusTone(response.status)} role="status">{commandStatusText(response)}</div>}
      {confirming && (
        <DirectConfirmDialog action="apply_settings_proposal" target={settingsProposalActionTarget({ chat: chat.id, handle: proposal.handle, digest: proposal.digest })}
          title={s('settingsProposalTitle')} danger confirmLabel={s('applySettings')} onClose={() => setConfirming(false)} onSuccess={() => setApplied(true)} />
      )}
    </div>
  )
}
