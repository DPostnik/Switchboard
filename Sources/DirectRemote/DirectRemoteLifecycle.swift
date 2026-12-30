import Foundation

/// Work the Direct Remote server must finish before the app exits, such as stopping its `tailscale serve` child.
public final class DirectRemoteLifecycle: @unchecked Sendable {
    public static let shared = DirectRemoteLifecycle()

    private let lock = NSLock()
    private var handlers: [@Sendable () -> Void] = []
    private var isShutDown = false

    public init() {}

    /// Runs `handler` once at shutdown. After shutdown it runs at once, so a late start cannot outlive the app.
    public func onShutdown(_ handler: @escaping @Sendable () -> Void) {
        let runNow = lock.withLock {
            if !isShutDown { handlers.append(handler) }
            return isShutDown
        }
        if runNow { handler() }
    }

    /// Runs the handlers synchronously, the newest first, outside the lock. Later calls do nothing.
    public func shutdown() {
        let pending = lock.withLock {
            isShutDown = true
            defer { handlers = [] }
            return handlers
        }
        for handler in pending.reversed() { handler() }
    }
}
