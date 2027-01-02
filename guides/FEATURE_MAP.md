# Switchboard Feature Map

Concise index of Switchboard's user-facing screens, panels, and flows mapped to their 1-3 primary source files. Read this once before grepping the repo; update it when adding, renaming, or moving a user-facing feature, then run `python3 scripts/check-feature-map.py`.

## 1. Window, Navigation & Modes

| Feature / User Synonyms | Primary Files |
| --- | --- |
| App entry, menu bar, window lifecycle (запуск, меню, окно) | `Sources/AppMain/WorkspaceAppMain.swift`, `Sources/AppUI/WorkspaceApp.swift`, `Sources/AppUI/AppEntry.swift` |
| Main workspace shell, split view & modes (главное окно, режимы) | `Sources/AppUI/WorkspaceView.swift`, `Sources/AppUI/WorkspaceMode.swift`, `Sources/AppUI/MainWindowScreen.swift` |
| Split-view height & layout guards (слоты, высота панелей, SplitColumn) | `Sources/AppUI/SplitLayout.swift`, `Sources/AppUI/WorkspaceWindowMotion.swift` |
| Sidebar, chat list & indicators (сайдбар, список чатов, бейджи) | `Sources/AppUI/ChatRow.swift`, `Sources/AppUI/SidebarSnapshot.swift`, `Sources/AppUI/SidebarHover.swift` |
| Toolbar & back/forward history (тулбар, история навигации) | `Sources/AppUI/WorkspaceToolbar.swift`, `Sources/AppUI/WorkspaceNavigationHistory.swift`, `Sources/AppUI/ChatNavigation.swift` |
| Command palette `Cmd+K` (палитра команд, быстрый переход) | `Sources/AppUI/CommandPaletteView.swift`, `Sources/AppCore/CommandPalette.swift` |
| Theme, palette & interface zoom (тема, цвета, масштаб) | `Sources/AppCore/AppTheme.swift`, `Sources/AppUI/AppThemeViews.swift`, `Sources/AppUI/InterfaceZoomViews.swift` |
| Attention badges & notifications (уведомления, требует внимания) | `Sources/AppUI/AttentionCenter.swift`, `Sources/AppCore/Attention.swift`, `Sources/AppUI/WorkspaceModel+Notifications.swift` |
| Fringe / Notch Island companion (островок, челка, Fringe) | `Sources/AppUI/FringeLink.swift`, `Sources/AppUI/FringeSnapshotSource.swift`, `Sources/AppCore/NotchIsland.swift` |

## 2. Overview & Coordinator

| Feature / User Synonyms | Primary Files |
| --- | --- |
| Overview home screen (Обзор, главный экран обзора) | `Sources/AppUI/OverviewView.swift`, `Sources/AppUI/OverviewModel.swift` |
| Overview category tiles, category pages & one-by-one deck (плитки категорий, страница категории, разобрать по одной) | `Sources/AppUI/OverviewCategories.swift`, `Sources/AppUI/OverviewCategoryViews.swift` |
| Overview coordinator chat (координатор обзора, чат координатора) | `Sources/AppUI/OverviewCoordinatorView.swift`, `Sources/AppUI/OverviewCoordinator.swift`, `Sources/AppUI/CoordinatorEventRouter.swift` |
| Project overview page & cards (страница проекта в обзоре, карточки) | `Sources/AppUI/ProjectOverviewView.swift`, `Sources/AppUI/ProjectOverviewCenter.swift`, `Sources/AppUI/ProjectOverviewCardActions.swift` |
| Overview action center & pending questions (вопросы, действия в обзоре) | `Sources/AppUI/OverviewActionCenter.swift`, `Sources/AppUI/OverviewQuestionRow.swift`, `Sources/AppCore/OverviewAction.swift` |
| Coordinator chat/plan/access control (управление чатами и планами) | `Sources/AppUI/CoordinatorChatControlHandling.swift`, `Sources/AppUI/CoordinatorPlanControlHandling.swift`, `Sources/AppUI/CoordinatorAccessHandling.swift` |
| Coordinator state file, clean-start context & delivery hold (состояние для координатора, `coordinator_state`, отложенная доставка) | `Sources/AppCore/CoordinatorQueueSnapshot.swift`, `Sources/AppUI/CoordinatorStateHandling.swift`, `Sources/AppCore/CoordinatorDeliveryGuard.swift` |
| 2-phase failure wakeup & 5-min idle takeover triage, audit chats (фоновый разбор сбоев, авто-ответ при простое, audit-чат) | `Sources/AppCore/CoordinatorWakeupTriage.swift`, `Sources/AppCore/CoordinatorTakeoverTriage.swift`, `Sources/AppUI/CoordinatorWakeupRouter.swift` |
| Autonomy events & Auto-ready light in Overview and Web (события автономии, «Авто-ready», «ждёт решения») | `Sources/AppUI/OverviewCategoryViews.swift`, `Sources/AppUI/AutonomyDecisionsView.swift`, `Sources/AppUI/WorkspaceModel+RemoteSnapshot.swift` |
| Backlog page on Mac and Web: filterable cards, search, actions, Overview link (страница бэклога, карточки задач, фильтры бэклога, бэклог в вебе) | `Sources/AppUI/BacklogCardsView.swift`, `Sources/AppUI/BacklogStore.swift`, `Sources/AppUI/WorkspaceModel+RemoteBacklog.swift`, `Web/src/components/BacklogCardsView.tsx` |
| Backlog & SuperWiki hub settings (бэклог, хаб задач) | `Sources/AppUI/BacklogSettings.swift`, `Sources/AppUI/BacklogStore.swift`, `Sources/AppCore/BacklogConfig.swift`, `ChatDirectoryRuntime/backlog.py`, `ChatDirectoryRuntime/backlog_inbox_reconciler.py` |

## 3. Chat Screen, Transcript & Composer

| Feature / User Synonyms | Primary Files |
| --- | --- |
| Active chat screen & cards (экран чата, полоски, карточки) | `Sources/AppUI/ChatView.swift`, `Sources/AppUI/ChatStates.swift`, `Sources/AppUI/ChatActivityStrip.swift` |
| Native transcript, markdown & tables (транскрипт, сообщения, таблицы) | `Sources/AppTranscript/NativeTranscript.swift`, `Sources/AppTranscript/TranscriptMarkdown.swift`, `Sources/AppTranscript/TranscriptTables.swift` |
| Mermaid diagrams in transcript & viewer window (диаграммы Mermaid, схемы) | `Sources/AppTranscript/TranscriptMermaid.swift`, `Sources/AppTranscript/TranscriptMermaidWindow.swift` |
| Tool call cards & activity detail (карточки тулов, детали шагов) | `Sources/AppTranscript/TranscriptToolCalls.swift`, `Sources/AppTranscript/TranscriptActivityDetail.swift`, `Sources/AppCore/ToolCallPresentation.swift` |
| Transcript minimap & scroll/reading position (миникарта, прокрутка) | `Sources/AppTranscript/TranscriptMinimap.swift`, `Sources/AppTranscript/TranscriptReadingPositions.swift` |
| Compaction divider & context window (компактификация, размер контекста) | `Sources/AppTranscript/TranscriptCompactionDivider.swift`, `Sources/AppCore/ContextCompaction.swift`, `Sources/AppCore/AgentModelContext.swift` |
| Message composer, chips & model picker (поле ввода, выбор модели, чипы) | `Sources/AppTranscript/MessageComposer.swift`, `Sources/AppUI/ComposerChips.swift`, `Sources/AppUI/ModelChip.swift` |
| Attachments & dropped files (вложения, превью) | `Sources/AppUI/ComposerAttachmentsBar.swift`, `Sources/AppTranscript/ComposerImages.swift` |
| Image viewer & chat gallery (просмотр картинок, галерея, ⌘Y) | `Sources/AppUI/ImageViewer.swift`, `Sources/AppTranscript/TranscriptImageTile.swift`, `Sources/AppTranscript/TranscriptImagePaths.swift` |
| Voice dictation (диктовка, микрофон, голос) | `Sources/AppUI/Dictation.swift`, `Sources/AppCore/Dictation.swift`, `Sources/AppTranscript/ComposerDictation.swift` |
| Skill slash-suggestions menu (подсказки скиллов, `/`) | `Sources/AppUI/SkillSuggestionMenu.swift`, `Sources/AppCore/SkillSuggestions.swift`, `Sources/AppCore/ProjectSkills.swift` |
| Turn progress, stall detection & high-context nudge (прогресс хода, зависание) | `Sources/AppUI/TurnProgressView.swift`, `Sources/AppUI/TurnProgressMonitor.swift`, `Sources/AppUI/TurnStallMonitoring.swift` |
| Turn file changes, diffs & checkpoints (изменения хода, диффы, чекпоинты) | `Sources/AppUI/TurnChangesView.swift`, `Sources/AppTranscript/TranscriptChangesCard.swift`, `Sources/AppUI/TurnCheckpointing.swift` |
| Subagents panel & timeline (субагенты, дочерние агенты) | `Sources/AppUI/SubagentsView.swift`, `Sources/AppUI/SubagentWatching.swift`, `Sources/AppCore/SubagentTimeline.swift` |
| Chat files, project files & document preview (файлы чата и проекта) | `Sources/AppUI/ChatFilesView.swift`, `Sources/AppUI/ProjectFilesView.swift`, `Sources/AppTranscript/DocumentPreview.swift` |
| Interactive questions & user answers (вопросы агента, карточки ответов, блок [!ACTION]) | `Sources/AppUI/QuestionAnswers.swift`, `Sources/AppUI/ActionView.swift`, `Sources/AppCore/StructuredActionParser.swift` |
| Inline diff comments & file links (комментарии к диффу, кликабельные ссылки) | `Sources/AppCore/DiffComments.swift`, `Sources/AppTranscript/TranscriptLinks.swift`, `Sources/AppTranscript/EditorLauncher.swift` |
| Background chats & chat-to-chat references (фоновые чаты, `switchboard-chat:`) | `Sources/AppUI/WorkspaceModel+BackgroundChats.swift`, `Sources/AppUI/ChatReference.swift`, `Sources/AppCore/ChatReferences.swift` |

## 4. Handoffs, Plans, Cross-Review & Coding Worker

| Feature / User Synonyms | Primary Files |
| --- | --- |
| Single chat handoff proposal (передача в новый чат, handoff) | `Sources/AppUI/HandoffProposalView.swift`, `Sources/AppUI/HandoffProposalHandling.swift`, `Sources/AppCore/HandoffProposals.swift` |
| Multi-step handoff plans & auto-advance (план передачи, автопродвижение) | `Sources/AppUI/HandoffPlanView.swift`, `Sources/AppUI/HandoffPlanHandling.swift`, `Sources/AppCore/HandoffPlan.swift` |
| Plan cross-review tracker (кросс-ревью плана, ревьюеры) | `Sources/AppUI/CrossReview.swift`, `Sources/AppUI/CrossReviewTrackerView.swift`, `Sources/AppCore/CrossReviewState.swift` |
| Coding worker `run_coding_worker` (кодинг-воркер, делегирование в Claude) | `Sources/AppCore/CodingWorker.swift`, `Sources/AppUI/CodingWorkerCoordinator.swift`, `Sources/ClaudeAdapter/ClaudeCodingWorker.swift` |
| Coding worker git diff & verification tracker (атрибуция диффа воркера) | `Sources/ClaudeAdapter/CodingWorkerGitAttribution.swift`, `Sources/ClaudeAdapter/CodingWorkerVerification.swift` |

## 5. Projects, Git, Worktrees & Pull Requests

| Feature / User Synonyms | Primary Files |
| --- | --- |
| Project list, header, visibility & terminal button (проекты, шапка проекта) | `Sources/AppUI/ProjectHeader.swift`, `Sources/AppUI/WorkspaceModel+Projects.swift`, `Sources/AppUI/OpenTerminalButton.swift` |
| Git status & branch switcher (ветки, статус git) | `Sources/AppUI/GitBranchViews.swift`, `Sources/AppUI/GitStatusStore.swift`, `Sources/AppCore/GitStatus.swift` |
| Chat git worktrees & warm slot pool (ворктри, отдельные ветки чата, тёплые слоты) | `Sources/AppUI/ChatWorktrees.swift`, `Sources/AppCore/GitWorktrees.swift`, `Sources/AppCore/WorktreeSlotPool.swift` |
| Pull requests panel & watcher (пул-реквесты, PR) | `Sources/AppUI/PullRequestViews.swift`, `Sources/AppUI/PullRequestStore.swift`, `Sources/AppCore/PullRequestWatch.swift` |
| Verification queue UI & running build monitor (очередь проверки, билд) | `Sources/AppUI/ProjectVerificationView.swift`, `Sources/AppUI/VerificationQueueObserver.swift`, `Sources/AppUI/RunningBuildMonitor.swift` |

## 6. Permissions, Sandbox & Access Requests

| Feature / User Synonyms | Primary Files |
| --- | --- |
| Permission model & invariants (модель прав, правила доступа) | `PERMISSIONS.md`, `Sources/AppCore/AgentRoles.swift`, `Sources/AppCore/AgentCommandPolicy.swift` |
| Project permissions & access presets UI (доступы проекта, пресеты) | `Sources/AppUI/ProjectPermissionsView.swift`, `Sources/AppCore/AccessPresets.swift`, `Sources/AppUI/WorkspaceModelPermissions.swift` |
| Settings proposals / access request cards (запросы доступа, карточки) | `Sources/AppUI/SettingsProposalView.swift`, `Sources/AppUI/WorkspaceModel+SettingsProposals.swift`, `Sources/AppCore/SettingsProposals.swift`, `ChatDirectoryRuntime/settings_proposals.py`, `Web/src/components/SettingsProposalCard.tsx` |
| External sandbox / nono, Keychain & SSH grants (внешний песочник, nono, Keychain, SSH) | `Sources/AppCore/ExternalSandbox.swift`, `Sources/AppCore/KeychainItems.swift`, `Sources/AppCore/SSHTargets.swift`, `Sources/AppCore/SettingsProposalBoundary.swift` |
| Capability ledger & access review skill (журнал доступов, разбор запросов) | `Sources/AppCore/CapabilityLedger.swift`, `ChatDirectoryRuntime/ledger.py`, `.agents/skills/access-review/SKILL.md` |

## 7. Scheduled Jobs, Queue, Limits & Archive

| Feature / User Synonyms | Primary Files |
| --- | --- |
| Scheduled jobs list & editor (расписания, кроны, регулярные задачи) | `Sources/AppUI/JobsView.swift`, `Sources/AppUI/JobEditorView.swift`, `Sources/AppUI/JobScheduling.swift` |
| Chat-bound jobs & execution engine (выполнение расписаний, джобы) | `Sources/AppUI/ChatJobView.swift`, `Sources/AppUI/ChatScheduledExecutor.swift`, `Sources/AppCore/JobScheduler.swift` |
| Queued messages per chat (очередь сообщений в чате) | `Sources/AppUI/QueueViews.swift`, `Sources/AppUI/WorkspaceModel+Queue.swift` |
| Account limits & auto-resume (лимиты, квоты, автопродолжение) | `Sources/AppUI/AccountLimitsView.swift`, `Sources/AppUI/LimitResumeViews.swift`, `Sources/AppUI/LimitResumeScheduling.swift`, `Sources/AppUI/AccountLimitsSnapshotHandling.swift`, `Sources/AppCore/AccountLimitsSnapshot.swift`, `ChatDirectoryRuntime/limits.py` |
| Release pool, parked branches, common build and restart (пул выпуска, общая сборка, `park_branch`) | `Sources/AppUI/BatchPoolHandling.swift`, `Sources/AppUI/BatchReleaseCoordinator.swift`, `Sources/AppUI/BatchReleaseCoordinator+ManualLive.swift`, `Sources/AppUI/BatchIntegrator.swift`, `Sources/AppUI/ProjectVerificationView.swift` (`ReleasePoolStrip`), `Web/src/components/HostBanners.tsx` (`ReleasePoolBanner`), `Sources/AppCore/AutonomyLedger.swift`, `ChatDirectoryRuntime/batch_pool.py` |
| Chat archive, summaries & auto-archive (архив чатов, саммари) | `Sources/AppUI/ArchiveView.swift`, `Sources/AppUI/ArchiveSummaries.swift`, `Sources/AppUI/AutoArchive.swift`, `Sources/AppCore/AutoArchiveRequests.swift`, `ChatDirectoryRuntime/auto_archive.py` |
| Full-text chat search (поиск по чатам) | `Sources/AppUI/ChatSearch.swift`, `Sources/AppCore/ChatSearchIndex.swift`, `ChatDirectoryRuntime/chats.py` |
| Local semantic memory (`funes`, `switchboard_memory`, семантическая память) | `Sources/AppCore/SemanticMemory.swift`, `Sources/AppUI/WorkspaceModel+SemanticMemory.swift`, `FunesRuntime/server.py` |

## 8. Browsers & Connectors

| Feature / User Synonyms | Primary Files |
| --- | --- |
| Agent browser controls & profiles (агентный браузер, профили браузера) | `Sources/AppUI/ChatBrowserControls.swift`, `Sources/AppUI/BrowserProfilesView.swift`, `BrowserRuntime/server.py` |
| Browser assist / user sign-in handoff (помощь в браузере, вход/CAPTCHA) | `Sources/AppUI/BrowserAssistView.swift`, `Sources/AppUI/BrowserAssistCenter.swift`, `BrowserRuntime/assist.py` |
| Chrome session & cookie import (импорт сессии и куки из Chrome) | `Sources/AppUI/ChromeCookieImportView.swift`, `Sources/AppCore/ChromeSessionImportPolicy.swift`, `Sources/AppCore/ChromeCookieImporter.swift` |
| Scheduled browser import (расписание импорта сессии) | `Sources/AppUI/ScheduledBrowserImportEditor.swift`, `Sources/AppCore/ScheduledBrowserImport.swift` |
| Main browser / UserChrome extension (основной браузер, расширение Chrome) | `Sources/AppUI/UserChromeSetupView.swift`, `Sources/AppCore/UserChromeControl.swift`, `UserChromeRuntime/server.py` |
| Mail connector & settings (почта, коннектор почты) | `Sources/AppUI/MailSettingsView.swift`, `Sources/AppUI/WorkspaceModel+Mail.swift`, `MailRuntime/server.py` |

## 9. Autonomy & Self-Healing

| Feature / User Synonyms | Primary Files |
| --- | --- |
| Autonomy incident texts & intake (инциденты автономности) | `Sources/AppUI/AutonomyIncidentsView.swift`, `Sources/AppUI/AutonomyIncidentIntake.swift`, `Sources/AppCore/AutonomyModels.swift` |
| Self-healing engine & fix evaluator (самовосстановление, автофикс) | `Sources/AppUI/AutonomySelfHealingEngine.swift`, `Sources/AppUI/AutonomyVerificationRunner.swift`, `Sources/AppCore/AutonomyFixEvaluator.swift` |
| Watchdog, idle window & quota router (вотчдог, окно простоя, роутер квот) | `Sources/AppUI/AutonomyWatchdogHandling.swift`, `Sources/AppCore/AutonomyIdleWindow.swift`, `WatchdogRuntime/switchboard-watchdog.sh` |
| Plan queue "start B after A", waits & alerts (очередь планов, запустить после, план в очереди) | `Sources/AppUI/AutonomyPlanQueueReconciler.swift`, `Sources/AppUI/CoordinatorPlanControlHandling.swift`, `Sources/AppUI/HandoffPlanView.swift` |
| Backlog grooming & item filter (разбор бэклога, фильтр решений, дайджест решений) | `Sources/AppUI/AutonomyBacklogGroomingHandling.swift`, `Sources/AppCore/AutonomyBacklogGroomer.swift` |
| Decisions tile texts & focused review modal: backlog and crash incidents (решения по бэклогу, ждут решения, окно разбора, сбои) | `Sources/AppUI/AutonomyDecisionsView.swift`, `Sources/AppUI/AutonomyDecisionsModalView.swift` |
| Autonomous backlog execution & Overview runs (автономное выполнение бэклога, готовые ветки, слить и закрыть, передать задачи агенту с веба) | `Sources/AppUI/AutonomyBacklogExecutor.swift`, `Sources/AppUI/AutonomyBacklogRunsView.swift`, `Sources/AppUI/WorkspaceModel+RemoteBacklog.swift` |
| Autonomous deployment lane: drain, restart, soak, Retry Publish, Revert (автономная установка и публикация, повторить публикацию, вернуть прошлую сборку) | `Sources/AppUI/AutonomyDeploymentCoordinator.swift`, `Sources/AppUI/AutonomyBacklogExecutor.swift`, `Sources/AppUI/AutonomyBacklogRunsView.swift` |
| Coordinator-Assistant core: policy, action gate, read-only investigator, engine, kill switch, briefing, redo, feature recap & video guides, multi-project opt-in, `deliveryBoundary` (`own`/`client`), remote API, decision history & evals (брифинг, что нового, видеогайд, переделка решений, граница доставки, клиентский проект, ассистент координатора, гейт действий, инвестигатор, kill switch, проверка ассистента) | `Sources/AppCore/AssistantPolicy.swift`, `Sources/AppCore/AssistantActionGate.swift`, `Sources/AppCore/HostGitReadOnlyHandler.swift`, `Sources/AppUI/AssistantInvestigator.swift`, `Sources/AppUI/AssistantEngine.swift`, `Sources/AppCore/AssistantBriefing.swift`, `Sources/AppUI/WorkspaceModel+AssistantBriefing.swift`, `Sources/AppCore/AssistantVideoGuideRunner.swift`, `ChatDirectoryRuntime/app_state.py`, `Sources/AppCore/AssistantEvalFixture.swift`, `Sources/AppUI/AssistantEvalRig.swift`, `scripts/eval-assistant.py`, `scripts/import-assistant-eval.py`, `Web/src/components/ProjectSettingsPage.tsx` |

## 10. Settings, App Lifecycle & Provider Adapters

| Feature / User Synonyms | Primary Files |
| --- | --- |
| Root settings, search & advanced tab (настройки приложения, поиск настроек) | `Sources/AppUI/RootSettingsView.swift`, `Sources/AppUI/SettingsSearch.swift`, `Sources/AppUI/SettingsAdvanced.swift` |
| Project settings, MCP servers & editors (настройки проекта, MCP, редакторы) | `Sources/AppUI/ProjectSettingsView.swift`, `Sources/AppUI/AgentServersView.swift`, `Sources/AppUI/EditorSettings.swift` |
| App state store & persistence (база метаданных, сохранение состояния) | `Sources/AppUI/WorkspaceModel.swift`, `Sources/AppUI/WorkspaceModelStores.swift`, `Sources/AppCore/AppStore.swift` |
| Nightly local & encrypted Google Drive or S3/R2 SQLite backups (бэкапы, дампы баз, Cloudflare R2, rclone) | `Sources/AppCore/SQLiteBackupManager.swift`, `Sources/AppCore/RcloneGoogleDriveTransport.swift`, `Sources/AppUI/WorkspaceModel+Backups.swift`, `Sources/AppUI/BackupSettingsView.swift`, `Web/src/components/SettingsPage.tsx` |
| Cold chat sessions in Google Drive: offload, restore & queue retries (выгрузка старых сессий, восстановление сессии) | `Sources/AppUI/WorkspaceModel+ColdOffload.swift`, `Sources/AppCore/ColdSessionOffloadManager.swift`, `Sources/AppCore/ColdOffloadRequests.swift`, `ChatDirectoryRuntime/cold_offload.py`, `Sources/AppCore/SessionArchive.swift`, `Sources/AppUI/ChatView.swift`, `Sources/AppUI/BackupSettingsView.swift` |
| App restart, keep-awake & orphan cleanup (перезапуск приложения, App Nap) | `Sources/AppUI/AppRestart.swift`, `Sources/AppUI/KeepAwake.swift`, `Sources/AppUI/OrphanProcesses.swift` |
| Engine compatibility & version policy (совместимость CLI, версии) | `Sources/AppUI/EngineCompatibilityView.swift`, `Sources/AgentContract/AgentVersionPolicy.swift`, `Sources/AppCore/CompatibilityDrift.swift` |
| Claude Code adapter (адаптер Claude) | `Sources/ClaudeAdapter/ClaudeIntegration.swift`, `Sources/ClaudeAdapter/ClaudeWire.swift`, `Sources/ClaudeAdapter/ClaudePermissions.swift` |
| Codex adapter (адаптер Codex) | `Sources/CodexAdapter/CodexIntegration.swift`, `Sources/CodexAdapter/CodexClient.swift`, `Sources/CodexAdapter/CodexEvents.swift` |
| Antigravity / ACP adapter (адаптер Antigravity, ACP) | `Sources/ACPAdapter/ACPIntegration.swift`, `Sources/ACPAdapter/ACPConnection.swift`, `Sources/ACPAdapter/ACPTurn.swift` |
| Stopped tasks under nono: leftover mediated commands (остановка фоновых задач под nono) | `Sources/AppCore/MediatedCommandReaper.swift` |
| Unified app logs & diagnostics (логи приложения, диагностика) | `Sources/AppUI/AppLog.swift`, `ChatDirectoryRuntime/host_tools.py` |
| Host health & syspolicyd crash loop alert (здоровье хоста, сбои syspolicyd) | `Sources/AppCore/HostHealthMonitor.swift`, `Sources/AppUI/HostHealthWatching.swift` |
| Host resource limits, dynamic config & build slot pool (лимиты хоста, `host-resources.json`, слоты сборок) | `Sources/AppCore/HostResourceConfig.swift`, `Sources/AppUI/HostResourcesWatching.swift`, `ChatDirectoryRuntime/host_resources.py`, `ChatDirectoryRuntime/host_locks.py` |
| Local UI action & UX friction tracking (трекинг действий UI, анализ трения) | `Sources/AppCore/UIActionLedger.swift`, `Sources/AppUI/WorkspaceModel+UIActions.swift`, `Web/src/telemetry/uiActions.ts`, `ChatDirectoryRuntime/ui_actions.py` |

## 11. Web & Mobile Remote

| Feature / User Synonyms | Primary Files |
| --- | --- |
| Mac mobile remote host, snapshots & live Mac load for the web Overview (удаленный доступ с телефона, хост, нагрузка Mac в вебе) | `Sources/AppUI/MobileRemoteHost.swift`, `Sources/AppUI/WorkspaceModel+RemoteCommands.swift`, `Sources/AppUI/WorkspaceModel+RemoteBacklog.swift`, `Sources/AppUI/WorkspaceModel+RemoteSnapshot.swift`, `Sources/AppCore/RemoteWork.swift`, `Sources/AppCore/RemoteTurnHistory.swift`, `Sources/AppCore/RemoteHostLoad.swift` |
| Direct Tailscale remote host, auth, settings, snapshots, attachments, file/diff/media previews, preview tunnel, bridge relay, confirmation gate & Web transport (прямой доступ по Tailscale, MacBook, спаривание, транспорт, просмотр файлов и diff, ссылки на файлы в чате, превью-туннель, ретрансляция моста, подтверждение опасных действий) | `Sources/DirectRemote/DirectRemoteServer.swift`, `Sources/DirectRemote/DirectRemoteSnapshot.swift`, `Sources/DirectRemote/DirectAttachmentsHandler.swift`, `Sources/DirectRemote/DirectFilePreviewHandler.swift`, `Sources/DirectRemote/PreviewTunnelHandler.swift`, `Sources/DirectRemote/BridgeRelayHandler.swift`, `Sources/DirectRemote/TailscaleServeManager.swift`, `Sources/DirectRemote/DirectRemoteAuth.swift`, `Sources/AppCore/DirectConfirmationGate.swift`, `Sources/AppUI/DirectRemoteHost.swift`, `Sources/AppUI/DirectRemoteSettingsView.swift`, `Web/src/components/DirectPairScreen.tsx`, `Web/src/components/DevServersStrip.tsx`, `Web/src/components/DirectBridgeContext.tsx`, `Web/src/components/DirectActionsContext.tsx`, `Web/src/components/DirectFileDrawer.tsx`, `Web/src/protocol/transport.ts`, `Web/src/protocol/supabaseTransport.ts`, `Web/src/protocol/directTransport.ts`, `Web/src/protocol/localhostLinks.ts`, `Web/src/protocol/fileLinks.ts`, `Web/src/protocol/remoteEditors.ts` |
| MacBook Bridge menu-bar helper, localhost preview forwarding, SSH terminal launcher, web code blocks in the terminal & `switchboard://` URL router (мост на MacBook, проброс портов, превью localhost, SSH терминал, команда из веба в терминал) | `Sources/BridgeApp/BridgeAppMain.swift`, `Sources/BridgeApp/BridgeMenuBarView.swift`, `Sources/BridgeCore/BridgeTunnelEngine.swift`, `Sources/BridgeCore/PortConflictResolver.swift`, `Sources/BridgeCore/LocalSocketOwnerVerifier.swift`, `Sources/BridgeCore/SSHTerminalLauncher.swift`, `Sources/SwitchboardShared/TerminalPrefill.swift`, `Sources/BridgeCore/BridgeURLRouter.swift` |
| Mobile push & realtime transport (пуши на телефон, realtime) | `Sources/AppUI/MobilePushCenter.swift`, `Sources/AppCore/MobileRemote.swift`, `Sources/AppCore/MobileRealtime.swift` |
| Web app shell, sidebar, settings, project settings, overview & its Shipped page (веб-версия, мобильный веб, обзор, страница «Вышло», настройки, настройки проекта в вебе) | `Web/src/App.tsx`, `Web/src/components/Workspace.tsx`, `Web/src/components/HostBanners.tsx`, `Web/src/components/OverviewPage.tsx`, `Web/src/components/AssistantBriefing.tsx`, `Web/src/components/ShadowReviewBar.tsx`, `Web/src/components/OverviewCards.tsx`, `Web/src/components/NewCoordinatorView.tsx`, `Web/src/components/DecisionsModal.tsx`, `Web/src/components/LimitsPage.tsx`, `Web/src/components/SettingsPage.tsx`, `Web/src/components/ProjectSettingsPage.tsx` |
| Web archive page & on-demand search (архив чатов в вебе, поиск по архиву) | `Web/src/components/ArchivePage.tsx`, `Sources/AppUI/MobileRemoteHost.swift`, `Sources/AppUI/WorkspaceModel+RemoteSnapshot.swift` |
| Web routines page, run history & schedule text (рутины в вебе, расписания, история запусков, пауза, проверка лимита) | `Web/src/components/RoutinesPage.tsx`, `Web/src/protocol/scheduleRule.ts`, `Sources/AppUI/WorkspaceModel+RemoteCommands.swift`, `Sources/AppUI/WorkspaceModel+RemoteSnapshot.swift` |
| Web chat view, composer, sheets & handoff cards (чат и поле ввода в вебе) | `Web/src/components/ChatView.tsx`, `Web/src/components/TurnDetails.tsx`, `Web/src/components/AgentPlanCard.tsx`, `Web/src/components/ChatWorkBar.tsx`, `Web/src/components/ChatRestartIndicator.tsx`, `Web/src/components/Composer.tsx`, `Web/src/components/ContextIndicator.tsx`, `Web/src/components/SkillMenu.tsx`, `Web/src/components/HandoffCard.tsx`, `Web/src/components/HandoffPlanCard.tsx`, `Web/src/components/SheetModal.tsx` |
| Web answer markdown, drawn tables, copy actions & sources (оформление ответов в вебе, копирование, таблицы, источники) | `Web/src/components/markdown.ts`, `Web/src/components/markdownHelpers.ts`, `Web/src/components/ChatView.tsx` |
| Web image & video lightbox for chat file links (просмотр картинок и видео в вебе) | `Web/src/components/MessageImages.tsx`, `Sources/AppUI/RemoteGeneratedImagePreviews.swift`, `Sources/AppUI/RemoteSlideArchive.swift` |
| Web Mermaid diagrams & zoom lightbox (диаграммы Mermaid в вебе) | `Web/src/components/MermaidBlock.tsx`, `Web/src/components/mermaid.ts` |
| Web design feedback overlay, `?remarq=1` & Settings switch (WebRemarq, разметка элементов, голосовой фидбэк) | `Web/src/remarq.ts`, `Web/src/components/SettingsPage.tsx` |
| Web sync engine, reachability & PWA (синхронизация, офлайн, PWA) | `Web/src/sync/engine.ts`, `Web/src/components/useReachability.ts`, `Web/src/pwa.ts` |

## 12. MCP Runtimes & Repo Tooling

| Feature / User Synonyms | Primary Files |
| --- | --- |
| Switchboard chats MCP server (`switchboard_chats` тулы) | `ChatDirectoryRuntime/server.py`, `ChatDirectoryRuntime/handoff.py`, `ChatDirectoryRuntime/chat_control.py` |
| Shared verification queue (`verify-project.py`, очередь публикации) | `scripts/verify-project.py`, `scripts/verification_queue.py`, `scripts/verification-README.md` |
| Fast Swift lint & test runner (линтер, запуск тестов) | `scripts/lint-swift.py`, `scripts/test.sh`, `guides/testing.md` |
| App build, version & release scripts (сборка, версия, релиз) | `scripts/build-app.sh`, `scripts/app-version.py`, `scripts/release.sh` |
| Feature map path check (проверка карты фич) | `scripts/check-feature-map.py`, `guides/FEATURE_MAP.md` |

## 13. Key Developer Guides & Contracts

| Topic | Primary Files |
| --- | --- |
| User workflows, autonomy DoD & UX expectations (сценарии пользователя) | `guides/USER_WORKFLOWS.md` |
| Agent rules & project invariants | `AGENTS.md`, `PERMISSIONS.md`, `app-identity.json` |
| Building, signing & app restart flow | `guides/building.md`, `guides/app-restart.md`, `guides/renaming.md` |
| Testing discipline, tags & CI | `guides/testing.md`, `guides/ci.md`, `.swiftlint.yml` |
| Permissions architecture & nono mediation | `guides/permissions/channel3-tools.md`, `guides/permissions/nono-mediation.md` |
| MCP tool & prompt overhead audit/proposal | `guides/mcp-tool-audit-proposal.md`, `scripts/audit-mcp-tools.py` |
| Localization (`L10n.text` RU/EN) & web i18n | `Sources/SwitchboardShared/Localization.swift`, `Web/src/i18n/strings.ts` |
| Bundled agent skills & catalog installer | `Sources/AppCore/AgentCatalogInstaller.swift`, `Sources/AppUI/AgentCatalogController.swift`, `Skills` |
