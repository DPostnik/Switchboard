// Dev-only stand-in for the sync engine: commands change the sample data in memory and never leave the page.
import type { EngineLike } from '../components/engineLike'
import type { AttachmentUpload } from '../protocol/attachment'
import { commands, handoffCommandProposalID, handoffLaunchPrefix, handoffPlanClosePrefix, handoffPlanDequeuePrefix, handoffPlanPausePrefix, handoffPlanStepActionPrefix, isHandoffControlText, isQueueControlText, queueEditFullPrefix, queuePromoteAllPrefix, queuePromotePrefix, queueSendAllNowPrefix, queueSendNowPrefix, validateCommand } from '../protocol/commands'
import { chatKey, receiptKey } from '../protocol/receipts'
import type { RemoteArchiveChat, RemoteArchiveChatDetail, RemoteArchiveList, RemoteAutonomyState, RemoteBacklogCard, RemoteBacklogDetail, RemoteBackupConfig, RemoteBackupStatus, RemoteChat, RemoteChatHistoryPage, RemoteCommand, RemoteDevice, RemoteHandoffLaunch, RemoteHandoffPlan, RemoteHandoffPlanStepAction, RemoteOverviewCard, RemoteOverviewCardBody, RemoteProject, RemoteProjectChatsPage, RemoteQueuedMessageDetail, RemoteSkillsList, RemoteTurnDetail, RemoteTurnDetailSection, RemoteWorkDetail } from '../protocol/types'
import { mergeTranscript } from '../protocol/messages'
import { isMessageCommand, retryCommand, trackOutgoing } from '../protocol/outgoing'
import { idleVoice, settledOutgoing, type EngineState } from '../sync/engine'
import { compareSidebarChats } from '../protocol/snapshot'
import { previewArchive, previewBacklogDetails, previewCardBody, previewHistory, previewHistoryChat, previewOwner, previewQueueTexts, previewSkills, previewState, previewTurnDetail, previewTurnSummary, previewUnlistedChats } from './fixtures'

/** Backlog actions that start work on the Mac; the others, such as `close`, settle the card. */
const startingActions = new Set(['retry', 'fixMerge', 'resume'])

/** The card after the Mac took the action, or nothing when the action settles it. */
function afterBacklogAction(card: RemoteBacklogCard, action: string): RemoteBacklogCard[] {
  if (!startingActions.has(action)) return []
  return [{
    ...card, category: 'working', tag: 'Выполняется', warns: null, digest: card.digest + ':' + action, actions: [], secondaryActions: ['stop'],
    confirmation: null, reasonCode: null, matchedFiles: null, error: null, texts: { ...card.texts, en: { ...card.texts?.en, tag: 'In progress' } },
  }]
}

const hasBackupStorage = (status: RemoteBackupStatus) => (status.remoteProvider === 'google_drive' ? status.googleDriveConfigured === true : status.credentialsConfigured)

/** Smaller than on the Mac, so that the sample archive has a second page. */
const archivePageSize = 6
const archiveMessagePage = 10
const projectChatsPage = 30
const historyPage = 20

export class PreviewEngine implements EngineLike {
  readonly owner = previewOwner
  /** Active chats that the snapshot leaves out. */
  private unlisted = previewUnlistedChats
  private state: EngineState = this.withChatCounts(PreviewEngine.initialState())
  private listeners = new Set<() => void>()
  private voiceTimers: ReturnType<typeof setTimeout>[] = []

  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener)
    return () => this.listeners.delete(listener)
  }
  getState = (): EngineState => this.state

  /** `send=slow|fail|unknown|reject`: what happens to the first attempt of every message. */
  private readonly outcome = new URLSearchParams(location.search).get('send')
  private refused = new Set<string>()

  /** `mac=offline` hides the Mac's Presence; `restart=pending|restarting` announces an app restart;
   *  `server=offline` drops the server connection after the first sync. */
  private static initialState(): EngineState {
    const state = previewState()
    const params = new URLSearchParams(location.search)
    if (params.get('mac') === 'offline') state.macs = new Map()
    const restart = params.get('restart')
    if (restart === 'pending' || restart === 'restarting') state.macs = new Map([...state.macs.keys()].map((id) => [id, restart]))
    if (params.get('server') === 'offline') return { ...state, connection: 'offline', macs: new Map() }
    return state
  }

  private set(patch: Partial<EngineState>): void {
    this.state = { ...this.state, ...patch }
    if (patch.devices) this.state = this.withChatCounts(this.state)
    this.state.outgoing = settledOutgoing(this.state)
    for (const listener of this.listeners) listener()
  }

  private withChatCounts(state: EngineState): EngineState {
    return {
      ...state,
      devices: state.devices.map((device) => {
        const chats = [...device.snapshot.chats, ...this.unlisted]
        return { ...device, snapshot: { ...device.snapshot, projects: device.snapshot.projects.map((project) => ({ ...project, chatCount: chats.filter((chat) => chat.project === project.id).length })) } }
      }),
    }
  }

  private updateProject(id: string, change: (project: RemoteProject) => RemoteProject): void {
    this.set({
      devices: this.state.devices.map((device) => ({
        ...device, snapshot: { ...device.snapshot, projects: device.snapshot.projects.map((project) => (project.id === id ? change(project) : project)) },
      })),
    })
  }

  private updateChat(id: string, change: (chat: RemoteChat) => RemoteChat | null): void {
    const devices = this.state.devices.map((device): RemoteDevice => ({
      ...device,
      snapshot: { ...device.snapshot, chats: device.snapshot.chats.flatMap((chat) => (chat.id === id ? [change(chat)].filter((value): value is RemoteChat => value !== null) : [chat])) },
    }))
    this.set({ devices })
  }

  private addChat(chat: RemoteChat): void {
    this.set({ devices: this.state.devices.map((device) => ({ ...device, snapshot: { ...device.snapshot, chats: [chat, ...device.snapshot.chats] } })) })
  }

  private updateBackup(change: (status: RemoteBackupStatus) => RemoteBackupStatus): void {
    this.set({
      devices: this.state.devices.map((device) => ({
        ...device,
        snapshot: {
          ...device.snapshot,
          projects: device.snapshot.projects.map((project) => (project.backupStatus ? { ...project, backupStatus: change(project.backupStatus) } : project)),
        },
      })),
    })
  }

  private updateAutonomy(change: (autonomy: RemoteAutonomyState) => RemoteAutonomyState): void {
    for (const project of this.state.devices.flatMap((device) => device.snapshot.projects)) {
      if (project.autonomy) this.updateProject(project.id, (value) => ({ ...value, autonomy: change(project.autonomy!) }))
    }
  }

  private setStatus(id: string, status: string): void {
    this.set({ commands: this.state.commands.map((command) => (command.id === id ? { ...command, status } : command)) })
  }

  watch(): void {}

  async checkConnection(deviceID?: string): Promise<void> {
    if (this.state.checkingConnection) return
    this.set({ checkingConnection: true, checkResult: null })
    await new Promise((resolve) => setTimeout(resolve, 1200))
    const device = deviceID?.toLowerCase()
    this.set({ checkingConnection: false, checkResult: device ? { device, outcome: this.state.macs.has(device) ? 'restored' : 'unreachable' } : null })
  }

  async markRead(device: string, project: string, chat: string, completionID: string): Promise<boolean> {
    if (!completionID) return false
    const key = chatKey(device, chat)
    try {
      validateCommand(commands.markRead({ owner: this.owner, device, project }, chat, completionID))
    } catch {
      return false
    }
    this.set({ readCompletions: { ...this.state.readCompletions, [key]: completionID } })
    this.updateChat(chat, (current) => (current.unreadCompletionID === completionID
      ? { ...current, unread: null, unreadCompletionID: null }
      : current))
    return true
  }

  isBlocked(key: string): boolean {
    return this.state.inFlight.has(key) || this.state.receipts.blocking(key) !== undefined
  }

  async perform(make: (owner: string) => RemoteCommand, upload?: AttachmentUpload): Promise<RemoteCommand | null> {
    const command = make(this.owner)
    const key = receiptKey(command)
    if (this.isBlocked(key)) return null
    if (upload) command.attachment_ids = [crypto.randomUUID()]
    try {
      validateCommand(command)
    } catch {
      this.set({ chatErrors: { ...this.state.chatErrors, [key]: { ru: 'Команда не прошла проверку.', en: 'The command failed validation.' } } })
      return null
    }
    const chat = this.chat(command.chat)
    const message = isMessageCommand(command)
    this.set({
      inFlight: new Set([...this.state.inFlight, key]),
      ...(message ? { outgoing: trackOutgoing(this.state.outgoing, command, mergeTranscript(null, chat?.messages ?? [])) } : {}),
    })
    if (upload) {
      for (const fraction of [0.25, 0.6, 1]) {
        upload.progress(fraction)
        await new Promise((resolve) => setTimeout(resolve, 180))
      }
    } else {
      await new Promise((resolve) => setTimeout(resolve, this.outcome === 'slow' ? 3000 : 350))
    }
    const inFlight = new Set(this.state.inFlight)
    inFlight.delete(key)
    if (message && !this.refused.has(command.text) && (this.outcome === 'fail' || this.outcome === 'unknown')) {
      this.refused.add(command.text)
      if (this.outcome === 'unknown') this.set({ inFlight, receipts: this.state.receipts.record(command) })
      else this.set({ inFlight, outgoing: this.state.outgoing.map((item) => (item.command.id === command.id ? { ...item, status: 'failed' } : item)) })
      return null
    }
    this.deliver(command, inFlight)
    return command
  }

  private chat(id: string): RemoteChat | undefined {
    return this.state.devices.flatMap((device) => device.snapshot.chats).find((chat) => chat.id === id)
  }

  private deliver(command: RemoteCommand, inFlight = this.state.inFlight): void {
    this.set({ inFlight, commands: [command, ...this.state.commands], own: new Set([...this.state.own, command.id]) })
    // An offline Mac leaves the command in the queue.
    if (!this.state.macs.size) return
    const pace = this.outcome === 'slow' ? 5 : 1
    setTimeout(() => this.setStatus(command.id, 'claimed'), 700 * pace)
    setTimeout(() => {
      if (this.outcome === 'reject' && isMessageCommand(command) && !this.refused.has(command.text)) {
        this.refused.add(command.text)
        this.setStatus(command.id, 'rejected')
      } else this.apply(command)
    }, 1400 * pace)
  }

  async retry(id: string): Promise<void> {
    const item = this.state.outgoing.find((value) => value.command.id === id)
    if (!item) return
    const command = this.state.receipts.contains(id) ? item.command : retryCommand(item, this.chat(item.command.chat))
    this.set({ receipts: this.state.receipts.remove(id), outgoing: this.state.outgoing.map((value) => (value === item ? { ...item, command, status: 'pending' } : value)) })
    this.deliver(command)
  }

  forget(id: string): void {
    this.set({ receipts: this.state.receipts.remove(id), outgoing: this.state.outgoing.filter((item) => item.command.id !== id) })
  }

  async downloadOriginal(): Promise<Blob> {
    await new Promise((resolve) => setTimeout(resolve, 300))
    return new Blob(['preview-original'], { type: 'image/png' })
  }

  async fetchWorkDetail(_device: string, _chat: string, target: 'subagent' | 'task', id: string): Promise<RemoteWorkDetail> {
    if (!this.state.macs.size) throw new Error('mac_offline')
    await new Promise((resolve) => setTimeout(resolve, 250))
    if (target === 'subagent') {
      return {
        prompt: 'Inspect AppPalette.swift and list color tokens that differ between light and dark themes.',
        steps: [
          { id: 's1', kind: 'tool', title: 'Read Sources/AppTranscript/AppPalette.swift', status: 'completed', resultText: 'Read 142 lines.' },
          { id: 's2', kind: 'tool', title: 'Grep prefers-color-scheme in Web/src/styles.css', status: 'running' },
        ],
      }
    }
    return {
      command: 'npm test -- --run',
      output: 'RUN  v2.1.8\n ✓ src/protocol/live.test.ts (7 tests) 18ms\n ✓ src/components/ChatView.test.tsx (12 tests) 144ms\n',
      outputTotalBytes: 120,
      outputTruncated: false,
      report: id === 'task-2' ? 'Exit code 0' : null,
    }
  }

  private queueTexts = new Map(Object.entries(previewQueueTexts))

  async fetchQueueMessageText(_device: string, chat: string, id: string): Promise<RemoteQueuedMessageDetail> {
    if (!this.state.macs.size) throw new Error('mac_offline')
    await new Promise((resolve) => setTimeout(resolve, 400))
    const item = this.chat(chat)?.queue?.find((value) => value.id === id)
    if (!item) return { id, notFound: true }
    return { id, text: this.queueTexts.get(id) ?? item.text, baseHash: 'preview' }
  }

  async fetchSkills(_device: string, _project: string, agent?: string | null): Promise<RemoteSkillsList> {
    if (!this.state.macs.size) throw new Error('mac_offline')
    await new Promise((resolve) => setTimeout(resolve, 250))
    return previewSkills(agent)
  }

  async fetchBacklogDetail(_device: string, project: string, item: string): Promise<RemoteBacklogDetail> {
    if (!this.state.macs.size) throw new Error('mac_offline')
    await new Promise((resolve) => setTimeout(resolve, 300))
    return { project, item, ...previewBacklogDetails[item] }
  }

  async fetchOverviewCardBody(_device: string, project: string, card: string, digest: string): Promise<RemoteOverviewCardBody> {
    if (!this.state.macs.size) throw new Error('mac_offline')
    await new Promise((resolve) => setTimeout(resolve, 500))
    return { project, card, digest, body: previewCardBody }
  }

  /** Changes every published copy of a plan. */
  private updatePlan(id: string, change: (plan: RemoteHandoffPlan) => RemoteHandoffPlan): void {
    const apply = (plan: RemoteHandoffPlan) => (plan.id === id ? change(plan) : plan)
    this.set({
      devices: this.state.devices.map((device) => ({
        ...device,
        snapshot: {
          ...device.snapshot,
          projects: device.snapshot.projects.map((project) => (project.activePlans ? { ...project, activePlans: project.activePlans.map(apply) } : project)),
          chats: device.snapshot.chats.map((chat) => (chat.handoffPlan ? { ...chat, handoffPlan: apply(chat.handoffPlan) } : chat)),
        },
      })),
    })
  }

  private applyHandoff(command: RemoteCommand): void {
    const { text } = command
    const dropProposal = (id: string | null) => this.updateChat(command.chat, (chat) => ({ ...chat, handoffs: chat.handoffs?.filter((value) => value.id !== id), state: { section: 'done' } }))
    if (text.startsWith(handoffPlanStepActionPrefix)) {
      const { planID, stepID, action } = JSON.parse(text.slice(handoffPlanStepActionPrefix.length)) as RemoteHandoffPlanStepAction
      const status = { reset_uncertain: 'staged', restore_dismissed: 'staged', skip: 'skipped', unskip: 'pending' }[action]
      this.updatePlan(planID, (plan) => ({ ...plan, steps: plan.steps.map((step) => (step.id === stepID ? { ...step, status, isDismissed: null } : step)) }))
    } else if (text.startsWith(handoffPlanDequeuePrefix)) {
      this.updatePlan(text.slice(handoffPlanDequeuePrefix.length), (plan) => ({
        ...plan, queueState: null, queuedAfterPlanID: null, queuedAfterPlanTitle: null, pausedReason: 'userPaused', pausedIsTransient: true,
      }))
    } else if (text.startsWith(handoffPlanClosePrefix)) {
      this.updatePlan(text.slice(handoffPlanClosePrefix.length), (plan) => ({ ...plan, closed: true, canClose: null }))
    } else if (text.startsWith(handoffPlanPausePrefix)) {
      this.updatePlan(text.slice(handoffPlanPausePrefix.length), (plan) => ({ ...plan, countdown: null, pausedReason: 'userPaused', pausedIsTransient: true }))
      this.updateChat(command.chat, (chat) => ({ ...chat, handoffs: chat.handoffs?.map((value) => ({ ...value, countdownSeconds: null, countdownFireAt: null })) }))
    } else if (text.startsWith(handoffLaunchPrefix)) {
      const launch = JSON.parse(text.slice(handoffLaunchPrefix.length)) as RemoteHandoffLaunch
      const proposal = this.chat(command.chat)?.handoffs?.find((value) => value.id === launch.id)
      const chatID = 'web:' + command.id
      dropProposal(launch.id)
      if (proposal?.planID) {
        this.updatePlan(proposal.planID, (plan) => ({ ...plan, countdown: null, steps: plan.steps.map((step) => (step.id === proposal.stepID ? { ...step, status: 'running', chatID } : step)) }))
      }
      // As on the Mac, the new chat comes after the card has left.
      setTimeout(() => this.addChat({
        id: chatID, project: launch.project, title: launch.title, running: true, runningSince: new Date().toISOString(), turn: 'turn-' + command.id, web: true, canQueue: true, approvals: [],
        messages: [{ id: 'preview-' + command.id, role: 'user', text: launch.prompt }], handoffProposalID: launch.id, handoffParentChatID: command.chat, handoffParentChatTitle: this.chat(command.chat)?.title,
      }), 800)
    } else if (handoffCommandProposalID(command)) dropProposal(handoffCommandProposalID(command))
  }

  private archive = previewArchive

  private archiveRow(chat: RemoteChat, query = ''): RemoteArchiveChat {
    const text = query ? chat.messages.find((message) => message.text.toLowerCase().includes(query))?.text : undefined
    const at = text ? Math.max(0, text.toLowerCase().indexOf(query) - 40) : 0
    return {
      id: chat.id, project: chat.project, title: chat.title, updated: chat.updated ?? '', agent: chat.agent, canSend: chat.worktreeMissing !== true, canDelete: true,
      ...(text ? { snippet: (at > 0 ? '…' : '') + text.slice(at, at + 140) } : {}),
    }
  }

  async fetchArchiveList(_device: string, { project, query = '', offset = 0 }: { project?: string; query?: string; offset?: number } = {}): Promise<RemoteArchiveList> {
    if (!this.state.macs.size) throw new Error('mac_offline')
    await new Promise((resolve) => setTimeout(resolve, 250))
    const words = query.trim().toLowerCase()
    const matching = this.archive.filter((chat) => (!project || chat.project === project)
      && (!words || [chat.title, ...chat.messages.map((message) => message.text)].some((text) => text.toLowerCase().includes(words))))
    const chats = matching.slice(offset, offset + archivePageSize).map((chat) => this.archiveRow(chat, words))
    const end = offset + chats.length
    return { chats, offset, total: matching.length, ...(end < matching.length ? { nextOffset: end } : {}) }
  }

  async fetchArchiveChat(_device: string, id: string, before?: string | null): Promise<RemoteArchiveChatDetail> {
    if (!this.state.macs.size) throw new Error('mac_offline')
    await new Promise((resolve) => setTimeout(resolve, 250))
    const chat = this.archive.find((value) => value.id === id)
    if (!chat) return { messages: [], notFound: true }
    const end = before ? Math.max(0, chat.messages.findIndex((message) => message.id === before)) : chat.messages.length
    const start = Math.max(0, end - archiveMessagePage)
    const messages = chat.messages.slice(start, end)
    return { chat: this.archiveRow(chat), messages, ...(start > 0 ? { before: messages[0]!.id } : {}) }
  }

  async fetchChatHistory(_device: string, id: string, before?: string | null): Promise<RemoteChatHistoryPage> {
    if (!this.state.macs.size) throw new Error('mac_offline')
    await new Promise((resolve) => setTimeout(resolve, 400))
    const all = [...(id === previewHistoryChat ? previewHistory : []), ...this.chat(id)?.messages ?? []]
    const end = before ? Math.max(0, all.findIndex((message) => message.id === before)) : all.length
    const start = Math.max(0, end - historyPage)
    const messages = all.slice(start, end)
    return {
      messages, total: all.length, turnSummaries: messages.filter((message) => message.role === 'assistant').map((message) => previewTurnSummary(message.id)),
      ...(start > 0 ? { before: messages[0]!.id } : {}),
    }
  }

  async fetchTurnDetail(_device: string, _chat: string, _turn: string, section: RemoteTurnDetailSection, opts?: { step?: string; offset?: number }): Promise<RemoteTurnDetail> {
    if (!this.state.macs.size) throw new Error('mac_offline')
    await new Promise((resolve) => setTimeout(resolve, 300))
    return previewTurnDetail(section, opts?.step, opts?.offset)
  }

  async fetchProjectChats(_device: string, project: string, offset = 0): Promise<RemoteProjectChatsPage> {
    if (!this.state.macs.size) throw new Error('mac_offline')
    await new Promise((resolve) => setTimeout(resolve, 250))
    const all = [...this.state.devices.flatMap((device) => device.snapshot.chats), ...this.unlisted].filter((chat) => chat.project === project).sort(compareSidebarChats)
    const chats = all.slice(offset, offset + projectChatsPage).map(({ messages: _messages, approvals: _approvals, ...chat }) => ({ ...chat, updated: chat.updated ?? '' }))
    const end = offset + chats.length
    return { chats, offset, total: all.length, ...(end < all.length ? { nextOffset: end } : {}) }
  }

  /** Puts an archived chat back on the list; false when the archive does not have it. */
  private restoreArchived(id: string): boolean {
    const chat = this.archive.find((value) => value.id === id)
    if (!chat) return false
    this.archive = this.archive.filter((value) => value !== chat)
    this.addChat({ ...chat, web: true, updated: new Date().toISOString(), keepActive: false, pinned: false, canArchive: true, canDelete: true, state: { section: 'done' } })
    return true
  }

  /** Takes one queued message, or all of them, out of the queue and returns the text to send. */
  private takeQueued(chatID: string, id: string | null): string {
    const taken = (this.chat(chatID)?.queue ?? []).filter((item) => id === null || item.id === id)
    this.updateChat(chatID, (chat) => {
      const queue = (chat.queue ?? []).filter((item) => !taken.includes(item))
      return { ...chat, queue: queue.length ? queue : null, queueCount: null, queuePaused: null, queueWaitReasonCode: null, queueWaitingSince: null }
    })
    return taken.map((item) => this.queueTexts.get(item.id) ?? item.text).join('\n\n')
  }

  /** What the Mac would do with the command, simulated on the sample data. */
  private apply(command: RemoteCommand): void {
    const now = new Date().toISOString()
    const message = (role: string, text: string) => ({ id: 'preview-' + Math.random().toString(36).slice(2), role, text })
    switch (command.kind) {
      case 'send':
        this.restoreArchived(command.chat)
        this.updateChat(command.chat, (chat) => ({ ...chat, running: true, runningSince: now, activity: 'Thinking', messages: [...chat.messages, { ...message('user', command.text), id: 'local-user:remote:' + command.id }] }))
        // As on the Mac, the agent's own ID replaces the temporary one.
        setTimeout(() => this.updateChat(command.chat, (chat) => ({ ...chat, messages: chat.messages.map((value) => (value.id === 'local-user:remote:' + command.id ? { ...value, id: 'agent-' + command.id } : value)) })), 1200)
        setTimeout(() => this.updateChat(command.chat, (chat) => ({ ...chat, running: false, activity: null, messages: [...chat.messages, message('assistant', 'Sample answer from the preview. **Nothing was sent** to a Mac.')] })), 2500)
        break
      case 'queue':
        if (command.text.startsWith(queueEditFullPrefix)) {
          const [id = '', , ...lines] = command.text.slice(queueEditFullPrefix.length).split('\n')
          const text = lines.join('\n')
          this.queueTexts.set(id, text)
          this.updateChat(command.chat, (chat) => ({
            ...chat, queue: chat.queue?.map((item) => (item.id === id ? { ...item, text: text.slice(0, 500), truncated: text.length > 500 ? true : null } : item)),
          }))
          break
        }
        if (command.text.startsWith(queueSendNowPrefix) || command.text === queueSendAllNowPrefix) {
          const id = command.text === queueSendAllNowPrefix ? null : command.text.slice(queueSendNowPrefix.length)
          return this.apply({ ...command, kind: 'send', text: this.takeQueued(command.chat, id) })
        }
        if (isHandoffControlText(command.text)) {
          this.applyHandoff(command)
          break
        }
        if (isQueueControlText(command.text)) break
        // The Mac sends a queued message at once when the chat is idle.
        if (!this.chat(command.chat)?.running) return this.apply({ ...command, kind: 'send' })
        this.updateChat(command.chat, (chat) => ({ ...chat, queue: [...(chat.queue ?? []), { id: 'q-' + command.id, text: command.text, command: command.id }], queueCount: (chat.queueCount ?? chat.queue?.length ?? 0) + 1 }))
        break
      case 'interrupt': {
        const text = command.text === queuePromoteAllPrefix ? this.takeQueued(command.chat, null)
          : command.text.startsWith(queuePromotePrefix) ? this.takeQueued(command.chat, command.text.slice(queuePromotePrefix.length)) : command.text
        this.updateChat(command.chat, (chat) => ({ ...chat, runningSince: now, messages: [...chat.messages, message('user', text)] }))
        break
      }
      case 'stop':
        this.updateChat(command.chat, (chat) => ({ ...chat, running: false, activity: null }))
        break
      case 'allow':
      case 'deny':
      case 'answer':
        this.updateChat(command.chat, (chat) => ({
          ...chat,
          approvals: chat.approvals.filter((value) => value.id !== command.approval),
          interactions: (chat.interactions ?? []).filter((value) => value.id !== command.approval),
        }))
        break
      case 'create':
      case 'search':
        this.addChat({
          id: command.chat, project: command.project, title: command.text.split('\n')[0].slice(0, 60), running: true, runningSince: now, turn: 'turn-' + command.id,
          messages: [message('user', command.text)], approvals: [], web: true, chatSearch: command.kind === 'search', canQueue: true,
        })
        break
      case 'restore': {
        const older = this.unlisted.find((chat) => chat.id === command.chat)
        if (older) {
          this.unlisted = this.unlisted.filter((chat) => chat !== older)
          this.addChat({ ...older, web: true })
        } else if (!this.restoreArchived(command.chat)) this.addChat({
          id: command.chat, project: command.project, title: 'Restored chat', running: false,
          messages: [message('assistant', 'This chat was restored from the archive in the preview.')], approvals: [], web: true,
        })
        break
      }
      case 'configure':
        if (command.settings?.options) {
          const next = command.settings.options
          this.updateChat(command.chat, (chat) => (chat.settings
            ? { ...chat, settings: { ...chat.settings, options: { ...chat.settings.options, ...next } } }
            : chat))
        }
        break
      case 'control': {
        const { action, job, card, cardAction, chat: target, digest: seen, backupConfig, hidden, eventID, proposalID, model, effort, projectOnly, scope, enabled, input } = JSON.parse(command.text) as { scope?: string; enabled?: boolean; input?: string; model?: string; effort?: string; projectOnly?: boolean; eventID?: string; proposalID?: string; hidden?: boolean; backupConfig?: RemoteBackupConfig; action: string; job?: string; card?: string; cardAction?: string; chat?: string; digest?: string }
        if (action === 'run_backup_now') {
          this.updateBackup((status) => ({ ...status, running: true, lastError: null, lastErrorCode: null }))
          setTimeout(() => this.updateBackup((status) => {
            const at = new Date().toISOString()
            const uploaded = status.remoteEnabled && hasBackupStorage(status)
            return {
              ...status, running: false, lastBackupAt: at, lastBackupTier: 'daily', localCount: Math.min(7, status.localCount + 1),
              ...(uploaded ? { encryptionKeyConfigured: true, remoteStatus: 'ok', lastRemoteUploadAt: at, remoteCount: Math.min(7, (status.remoteCount ?? 0) + 1) } : {}),
            }
          }), 1500)
          break
        }
        if (action === 'configure_backup' && backupConfig) {
          this.updateBackup((status) => ({
            ...status, ...backupConfig, remoteStatus: !backupConfig.remoteEnabled ? 'disabled' : hasBackupStorage({ ...status, ...backupConfig }) ? 'ok' : 'not_configured',
          }))
          break
        }
        if (action === 'resolve_autonomy_event') {
          this.updateProject(command.project, (project) => ({
            ...project, waiting: project.waiting?.filter((item) => item.id !== eventID),
            autonomyEvents: project.autonomyEvents?.map((event) => (event.id === eventID ? { ...event, resolved: true, needsAttention: false } : event)),
          }))
          break
        }
        if (action === 'set_handoff_hidden' && target) {
          this.updateChat(target, (chat) => ({ ...chat, handoffs: chat.handoffs?.map((value) => (value.id === proposalID ? { ...value, hidden: hidden === true } : value)) }))
          break
        }
        if (action === 'set_project_hidden') {
          this.updateProject(command.project, (project) => ({ ...project, hidden: hidden === true }))
          break
        }
        if (action === 'retry_queue' && target) {
          this.updateChat(target, (chat) => ({ ...chat, queuePaused: null, queueWaitReasonCode: null, queueWaitingSince: null }))
          break
        }
        if (action === 'clear_queue' && target) {
          this.updateChat(target, (chat) => ({ ...chat, queue: null, queueCount: null, queuePaused: null, queueWaitReasonCode: null, queueWaitingSince: null }))
          break
        }
        if (action === 'archive_chat' && target) {
          const chat = this.chat(target)
          if (!chat || chat.running) return this.setStatus(command.id, 'rejected')
          this.archive = [{ ...chat, updated: now }, ...this.archive]
          this.updateChat(target, () => null)
          break
        }
        if (action === 'compact_chat' && target) {
          const chat = this.chat(target)
          if (!chat || chat.running || !chat.context?.canCompact) return this.setStatus(command.id, 'rejected')
          const marker = { id: 'compact-' + command.id, afterMessageID: chat.messages.at(-1)?.id, trigger: 'manual' }
          const before = chat.context.last ?? 0, after = Math.round(before / 10)
          const place = (value: RemoteChat, patch: object) => [...(value.compactions ?? []).filter((item) => item.id !== marker.id), { ...marker, ...patch }]
          this.updateChat(target, (value) => ({
            ...value, running: true, runningSince: now, context: value.context && { ...value.context, canCompact: null }, compactions: place(value, { inProgress: true }),
          }))
          setTimeout(() => this.updateChat(target, (value) => ({
            ...value, running: false, compactions: place(value, { before, after }),
            context: value.context && {
              ...value.context, last: after, percent: value.context.window ? Math.round((after / value.context.window) * 100) : null,
              high: null, suggestCompact: null, canCompact: true, nudgeNewChat: null, nudgeTokensText: null, measuredAt: new Date().toISOString(),
            },
          })), 1500)
          break
        }
        if (action === 'set_default_model' && model) {
          for (const { id } of this.state.devices.flatMap((device) => device.snapshot.projects)) {
            if (projectOnly && id !== command.project) continue
            this.updateProject(id, (project) => (project.settings
              ? { ...project, settings: { ...project.settings, options: { ...project.settings.options, model, effort } } } : project))
          }
          break
        }
        if (action === 'delete_chat' && target) {
          if (this.chat(target)?.running) return this.setStatus(command.id, 'rejected')
          this.archive = this.archive.filter((chat) => chat.id !== target)
          this.updateChat(target, () => null)
          break
        }
        if (action === 'hand_off_autonomous_tasks' && scope) {
          const id = 'web:' + command.id
          this.addChat({
            id, project: command.project, title: 'Sort out autonomous tasks', running: true, runningSince: now, turn: 'turn-' + command.id, web: true, canQueue: true, approvals: [],
            messages: [message('user', 'Sort out the autonomous tasks below.')], state: { section: 'progress' },
          })
          this.updateAutonomy((autonomy) => ({ ...autonomy, triageChats: { ...autonomy.triageChats, [scope]: id } }))
          break
        }
        if (action === 'set_autonomy_enabled') {
          this.updateAutonomy((autonomy) => ({ ...autonomy, enabled: enabled === true }))
          break
        }
        if (action === 'set_project_autonomy_mode') {
          this.updateProject(command.project, (project) => ({ ...project, autonomyMode: input }))
          break
        }
        if (action === 'dismiss_chat_waiting' && target) {
          this.updateChat(target, (chat) => ({ ...chat, state: { section: 'done' } }))
          break
        }
        if (action === 'backlog_action') {
          this.set({
            devices: this.state.devices.map((device) => ({
              ...device,
              snapshot: {
                ...device.snapshot,
                projects: device.snapshot.projects.map((project) => (project.id === command.project && project.backlogCards
                  ? { ...project, backlogCards: project.backlogCards.flatMap((value) => (value.id === card && value.digest === seen ? afterBacklogAction(value, cardAction ?? '') : [value])) }
                  : project)),
              },
            })),
          })
          break
        }
        const digest = command.chat.slice('card:'.length)
        const runs = (value: RemoteOverviewCard): RemoteOverviewCard => (action === 'card_action' && value.id === card
          ? { ...value, run: { id: command.id, state: 'running', label: value.actions?.find((entry) => entry.id === cardAction)?.label ?? '' } }
          : action === 'unlock_card' && value.digest === digest ? { ...value, run: null } : value)
        this.set({
          devices: this.state.devices.map((device) => ({
            ...device,
            snapshot: {
              ...device.snapshot,
              projects: device.snapshot.projects.map((project) => (project.overview
                ? { ...project, overview: { ...project.overview, cards: project.overview.cards?.map(runs), routines: project.overview.routines.map((routine) => (routine.id === job ? { ...routine, status: 'running', at: now, blocker: 'running' } : routine)) } }
                : project)),
            },
          })),
        })
        break
      }
    }
    this.setStatus(command.id, 'submitted')
  }

  async checkDelivery(receipt: RemoteCommand): Promise<void> {
    this.set({ undelivered: new Set([...this.state.undelivered, receipt.id]) })
  }
  async resend(): Promise<void> {}
  discard(): void {}
  clearError(key: string): void {
    const chatErrors = { ...this.state.chatErrors }
    delete chatErrors[key]
    this.set({ chatErrors })
  }

  cancelVoice(onlyKey?: string): void {
    if (onlyKey && this.state.voice.key !== onlyKey) return
    for (const timer of this.voiceTimers) clearTimeout(timer)
    this.voiceTimers = []
    this.set({ voice: idleVoice })
  }

  async toggleVoice(deviceID: string, chatID: string, onFinal: (words: string) => void): Promise<void> {
    const device = deviceID.toLowerCase()
    const key = chatKey(device, chatID)
    if (this.state.voice.key === key) {
      if (this.state.voice.phase === 'recording') {
        const words = this.state.voice.partial || 'Sample dictated message from preview.'
        this.cancelVoice(key)
        onFinal(words)
      } else {
        this.cancelVoice(key)
      }
      return
    }
    if (this.state.voice.key || !this.state.macs.has(device)) return
    this.set({ voice: { key, phase: 'starting', partial: '' } })
    this.voiceTimers.push(
      setTimeout(() => {
        if (this.state.voice.key === key) this.set({ voice: { key, phase: 'recording', partial: '' } })
      }, 250),
      setTimeout(() => {
        if (this.state.voice.key === key) this.set({ voice: { key, phase: 'recording', partial: 'Dictating in browser preview…' } })
      }, 900),
    )
  }
}
