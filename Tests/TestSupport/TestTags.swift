import Testing

public extension Tag {
    /// Protects user data, delivery, permissions or process lifecycle; `scripts/test.sh --critical` runs only these.
    @Tag static var critical: Self
    /// Known unreliable: excluded from normal runs; `scripts/test.sh --quarantine` runs only these and the nightly run reports them without failing.
    @Tag static var quarantine: Self
}
