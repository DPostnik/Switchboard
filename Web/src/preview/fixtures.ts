// Dev-only sample data for `?preview=1`: never imported by the production entry.
import { Receipts } from '../protocol/receipts'
import type { RemoteBacklogCard, RemoteBacklogDetail, RemoteChat, RemoteChatSettings, RemoteChatState, RemoteDevice, RemoteHandoffPlan, RemoteHandoffPlanStep, RemoteMessage, RemoteOverview, RemoteProject, RemoteSkillsList, RemoteTurnDetail, RemoteTurnDetailSection, RemoteTurnSummary } from '../protocol/types'
import type { EngineState } from '../sync/engine'

export const previewOwner = '00000000-0000-4000-8000-000000000001'
const deviceID = '11111111-1111-4111-8111-111111111111'
const switchboard = '22222222-2222-4222-8222-222222222222'
const wiki = '33333333-3333-4333-8333-333333333333'
const archiveSite = '44444444-4444-4444-8444-444444444444'

const models = [
  { id: 'gemini-4-neon', name: 'Gemini 4 Neon', agent: 'antigravity', efforts: ['low', 'medium', 'high'], defaultEffort: 'medium' },
  { id: 'gemini-3-pro', name: 'Gemini 3 Pro', agent: 'antigravity', efforts: ['low', 'medium', 'high'], defaultEffort: 'medium' },
  { id: 'claude-opus', name: 'Opus 5.5', agent: 'claude', efforts: ['low', 'medium', 'high', 'xhigh'], defaultEffort: 'medium' },
  { id: 'claude-sonnet', name: 'Sonnet 5', agent: 'claude', efforts: ['low', 'medium', 'high', 'xhigh'], defaultEffort: 'medium' },
  { id: 'gpt-codex', name: 'GPT-5.5 Codex', agent: 'codex', efforts: ['low', 'medium', 'high', 'xhigh'], defaultEffort: 'medium' },
]
const roles = [
  { id: 'reader', name: 'Reader' },
  { id: 'editor', name: 'Editor' },
  { id: 'developer', name: 'Developer' },
  { id: 'operator', name: 'Operator' },
]
const settings = (model = 'gemini-4-neon', role = 'developer', effort = 'medium'): RemoteChatSettings => ({
  options: { model, effort, access: role === 'operator' ? 'fullAccess' : 'standard', role }, projectAccess: 'standard', canEdit: true, projectRole: 'developer', roles,
})
/** Skills of the `/` list, spelled as the agent invokes them. */
export function previewSkills(agent?: string | null): RemoteSkillsList {
  const sign = agent === 'codex' ? '$' : '/'
  const skills = [
    { name: 'cross-review', description: 'Draft a plan and review it with a model from the other provider.', origin: 'bundled' },
    { name: 'handoff-plan', description: 'Split a task into a step-by-step handoff plan across separate chats.', origin: 'bundled' },
    { name: agent === 'claude' ? 'project:access-review' : 'access-review', description: 'Review refusals and access sets of the project.', origin: 'project' },
    { name: 'coding-rules', description: 'Load the coding rules before a change or a review.', origin: 'user' },
    { name: 'release-notes', description: 'Write the notes of a release from the changelog.', origin: 'user' },
  ]
  return { skills: skills.map((item) => ({ ...item, invocation: sign + item.name + ' ' })) }
}
const project = (id: string, name: string, search: boolean, attachmentVersion?: number): RemoteProject => ({
  id, name, canCreateChat: true, models, newChatModels: models, settings: settings(), canUseWeb: true, canSearchChats: search, attachmentVersion,
  roleRefusals: { antigravity: { reader: ['fileWrites', 'shell', 'network'], editor: ['shell', 'network'] } },
  ...(id === switchboard ? {
    backupStatus: {
      running: false, localEnabled: true, remoteEnabled: false, endpoint: '', bucket: '', region: 'auto', prefix: 'switchboard-backups/', nightlyHour: 3,
      credentialsConfigured: false, encryptionKeyConfigured: false, lastBackupAt: ago(5 * 3600), lastBackupTier: 'daily', lastCompressedBytes: 48_600_000,
      localCount: 6, remoteStatus: 'disabled', canControl: true, remoteProvider: 's3', googleDriveRootPath: 'Switchboard', remoteRetentionDays: 14,
      rcloneInstalled: true, googleDriveConfigured: false, keyExportConfirmed: false,
    },
    accountLimits: {
      canRefresh: true,
      providers: [
        {
          id: 'codex',
          name: 'Codex',
          connected: true,
          authenticated: true,
          fetchedAt: ago(180),
          buckets: [{
            id: 'codex',
            name: 'Codex',
            windows: [
              { id: 'primary', remainingPercent: 84, durationMinutes: 300, resetsAt: new Date(Date.now() + 2 * 3600_000).toISOString() },
              { id: 'secondary', remainingPercent: 62, durationMinutes: 10080, resetsAt: new Date(Date.now() + 4 * 86400_000).toISOString() },
            ],
          }],
        },
        {
          id: 'claude',
          name: 'Claude Code',
          connected: true,
          authenticated: true,
          connectsOnDemand: true,
          fetchedAt: ago(600),
          buckets: [{
            id: 'claude',
            name: 'Claude',
            windows: [
              { id: 'primary', remainingPercent: 8, durationMinutes: 300, resetsAt: new Date(Date.now() + 45 * 60_000).toISOString() },
              { id: 'secondary', remainingPercent: 41, durationMinutes: 10080, resetsAt: new Date(Date.now() + 3 * 86400_000).toISOString() },
            ],
          }],
        },
        {
          id: 'antigravity',
          name: 'Antigravity',
          connected: true,
          authenticated: true,
          fetchedAt: ago(90),
          buckets: [
            {
              id: 'gemini',
              name: 'Gemini',
              windows: [
                { id: 'primary', remainingPercent: 95, durationMinutes: 300, resetsAt: new Date(Date.now() + 4 * 3600_000).toISOString() },
              ],
            },
            {
              id: 'claude-gpt',
              name: 'Claude & GPT',
              windows: [
                { id: 'primary', remainingPercent: 72, durationMinutes: 300, resetsAt: new Date(Date.now() + 3 * 3600_000).toISOString() },
              ],
            },
          ],
        },
      ],
    },
  } : {}),
})

// Small 64x40 PNG gradient placeholder so preview mode renders a real message image card.
const sampleImageData = 'iVBORw0KGgoAAAANSUhEUgAAAEAAAAAoCAIAAADBrGu+AAAA20lEQVR4nNXCiUYDAACA4f9xkiTJJEmSmZmZmZmZmZmZmZmZSZIkSZKkB+hetaN73ff1Wj3H//kYCO6qMxjaU2covK/OcORAnZHooTqjsSN1xuLH6gQSLXXGkyfqTKRO1ZlMn6kzlWmrM53tqDOT66ozm++pEyycqxMqXqgTLl2qEylfqROtXKsTq96oE6/dqpOo99VJNu7USTXv1UnPPaiTmX9UJ7vwpE5u8Vmd/NKLOoXlV3WKK2/qlFbf1SmvfahTWf9Up7rxpU5t81ud+taPOo3tX3WaO3/q/++MW9N1mdf2AAAAAElFTkSuQmCC'

const ago = (seconds: number) => new Date(Date.now() - seconds * 1000).toISOString()

/** The chat whose older messages and turn details the preview serves on demand. */
export const previewHistoryChat = 'web:99999999-9999-4999-8999-999999999999'

/** Messages that the snapshot leaves on the Mac, oldest first. */
export const previewHistory: RemoteMessage[] = Array.from({ length: 30 }, (_, turn) => {
  const end = 86_400 * 3 - turn * 7_200
  return [
    { id: `h${turn}-u`, role: 'user', text: `Question ${turn + 1}: check part ${turn + 1} of the sync layer.`, at: ago(end + 95) },
    { id: `h${turn}-a`, role: 'assistant', text: `Part ${turn + 1} is fine.\n\n- The cursor moves forward only.\n- Receipts survive a reload.`, at: ago(end), duration: 95 },
  ]
}).flat()

const previewCommand = 'npm test -- --run src/protocol/live.test.ts src/protocol/messages.test.ts src/sync/engine.test.ts --reporter=verbose --coverage.enabled=false'
const previewOutput = Array.from({ length: 160 }, (_, line) => ` ✓ src/sync/engine.test.ts > Engine > case ${line + 1}: merges the delta and keeps the order of chats after a reconnect (${line % 9 + 1} ms)`).join('\n')
const previewThinking = Array.from({ length: 12 }, (_, part) => `**Checking step ${part + 1}**\n\nThe delta carries only the changed chats, so the order list decides which ones stay. I compare both with the last revision.`).join('\n\n')

export function previewTurnSummary(id: string): RemoteTurnSummary {
  return { id, actions: 46, thinking: true, thinkingSeconds: 12, planDone: 2, planTotal: 3 }
}

/** One page of a sample turn, with pages small enough to need several. */
export function previewTurnDetail(section: RemoteTurnDetailSection, step = '', offset = 0): RemoteTurnDetail {
  const page = (text: string, size: number): RemoteTurnDetail => ({
    text: text.slice(offset, offset + size), offset, totalChars: text.length, ...(offset + size < text.length ? { nextOffset: offset + size } : {}),
  })
  if (section === 'thinking') return { ...page(previewThinking, 900), thinkingSeconds: 12 }
  if (section === 'plan') {
    return { plan: { explanation: 'Check the sync layer part by part.', steps: [{ title: 'Read the engine', status: 'completed' }, { title: 'Run the tests', status: 'completed' }, { title: 'Report the result', status: 'in_progress' }] } }
  }
  if (section === 'step') {
    if (step === 'step-1') return { ...page('142 lines', 4000), title: 'Read Web/src/sync/engine.ts', inputSummary: 'Lines 1-142', status: 'completed', locations: ['…/sync/engine.ts:1'] }
    return { ...page(previewOutput, 6000), title: previewCommand, command: previewCommand, status: step === 'step-3' ? 'failed' : 'completed', exitCode: step === 'step-3' ? 1 : 0, seconds: 34, ...(step === 'step-3' ? { failed: true, capped: true } : {}) }
  }
  const steps = Array.from({ length: 46 }, (_, index) => {
    const id = `step-${index + 1}`
    if (index === 0) return { id, title: 'Read Web/src/sync/engine.ts', status: 'completed', locations: ['…/sync/engine.ts:1'], hasDetail: true }
    if (index === 3) return { id, title: 'Publish the preview', badge: 'MCP', status: 'rejected' }
    if (index === 45) return { id, title: 'Wait for the review', status: 'awaitingApproval' }
    const failed = index === 2
    return { id, title: previewCommand, command: previewCommand, status: failed ? 'failed' : 'completed', exitCode: failed ? 1 : 0, ...(failed ? { failed } : {}), seconds: 34, hasDetail: true }
  })
  const end = offset + 40
  return { steps: steps.slice(offset, end), offset, totalSteps: steps.length, ...(end < steps.length ? { nextOffset: end } : {}) }
}

const retentionAnswer = `Done: retention stays at **15 days** after the last activity.

\`\`\`mermaid
stateDiagram-v2
  [*] --> Active
  Active --> Idle: no activity
  Idle --> Active: new message
  Idle --> Deleted: 15 days
  Deleted --> [*]
\`\`\``

const longAnswer = `## Plan for the sync layer

The web client mirrors the phone: it **reads** the published snapshot and **writes** commands into \`remote_commands\`. Nothing runs in the browser.

### Steps

1. Subscribe to the \`remote:<owner>\` channel first, then read, so no change is lost.
2. Apply deltas by revision; an older revision never replaces a newer one.
3. Keep a receipt for every command until the queue reports it.
   - Receipts survive a reload.
   - A receipt blocks only its own chat.

> The Mac stays the only executor. The site never resends a command on its own.

\`\`\`ts
export function applyDelta(delta: RemoteSnapshotDelta, previous: RemoteDevice | undefined): RemoteDevice {
  if (previous && (delta.device.revision ?? 0) < (previous.revision ?? -1)) return previous
  const available = new Map<string, RemoteChat>()
  for (const chat of previous?.snapshot.chats ?? []) available.set(chat.id, chat)
  for (const chat of delta.chats ?? []) available.set(chat.id, chat)
  return { ...delta.device, snapshot: { ...delta.device.snapshot, chats: order(delta, available) } }
}
\`\`\`

| Table | Retention | Written by | Rows |
|---|---|---|---:|
| \`remote_devices\` | while access is on | Mac | 1 |
| \`remote_commands\` | 7 days | site, phone | 1,284 |
| \`remote_web_messages\` | 15 days | Mac | 12,906 |

#### Checks

- [x] Delta order matches the Swift tests
- [ ] Load test with 500 messages

See the [Supabase Realtime docs](https://supabase.com/docs/guides/realtime) for channel limits.`

const longQueuedText = Array.from({ length: 14 }, (_, index) => `${index + 1}. Check step ${index + 1} of the queue scenario and write down what the Mac shows.`).join('\n')

/** Full texts of the queued messages that the snapshot cuts, by queue ID. */
export const previewQueueTexts: Record<string, string> = { 'queue-6': longQueuedText, 'queue-9': longQueuedText }

const searchAnswer = `Found three chats about the deploy:

- [Vercel deploy for the web client](switchboard-chat:web:44444444-4444-4444-8444-444444444444) — October 30, set up the project and the rewrites.
- [Supabase migration remote_web](switchboard-chat:chat-archived-1) — November 2, 15-day retention.
- [Preview deployments and env keys](switchboard-chat:chat-archived-2) — October 28.

The first one is already open in the browser.`

const backlog: RemoteBacklogCard[] = [
  { id: 'b-1', category: 'decisions', tag: 'Нужно решение', title: 'Звуки уведомлений', detail: 'Сейчас в коде 9 типов уведомлений. Чем меньше звуков, тем быстрее их запомнить на слух.', chips: ['Средняя'], digest: '1', actions: ['approve', 'postpone', 'close'], batch: true,
    chatID: 'web:55555555-5555-4555-8555-555555555555',
    questions: [{ question: 'Какие типы уведомлений получают свой звук?', options: ['4 звука: вопрос, готово, ошибка, доступ', 'Свой звук для каждого из 9 типов', 'Один общий звук'], recommended: 0 }] },
  { id: 'b-2', category: 'decisions', tag: 'Нужно решение', title: 'Change the sandbox profile for scheduled runs', detail: 'The task changes a protected file.', chips: ['Защищённые файлы', 'Большая'], digest: '2', actions: ['coordinator', 'postpone', 'close'], questions: [] },
  ...Array.from({ length: 7 }, (_, index): RemoteBacklogCard => ({
    id: `b-1${index}`, category: 'decisions', tag: 'Нужно решение', title: `Задача бэклога ${index + 3}`, detail: 'Короткое описание задачи.', chips: [], digest: '3', actions: ['approve', 'postpone', 'close'], batch: index < 4 || null,
    questions: [{ question: 'Какой вариант выбрать?', options: ['Простой', 'Полный'], recommended: index < 4 ? 0 : null }] })),
  { id: 'run-ready:m-1', category: 'merge', tag: 'Проверено', title: 'Tidy the button padding', detail: 'Код написан и проверен. Ветка сольётся и опубликуется автоматически.\nНезависимая проверка: the change is small and matches the task.', chips: ['Опубликуется сама', 'autonomy/tidy-button-padding', 'Основная ветка ушла вперёд'], digest: '4', actions: ['deliver'], secondaryActions: ['discard'], questions: [],
    confirmation: { title: 'Собрать и опубликовать?', message: 'Соберёт и проверит ветку в очереди, затем опубликует её в main и закроет задачу.', button: 'Собрать и опубликовать' } },
  { id: 'run-stopped:s-1', category: 'attention', tag: 'Остановлено', title: 'Rename the log categories', detail: 'Проверки не прошли.\nОшибка: test suite failed.', chips: ['Код в рабочей копии', 'autonomy/rename-logs'], digest: '5', actions: ['fixMerge'], secondaryActions: ['discard'], questions: [], error: 'Свободного места для автономной задачи нет.' },
  { id: 'incident:i-1', category: 'attention', tag: 'Сбой', warns: true, title: 'Рутина «Morning search» трижды не запустилась', detail: 'Последняя ошибка: нет сети.', chips: [], digest: '9', actions: ['dismiss'], questions: [],
    texts: { en: { tag: 'Failure', title: 'The routine "Morning search" did not start three times', detail: 'Last error: no network.' } } },
  { id: 'run-active:a-1', category: 'working', tag: 'Проверяется', title: 'Refine mobile drawer animation', detail: 'Код написан. Идут сборка и тесты.', chips: ['autonomy/mobile-drawer', 'Опубликуется сама'], digest: 'verifying', actions: [], secondaryActions: ['stop'], questions: [] },
  { id: 'run-ready:y-1', category: 'merge', tag: 'Ждёт твоего решения', title: 'Уточнить правила ролей', detail: 'Код написан и проверен. Ветка меняет файлы, которые публикуются только после твоего решения.',
    chips: ['autonomy/role-rules'], digest: '6', actions: ['deliver'], secondaryActions: ['discard'], questions: [], reasonCode: 'yellowProtectedPaths',
    matchedFiles: ['PERMISSIONS.md', 'guides/permissions/roles.md', 'guides/permissions/sandbox.md', 'Sources/AppCore/AccessPresets.swift', 'Sources/AppCore/AgentRuntimeEvents.swift', 'scripts/verify-project.py'],
    diffURL: 'https://github.com/example/site/compare/main...autonomy/role-rules',
    confirmation: { title: 'Опубликовать защищённые файлы?', message: 'Соберёт и проверит ветку в очереди, затем опубликует её в main.', button: 'Собрать и опубликовать' },
    texts: { en: { tag: 'Waits for your decision', title: 'Clarify the role rules', detail: 'The code is written and verified. The branch changes files that publish only after your decision.',
      confirmation: { title: 'Publish the protected files?', message: 'Builds and verifies the branch in the queue, then publishes it to main.', button: 'Build and publish' } } } },
  // The long branch name must wrap inside a 390 px wide card.
  { id: 'run-ready:h-1', category: 'merge', tag: 'Нужно решение', warns: true, title: 'Восстановить доставку сообщений после перезапуска', detail: 'Исправление инцидента проверено и готово к публикации.',
    chips: ['switchboard/self-healing-incident-message-delivery-stalls-after-app-restart-20261229'], digest: '7', actions: ['deliver'], secondaryActions: ['discard'], questions: [], sourceCode: 'self_healing',
    confirmation: { title: 'Опубликовать исправление?', message: 'Соберёт и проверит исправление в очереди, затем опубликует его в main.', button: 'Опубликовать исправление' },
    texts: { en: { tag: 'Needs a decision', title: 'Restore message delivery after a restart', detail: 'The incident repair is verified and ready to publish.',
      confirmation: { title: 'Publish the repair?', message: 'Builds and verifies the repair in the queue, then publishes it to main.', button: 'Publish the repair' } } } },
  { id: 'run-stopped:v-1', category: 'attention', tag: 'Остановлено', title: 'Упростить проверку доступа', detail: 'Агент вышел за рамки задачи. Ничего не опубликовано.', chips: ['autonomy/access-check'], digest: '8',
    actions: ['coordinator'], secondaryActions: ['discard'], questions: [], reasonCode: 'protectedPathViolation', matchedFiles: ['AGENTS.md', 'Sources/AppCore/AccessPresets.swift'],
    texts: { en: { tag: 'Stopped', title: 'Simplify the access check', detail: 'The agent went beyond the task. Nothing was published.' } } },
]

/** Sources of the backlog decisions, by card ID. The first is longer than its card and names files. */
export const previewBacklogDetails: Record<string, Omit<RemoteBacklogDetail, 'project' | 'item'>> = {
  'b-1': {
    section: 'Уведомления', file: 'docs/backlog.md', predictedFiles: ['Sources/AppUI/NotificationSounds.swift', 'Assets/Sounds/README.md'],
    sourceText: 'Сделать разные звуки для типов уведомлений.\n\nСейчас все 9 типов звучат одинаково, поэтому на слух не понять, нужен ли ответ.\n\n- звук вопроса отличается от звука готового ответа;\n- ошибка и запрос доступа звучат заметнее;\n- в настройках можно прослушать каждый звук.',
  },
  'b-2': {
    section: 'Permissions', file: 'docs/backlog.md', predictedFiles: ['Sources/AppCore/AccessPresets.swift', 'Sources/AppCore/ScheduledRuns/VeryLongFileNameThatMustWrapInsideAPhoneWideCard.swift'],
    protectedFiles: ['Sources/AppCore/AccessPresets.swift'], sourceText: 'Scheduled runs get the same sandbox profile as chats. Give them a narrower one.',
  },
}

export const previewCardBody = 'Hello,\n\nWe would like to invite you to an interview with the design team. It takes 45 minutes.\n\nPlease choose one of the two slots below. If neither fits, reply with a time that does.\n\nBest regards,\nExample Studio'

const planChatID = 'web:dddddddd-dddd-4ddd-8ddd-dddddddddddd'
const planStep = (plan: number, position: number, title: string, fields: Partial<RemoteHandoffPlanStep> = {}): RemoteHandoffPlanStep => ({
  id: `eeeeeee${plan}-0000-4000-8000-00000000000${position}`, position, title, targetProjectID: plan === 1 ? switchboard : wiki, targetProjectName: plan === 1 ? 'switchboard' : 'super-wiki',
  prompt: '', status: 'pending', effectiveRoleName: 'Developer', ...fields,
})
const countdownEnd = ago(-120)
const webPlan: RemoteHandoffPlan = {
  id: 'eeeeeee1-0000-4000-8000-000000000000', title: 'Веб-клиент: паритет с macOS', sourceChatID: planChatID, documentPath: 'docs/web-parity.md', completedCount: 1, totalSteps: 4,
  planImmutableDigest: 'd'.repeat(64), projectID: switchboard, autoAdvanceEnabled: true,
  countdown: {
    planID: 'eeeeeee1-0000-4000-8000-000000000000', nextStepID: 'eeeeeee1-0000-4000-8000-000000000003', nextStepPosition: 3, totalSteps: 4, nextStepTitle: 'Экран Обзора', targetProjectName: 'switchboard',
    proposalID: 'preview-handoff-3', remainingSeconds: 120, fireAt: countdownEnd,
    summary: 'Боковая панель сделана: порядок проектов, скрытие и история. Тесты и сборка проходят.', nextStepNotes: 'Бери данные только из снимка. Карточку хендоффа сделай одну на все экраны.',
  },
  steps: [
    planStep(1, 1, 'Боковая панель', { status: 'completed', result: 'done', chatID: 'web:44444444-4444-4444-8444-444444444444', summary: 'Порядок проектов, скрытие и история.', commitSHA: 'c4ed7766', prompt: 'Сделай боковую панель как на Mac.' }),
    planStep(1, 2, 'Горячие клавиши', { status: 'skipped', prompt: 'Добавь горячие клавиши.' }),
    planStep(1, 3, 'Экран Обзора', { status: 'staged', prompt: 'Сделай экраны Обзора и проекта.', acceptanceCriteria: 'Всё помещается в 390 px.' }),
    planStep(1, 4, 'Проверка и публикация', { prompt: 'Проверь оба языка и опубликуй.' }),
  ],
}
const wikiPlans: RemoteHandoffPlan[] = [
  {
    id: 'eeeeeee2-0000-4000-8000-000000000000', title: 'Move the archive to the new format', sourceChatID: 'web:77777777-7777-4777-8777-777777777777', completedCount: 0, totalSteps: 2, planImmutableDigest: 'e'.repeat(64),
    projectID: wiki, autoAdvanceEnabled: true, pausedReason: 'queuedWaiting', queueState: 'waiting', queuedAfterPlanID: webPlan.id, queuedAfterPlanTitle: webPlan.title, canClose: true,
    steps: [planStep(2, 1, 'Convert the pages'), planStep(2, 2, 'Check the links')],
  },
  {
    id: 'eeeeeee3-0000-4000-8000-000000000000', title: 'Clean up the tags', sourceChatID: 'web:99999999-9999-4999-8999-999999999999', completedCount: 1, totalSteps: 3, planImmutableDigest: 'f'.repeat(64),
    projectID: wiki, canClose: true,
    steps: [
      planStep(3, 1, 'List the tags', { status: 'completed', result: 'done', chatID: 'web:99999999-9999-4999-8999-999999999999', summary: '214 tags, 37 of them unused.' }),
      planStep(3, 2, 'Merge the duplicates', { status: 'uncertain' }), planStep(3, 3, 'Delete the unused ones', { isDismissed: true }),
    ],
  },
]

const overview: RemoteOverview = {
  generatedAt: ago(300),
  cards: [
    { id: 'R-0172', kind: 'reply', title: 'Reply to Example Recruiter', summary: 'Asks about rate and start date.', body: 'Hi! Thanks for reaching out.\n\nMy rate is 100 per hour and I can start in two weeks.', url: 'https://example.com/thread/1', createdAt: ago(14_000), digest: 'a'.repeat(64),
      actions: [
        { id: 'send_reply', label: 'Send', style: 'primary', usesBody: true, input: { type: 'text', prefillsBody: true, required: true } },
        { id: 'dismiss', label: 'Do not reply', confirm: true },
      ] },
    { id: 'V-1521', kind: 'browser_assist', title: 'Example company: CAPTCHA', summary: 'The form is ready to submit. It needs your CAPTCHA.', createdAt: ago(9_000), expiresAt: ago(-250_000), digest: 'b'.repeat(64),
      actions: [{ id: 'assist_open', label: 'Open and fill', style: 'primary', blocker: 'mac' }, { id: 'skip', label: 'Skip' }],
      run: { id: '5b1f2c1e-0000-4000-8000-0000000000aa', state: 'notConfirmed', label: 'Open and fill', message: 'The handler finished, but the card did not change.', chat: 'web:44444444-4444-4444-8444-444444444444' } },
    { id: 'M-0008', kind: 'meeting', title: 'Interview with Example Studio', summary: 'Choose a time slot.', bodyOnMac: true, createdAt: ago(6_000), digest: 'c'.repeat(64),
      actions: [
        { id: 'pick_slot', label: 'Confirm slot', input: { type: 'choice', required: true, options: [{ id: 'mon', label: 'Monday 10:00' }, { id: 'tue', label: 'Tuesday 15:00' }] } },
        { id: 'accept', label: 'Accept as written', usesBody: true },
      ] },
  ],
  metrics: { title: 'Funnel', columns: ['Today', '7 days', 'Total'], rows: [{ label: 'Submitted', values: [4, 21, 12_310] }, { label: 'Replies', values: [1, 3, 28] }] },
  events: [
    { id: 'e-901', at: ago(4_000), text: 'Reply sent', tone: 'good' },
    { id: 'e-900', at: ago(6_200), text: 'Form rejected the CV file', tone: 'problem', url: 'https://example.com/job/900' },
    { id: 'e-899', at: ago(8_100), text: 'Search finished: 12 new listings', tone: 'neutral' },
  ],
  routines: [
    { id: '5b1f2c1e-0000-4000-8000-000000000001', name: 'Morning search', enabled: true, next: ago(-60_000), status: 'completed', at: ago(1_100), chat: 'web:44444444-4444-4444-8444-444444444444' },
    { id: '5b1f2c1e-0000-4000-8000-000000000002', name: 'Weekly report', enabled: false, manual: true },
    { id: '5b1f2c1e-0000-4000-8000-000000000003', name: 'Check replies', enabled: true, next: ago(-3_000), status: 'waitingForQuota', at: ago(2_000), blocker: 'quota' },
  ],
}

/** As the Mac decides it, with a one-line summary where the chat has an answer. */
function withState(value: RemoteChat): RemoteChat {
  const chat: RemoteChat = { canArchive: !value.running, canDelete: !value.running, keepActive: false, pinned: false, ...value }
  if (chat.state) return chat
  const summary = chat.messages.findLast((message) => message.role === 'assistant')?.text.split('\n')[0].replace(/[*`#]/g, '').slice(0, 160)
  const state: RemoteChatState = chat.approvals.length > 0 || (chat.handoffs ?? []).length > 0 ? { section: 'waiting', reason: 'approval' }
    : (chat.interactions ?? []).length > 0 ? { section: 'waiting', reason: 'question' }
      : chat.running ? { section: 'progress', reason: 'running' } : { section: 'done', summary }
  return { ...chat, state }
}

/** Nearly full: the Mac warns about automatic compaction, offers to compact and advises a new chat. */
const highContext: RemoteChat['context'] = {
  percent: 86, last: 860_400, window: 1_000_000, input: 5_240_000, cached: 4_716_000, cachedPercent: 90, output: 61_300, measuredAt: ago(120),
  lastRequestAt: ago(3_400), cacheTTL: 3_600, high: true, suggestCompact: true, canCompact: true, nudgeNewChat: true, nudgeTokensText: '860k',
}

const chats: RemoteChat[] = [
  {
    id: planChatID, project: switchboard, title: 'Веб-клиент: план паритета', running: false,
    messages: [
      { id: 'p1', role: 'user', text: 'Раздели паритет веб-клиента на шаги.' },
      { id: 'p2', role: 'assistant', text: 'Готово: четыре шага. Первый сделан, третий ждёт запуска.' },
    ],
    approvals: [], settings: settings(), web: true, webMessages: 2, canQueue: true, handoffPlan: webPlan,
    handoffs: [{
      id: 'preview-handoff-3', targetProjectID: switchboard, targetProjectName: 'switchboard', title: 'Экран Обзора', prompt: 'Сделай экраны Обзора и проекта.', createdAt: ago(60),
      planID: webPlan.id, stepID: webPlan.steps[2]!.id, stepPosition: 3, totalSteps: 4, countdownSeconds: 120, countdownFireAt: countdownEnd, sourceChatID: planChatID, sourceChatTitle: 'Веб-клиент: план паритета',
      previousStepSummary: webPlan.countdown!.summary, previousStepNotes: webPlan.countdown!.nextStepNotes,
    }],
    handoffChildren: [
      { id: 'web:44444444-4444-4444-8444-444444444444', title: 'Редизайн веб-клиента под нативное приложение', projectID: switchboard },
      { id: 'web:88888888-8888-4888-8888-888888888888', title: 'Archive search: Vercel deploy', projectID: switchboard },
    ],
  },
  {
    id: 'web:44444444-4444-4444-8444-444444444444', project: switchboard, title: 'Редизайн веб-клиента под нативное приложение', running: true, turn: 'turn-1',
    handoffParentChatID: planChatID, handoffParentChatTitle: 'Веб-клиент: план паритета',
    runningSince: ago(95), activity: 'Reading Sources/AppTranscript/AppPalette.swift', supportsPhotos: true,
    messages: [
      { id: 'm1', role: 'user', text: 'Приведи веб-отображение в порядок в соответствии с нативным macOS-приложением. Сайт открывают в основном с Windows.' },
      {
        id: 'm2', role: 'assistant', text: 'Сначала изучу палитру `AppPalette`, боковую панель и ленту сообщений, потом перенесу размеры и цвета в CSS.\n\nПлан:\n\n- цвета и шрифты из кода приложения;\n- светлая и тёмная темы;\n- режим предпросмотра на тестовых данных.',
        images: [...'abcdef01'].map((digit, i) => ({ id: digit.repeat(64) + '.png', name: `composer-preview-${i + 1}.png`, mimeType: 'image/png', data: sampleImageData })),
      },
    ],
    plan: {
      turnID: 'turn-1', explanation: 'Сначала палитра и размеры, затем экраны. Предпросмотр проверяю на тестовых данных.',
      steps: [
        { title: 'Изучить палитру AppPalette и боковую панель', status: 'completed' },
        { title: 'Перенести цвета и шрифты в CSS', status: 'completed' },
        { title: 'Сверить ленту сообщений с macOS-приложением в светлой и тёмной темах', status: 'in_progress' },
        { title: 'Добавить режим предпросмотра', status: 'pending' },
        { title: 'Запустить тесты и сборку', status: 'pending' },
      ],
    },
    audioJobs: [{ id: 'job-preview-1', stage: 'request-started', path: 'notes/2026-12-12-voice-memo.m4a' }],
    subagents: [
      { id: 'sub-1', title: 'Audit AppPalette color tokens', type: 'research', status: 'running', startedAt: ago(45), activity: 'Grep prefers-color-scheme in Web/src/styles.css', toolUses: 4, tokens: 12_400, pendingTools: ['grep_search'] },
      { id: 'sub-2', title: 'Verify sidebar badges', type: 'Explore', status: 'completed', startedAt: ago(180), endedAt: ago(90), activity: 'Done', toolUses: 6 },
    ],
    backgroundTasks: [
      { id: 'task-1', kind: 'shell', title: 'Web unit tests', command: 'npm test -- --run', status: 'running', startedAt: ago(30), activity: 'Running vitest suite', hasOutput: true },
    ],
    approvals: [], settings: settings(), web: true, webMessages: 2, canQueue: true, canInterrupt: true,
  },
  {
    id: 'web:55555555-5555-4555-8555-555555555555', project: switchboard, title: 'Install exact dependency versions', running: true, turn: 'turn-2', runningSince: ago(41),
    activity: 'Waiting for approval',
    messages: [
      { id: 'a1', role: 'user', text: 'Add marked 18.1.3 with an exact version and run the tests.' },
      { id: 'a2', role: 'assistant', text: 'I need to run `npm install` with an exact version. It changes `package.json` and `package-lock.json`.' },
    ],
    approvals: [{ id: 'aaaaaaaa-1111-4111-8111-aaaaaaaaaaaa', details: '$ npm install --save-exact marked@18.1.3\n\ncwd: ~/Public/self-projects/switchboard/Web\nreason: add the Markdown renderer with a pinned version', canAllow: true, canAllowTurn: true, canAllowChat: true }],
    settings: settings('gpt-codex'), web: true, webMessages: 2, canQueue: true, canInterrupt: true,
  },
  {
    id: 'web:66666666-6666-4666-8666-666666666666', project: switchboard, title: 'Где развернуть превью?', running: true, turn: 'turn-3', runningSince: ago(12),
    messages: [
      { id: 'q1', role: 'user', text: 'Подготовь превью-деплой веб-клиента.' },
      { id: 'q2', role: 'assistant', text: 'Перед деплоем нужно выбрать окружение.' },
    ],
    approvals: [],
    interactions: [{
      id: 'bbbbbbbb-2222-4222-8222-bbbbbbbbbbbb', kind: 'questions', canAnswer: true, canDecline: true,
      questions: [{
        id: 'env', header: 'Deploy', text: 'Which environment should the preview use?', required: true, allowsOther: true,
        options: [
          { label: 'Preview', description: 'A Vercel preview URL with the staging Supabase keys' },
          { label: 'Production', description: 'switchboard web domain, the live Supabase project' },
          { label: 'Local only', description: 'Build and serve on this Mac' },
        ],
      }],
    }],
    settings: settings('claude-sonnet', 'operator'), web: true, webMessages: 2,
  },
  {
    id: 'web:77777777-7777-4777-8777-777777777777', project: wiki, title: 'Разбор очереди сообщений', running: true, turn: 'turn-4', runningSince: ago(3725),
    activity: 'Running npx vitest run src/protocol',
    messages: [
      { id: 'w1', role: 'user', text: 'Проверь, как очередь переживает перезапуск приложения.' },
      { id: 'w2', role: 'assistant', text: 'Запускаю тесты протокола и читаю журнал очереди.' },
    ],
    approvals: [],
    queue: [
      { id: 'queue-1', text: 'После тестов обнови CHANGELOG и опиши поведение очереди при перезапуске.' },
      { id: 'queue-2', text: 'Добавь тест: сообщение с телефона во время паузы очереди.', command: 'cmd-phone-1' },
      { id: 'queue-3', text: 'И проверь длинные сообщения: больше 1 000 000 байт должны отклоняться ещё в браузере, до отправки в облако.' },
      { id: 'queue-6', text: longQueuedText.slice(0, 500), truncated: true },
      { id: 'queue-7', text: 'В конце пришли короткий отчёт.' },
    ],
    canQueue: true, canInterrupt: true, settings: settings(), web: true, webMessages: 2,
  },
  {
    id: 'web:88888888-8888-4888-8888-888888888888', project: switchboard, title: 'Archive search: Vercel deploy', running: false, chatSearch: true,
    messages: [
      { id: 's1', role: 'user', text: 'Find the chat where we set up the Vercel deploy in October' },
      { id: 's2', role: 'assistant', text: searchAnswer },
    ],
    approvals: [], settings: settings('claude-sonnet', 'reader'), context: {
      percent: 68, last: 136_000, window: 200_000, input: 940_000, cached: 799_000, cachedPercent: 85, output: 12_800, measuredAt: ago(300),
      lastRequestAt: ago(300), cacheTTL: 3_600, suggestCompact: true, canCompact: true,
    }, web: true, webMessages: 2,
  },
  {
    id: previewHistoryChat, project: wiki, title: 'Sync layer: deltas, receipts and retention', running: false, supportsPhotos: true, agent: 'antigravity',
    state: { section: 'progress', reason: 'background' },
    plan: {
      turnID: 'turn-5',
      steps: [
        { title: 'Read the sync engine and the delta merge', status: 'completed' },
        { title: 'Compare the cloud tables with the schema', status: 'completed' },
        { title: 'Measure delta size on a large snapshot', status: 'failed' },
        { title: 'Change the retention period', status: 'skipped' },
        { title: 'Watch the nightly cleanup run', status: 'in_progress' },
      ],
    },
    messages: [
      { id: 'l1', role: 'user', text: 'Explain how the web client keeps in sync with the Mac, with the code and a table of the cloud tables.', at: ago(9000) },
      { id: 'l2', role: 'assistant', text: longAnswer, at: ago(8800), duration: 200 },
      { id: 'l3', role: 'user', text: 'Thanks. Keep the 15-day retention.', at: ago(8000) },
      { id: 'l4', role: 'assistant', text: retentionAnswer, at: ago(7900), duration: 100 },
    ],
    totalMessages: previewHistory.length + 4, turnSummaries: [previewTurnSummary('l2'), { id: 'l4', actions: 46, thinking: true, planDone: 2, planTotal: 5 }],
    approvals: [], settings: settings(), web: true, webMessages: 4, context: highContext,
    compactions: [
      { id: 'compact-1', afterMessageID: 'l2', before: 912_000, after: 48_000, trigger: 'auto' },
      { id: 'compact-2', afterMessageID: 'l4', before: 120_400 },
    ],
  },
  {
    id: 'mac-hidden-project-chat', project: archiveSite, title: 'Landing page copy review', running: false, agent: 'claude', unread: true,
    messages: [
      { id: 'h1', role: 'user', text: 'Review the landing page copy.' },
      { id: 'h2', role: 'assistant', text: 'The copy is ready. Two headings need a shorter version.' },
    ],
    approvals: [], settings: settings('claude-opus'),
  },
  {
    id: 'web:aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', project: switchboard, title: 'Queue waits for the agent', running: false, state: { section: 'progress', reason: 'queued' },
    messages: [
      { id: 'o1', role: 'user', text: 'Check the release notes.' },
      { id: 'o2', role: 'assistant', text: 'The release notes are complete.' },
    ],
    approvals: [], queuePaused: true, queueWaitReasonCode: 'agentOffline', queueWaitingSince: ago(900),
    queue: [
      { id: 'queue-4', text: 'Add the missing changelog line.' },
      { id: 'queue-5', text: 'Then run the web tests.', command: 'cmd-phone-2' },
    ],
    queueCount: 2, canQueue: true, settings: settings(), web: true, webMessages: 2,
    context: { last: 45_000, measuredAt: ago(900) },
  },
  {
    id: 'web:cccccccc-cccc-4ccc-8ccc-cccccccccccc', project: switchboard, title: 'Paused queue with a long message', running: false, state: { section: 'progress', reason: 'queued' },
    messages: [
      { id: 'z1', role: 'user', text: 'Review the queue panel.' },
      { id: 'z2', role: 'assistant', text: 'The review was stopped before the end.' },
    ],
    approvals: [], queuePaused: true, queueWaitReasonCode: 'queuePaused', queueWaitingSince: ago(300),
    queue: [
      { id: 'queue-8', text: 'Finish the review.' },
      { id: 'queue-9', text: longQueuedText.slice(0, 500), truncated: true },
      { id: 'queue-10', text: 'Check the phone layout.', command: 'cmd-phone-3' },
      { id: 'queue-11', text: 'Write a short summary.' },
    ],
    canQueue: true, settings: settings(), web: true, webMessages: 2,
  },
  {
    id: 'web:bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb', project: switchboard, title: 'Chat with a deleted worktree', running: false,
    messages: [
      { id: 'g1', role: 'user', text: 'Update the search page in a separate worktree.' },
      { id: 'g2', role: 'assistant', text: 'The search page is updated and merged.' },
    ],
    approvals: [], worktreeMissing: true, queueWaitReasonCode: 'worktreeMissing', worktreeMissingText: 'Add a filter by project to the search page.',
    settings: settings(), web: true, webMessages: 2,
  },
]

/** Sidebar states that no chat above has. The waiting ones are in the hidden project, which Overview leaves out. */
const stateChats = ([
  ['Compare the two release builds', 'codex', { state: { section: 'progress', reason: 'limit' }, limitContinueAt: ago(-2 * 3600) }],
  ['Update the menu bar icon', 'claude', { state: { section: 'progress', reason: 'restart' }, restartWaiting: true }],
  ['Sign in to the analytics page', 'claude', { state: { section: 'waiting', reason: 'browser', summary: 'The page asks for a code from your phone.' } }],
  ['Очень длинное название чата, которое не помещается в одну строку боковой панели', 'antigravity', { state: { section: 'waiting', reason: 'failed', summary: 'The agent process ended.' } }],
  ['Rebuild the search index', 'codex', { state: { section: 'waiting', reason: 'coordinatorPaused' } }],
  ['Rename the export command', 'claude', { state: { section: 'waiting', reason: 'reply', summary: 'Should the old name keep working?' } }],
  ['Weekly dependency report', 'codex', { state: { section: 'waiting', reason: 'important', summary: 'One dependency has a security fix.' } }],
] satisfies [string, string, Partial<RemoteChat>][]).map(([title, agent, fields], index): RemoteChat => ({
  id: 'mac-state-' + (index + 1), project: fields.state?.section === 'waiting' ? archiveSite : wiki, title, agent, running: false, updated: ago(3600 * (index + 1)),
  messages: [{ id: `st-${index}`, role: 'assistant', text: 'Sample chat of the preview.' }], approvals: [], ...fields,
}))

/** Active chats that the snapshot leaves out; the sidebar loads them with `Show more`. */
export const previewUnlistedChats: RemoteChat[] = Array.from({ length: 64 }, (_, index) => ({
  id: 'mac-older-' + (index + 1), project: switchboard, title: `Older chat ${index + 1}`, agent: ['claude', 'codex', 'antigravity'][index % 3], running: false, updated: ago((4 + index) * 86_400),
  messages: [{ id: `old-${index}`, role: 'assistant', text: 'An older chat that the Mac listed for the web again.' }], approvals: [],
  canArchive: true, canDelete: true, keepActive: false, pinned: false, state: { section: 'done' },
}))

/** Archived chats, newest first; the first one has more than one page of messages. */
export const previewArchive: RemoteChat[] = [
  {
    id: 'chat-archived-1', project: switchboard, title: 'Supabase migration remote_web', running: false, agent: 'claude', updated: ago(6 * 86_400),
    messages: Array.from({ length: 12 }, (_, index) => [
      { id: `ar-u${index}`, role: 'user', text: `Step ${index + 1}: check table ${index + 1} of the migration.` },
      { id: `ar-a${index}`, role: 'assistant', text: `Table ${index + 1} is ready.\n\n- the policy allows only the owner;\n- rows expire after **15 days**.\n\n\`\`\`sql\nselect count(*) from remote_web_${index + 1};\n\`\`\`` },
    ]).flat(),
    approvals: [],
  },
  {
    id: 'chat-archived-2', project: switchboard, title: 'Preview deployments and env keys', running: false, agent: 'codex', updated: ago(11 * 86_400),
    messages: [
      { id: 'av-1', role: 'user', text: 'Настрой деплой предпросмотра на Vercel и проверь ключи окружения.' },
      { id: 'av-2', role: 'assistant', text: 'Preview deployments work. The keys come from the project settings, and none is stored in the repository.' },
    ],
    approvals: [],
  },
  ...['Weekly search report', 'Очистка старых заметок в общей базе знаний проекта и проверка всех внутренних ссылок после переноса', 'Import of meeting notes', 'Fix the broken links',
    'Rename the topics', 'Summary of the last interview', 'Backup of the wiki'].map((title, index): RemoteChat => ({
    id: 'chat-archived-' + (index + 3), project: index === 6 ? archiveSite : wiki, title, running: false, agent: 'claude', updated: ago((14 + index * 5) * 86_400),
    messages: [
      { id: `ax-${index}-1`, role: 'user', text: title },
      { id: `ax-${index}-2`, role: 'assistant', text: 'Done. The result is in the project folder.' },
    ],
    approvals: [],
  })),
]

const activeAt = (index: number) => ago(60 * (index * 37 + 2))

export const previewDevice: RemoteDevice = {
  id: deviceID, owner: previewOwner, name: 'MacBook Pro', seen: ago(20), projects: [switchboard, wiki, archiveSite], revision: 1,
  snapshot: { version: 1, projects: [{ ...project(switchboard, 'switchboard', true, 2), git: { branch: 'feature/web-sidebar-parity-step-5', ahead: 2, behind: 1, changed: 14 }, activePlans: [{ ...webPlan, countdown: null, steps: webPlan.steps.map((step) => ({ ...step, prompt: '' })) }],
      recentDone: [
        { id: 'done-1', projectID: switchboard, chatID: 'web:88888888-8888-4888-8888-888888888888', title: 'Решено: архивный поиск нашёл чат про деплой', at: ago(400) },
        { id: 'done-2', projectID: switchboard, title: 'Закрыто автоматически: лимит восстановился', at: ago(1_900) },
      ],
      autonomy: { enabled: true, breakerOpen: false, watchdogStatus: 'current', watchdogCanInstall: false }, autonomyMode: 'fullCycle',
      backlogCards: backlog, appVersion: { label: '1.2.0 (845)', commit: 'f739bcf9+', builtAt: ago(600) } }, {
      ...project(wiki, 'super-wiki', false), git: { branch: 'main' }, activePlans: wikiPlans,
      overview,
      waiting: [
        { id: 'tab-1', kind: 'browser', title: 'Morning search', detail: 'Solve the CAPTCHA on example.com' },
        { id: 'pr-1', kind: 'pullRequest', title: '#42 Update the search page', state: 'checksFailed', url: 'https://github.com/example/site/pull/42' },
        { id: 'e-1', kind: 'autonomyEvent', title: 'Chat "Publish the report" waits for your decision', detail: 'The question involves an irreversible action.', state: 'warning' },
        { id: 'n-1', kind: 'notice', title: 'Weekly report is ready', detail: 'Three sections changed.' },
      ],
      autonomyEvents: [
        { id: 'e-1', kind: 'userDecision', tone: 'warning', title: 'Chat "Publish the report" waits for your decision', detail: 'The question involves an irreversible action.', needsAttention: true, occurrences: 2, at: ago(600) },
        { id: 'e-2', kind: 'digest', tone: 'success', title: 'Finished: Update the search page', needsAttention: false, occurrences: 1, at: ago(7_200) },
      ],
      attention: [{ id: '77777777-7777-4777-8777-777777777777', kind: 'blocker', text: 'The sign-in for example.com has expired.', jobName: 'Check replies', created: ago(90_000), lastSeen: ago(3_600), occurrences: 3 }],
    }, { ...project(archiveSite, 'old-landing', false), hidden: true, folderMissing: true }], chats: [...chats.map((chat, index) => ({ ...chat, updated: activeAt(index) })), ...stateChats].map(withState) },
}

export function previewState(): EngineState {
  const lastActive: Record<string, string> = {}
  chats.forEach((chat, index) => { lastActive[chat.id] = activeAt(index) })
  return {
    connection: 'connected', error: null, checkingConnection: false, checkResult: null, synced: true, devices: [previewDevice], commands: [], own: new Set(),
    macs: new Map([[deviceID.toLowerCase(), null]]), macOfflineReason: new Map(), hostLoad: new Map(), linkFailure: null, receipts: new Receipts(), outgoing: [], settledCreations: new Set(), undelivered: new Set(), inFlight: new Set(),
    chatErrors: {}, web: {}, lastActive: { [deviceID]: lastActive }, webTables: true,
    readCompletions: {}, voice: { key: null, phase: null, partial: '' }, live: {},
  }
}
