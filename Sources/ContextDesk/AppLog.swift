import ContextCore
import os

/// Unified-log categories for background work that never surfaces errors in the UI.
/// Read with `log stream --predicate 'subsystem == "local.daniil.switchboard"' --level info`.
/// Prompts and generated text are never logged: only IDs, states, timings and adapter diagnostics.
enum AppLog {
    static let subsystem = "local.daniil.switchboard"
    static let chatTitle = Logger(subsystem: subsystem, category: "chat-title")
    static let turnProgress = Logger(subsystem: subsystem, category: "turn-progress")
    static let lifecycle = Logger(subsystem: subsystem, category: "lifecycle")
    static let delivery = Logger(subsystem: subsystem, category: "delivery")
    static let remote = Logger(subsystem: subsystem, category: "remote")
    static let browser = Logger(subsystem: subsystem, category: "browser")
    static let processes = Logger(subsystem: subsystem, category: "processes")
    static let ui = Logger(subsystem: subsystem, category: "ui")
    /// Developer timings, only with `PerfSignposts` set; intervals and events go through `Perf` (ContextCore).
    static var perf: Logger { Perf.log }
}
