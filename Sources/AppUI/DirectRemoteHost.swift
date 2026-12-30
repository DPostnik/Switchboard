import DirectRemote

/// The app's side of the Direct Tailscale server.
@MainActor public enum DirectRemoteHost {
    /// Runs in `applicationWillTerminate`, so every registered handler must return quickly.
    public static func shutdownOnTerminate() {
        DirectRemoteLifecycle.shared.shutdown()
    }
}
