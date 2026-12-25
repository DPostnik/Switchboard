import Foundation

/// Process-wide caches of the transcript renderer that can be rebuilt on demand.
@MainActor public enum TranscriptCaches {
    /// Drops them under memory pressure; images and inactive chat layouts are rebuilt on demand.
    public static func release() {
        TranscriptMarkdown.releaseImages()
        TranscriptScrollView.releaseMemoryPressureCaches()
    }
}
