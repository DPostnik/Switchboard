# Agent-requested app restart

Run `zsh scripts/request-app-restart.sh` from this checkout after an authorized restart is needed. It sends one request to the running instance of `build/Switchboard.app`. For another bundle, invoke that bundle's `Contents/MacOS/Switchboard --request-restart` executable directly. The CLI exits without constructing a second application model or connecting to agent state.

The receiving app waits for bootstrap, connections, active chats, handoffs, summaries, scheduled jobs and pending approvals to finish. Finish the requesting turn so it can become idle. The app saves its metadata, starts a bounded relaunch helper and follows its ordinary shutdown path. The helper waits for the old process to exit before opening the same bundle; it never force-kills an owner. Existing chat history is restored through normal startup; requests and turns are not replayed.

The app menu provides **Restart after tasks finish** and **Cancel pending restart**, localized in Russian and English. Duplicate requests coalesce while pending. Pending requests are in memory and do not survive a crash. Quitting while a restart is pending also follows the restart path; cancel the pending request first to quit without reopening. The CLI reports sending, not acknowledgement or completed relaunch; do not retry an uncertain delivery automatically. The helper gives up after 120 seconds if shutdown does not finish. LaunchServices failures cannot be displayed by an already terminated app.

This channel is local to the login session and exact bundle path. It does not grant command permissions, modify other clients' state, or run arbitrary payloads. The running app must already contain restart support; after the first build, quit with Cmd+Q and reopen manually. Building does not itself request a restart.

## Blockers and a chat that blocks its own restart

Before you request a restart, stop leftover background tasks and sub-agents of the chat, then end the turn. `request_app_restart` returns `activeBackgroundTasks` and a `warning` when the app's last snapshot shows such work; the request is still sent.

The `lifecycle` log (`app_log`) records each request, each change of what the restart waits for, each recovery step and a cancellation.

A chat that requested the restart can block it with a hung turn or a leftover background task. The app then acts in two stages, for that chat only:

1. After 120 seconds without a real turn event since the request, the app interrupts the turn, or stops the background tasks when the chat is idle. It sends this stop once.
2. If the chat is still not idle 30 seconds later, the restart no longer waits for its turn or background work. The restart ends that work, and the chat gets its usual continuation message.

A new turn event starts the count again. Time asleep does not count. A message being sent, a pending approval or question, a coding worker and a cross-review are never interrupted by this path; the count starts again when they end. Every other chat still holds the restart.

## Train batches and rollback cap

When Switchboard deploys a multi-task train batch (interactive or autonomous backlog `Owner.backlogTrain`), it performs at most **one** deploy restart for the train after the final combined verification on current `HEAD`. If post-restart soak or crash-loop detection fails and no single run is uniquely attributed, the app performs at most **one** rollback relaunch to the previous bundle via the out-of-process `WatchdogRuntime/switchboard-watchdog.sh` helper (`reverted`), or escalates to Overview (`escalated`) if rollback cannot be staged. Switchboard never enters recursive restart bisection to hunt culprits.
