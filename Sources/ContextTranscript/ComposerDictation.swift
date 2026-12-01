import AppKit

/// Places dictated words in the composer's editor, from the caret where the dictation began. The phrase being spoken
/// is replaced on every update and drawn dimmed until it ends. What the user edits meanwhile keeps its place: an edit
/// before the insertion point moves it, and an edit inside the dimmed phrase leaves that phrase to the user.
@MainActor public final class ComposerDictation {
    weak var editor: ComposerTextView? { didSet { editor?.dictation = self } }
    /// Where the next words go, and how much of the text after it is the dimmed phrase.
    private var anchor = 0, pendingLength = 0
    private var active = false, writing = false
    /// The user edited the dimmed phrase: the rest of that phrase is not written.
    private var detached = false
    /// Where this dictation's text starts, and after it ends the text it left: the second Esc removes it.
    private var start = 0
    private var last: (range: NSRange, text: String)?
    /// Esc in the editor; returns whether the dictation used the key.
    public var onEscape: (() -> Bool)?
    public init() {}

    public func begin() {
        guard let editor else { return }
        anchor = NSMaxRange(editor.selectedRange()); pendingLength = 0; detached = false; active = true
        start = anchor; last = nil
    }

    public func update(_ text: String, final: Bool) {
        guard active, let editor, let storage = editor.textStorage else { return }
        if detached {
            if final { detached = false; undim(editor) }
            return
        }
        let range = NSRange(location: min(anchor, storage.length), length: min(pendingLength, storage.length - min(anchor, storage.length)))
        let before = range.location > 0 ? (storage.string as NSString).character(at: range.location - 1) : 0x0A
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let spaced = words.isEmpty || [0x20, 0x0A, 0x09].contains(before) ? words : " " + words
        // A caret at the end of the dictated text follows it; a caret the user moved away stays.
        let follows = editor.selectedRange() == NSRange(location: NSMaxRange(range), length: 0)
        writing = true
        defer { writing = false }
        guard editor.shouldChangeText(in: range, replacementString: spaced) else { return }
        storage.replaceCharacters(in: range, with: NSAttributedString(string: spaced, attributes: [
            .font: editor.font ?? .systemFont(ofSize: NSFont.systemFontSize), .foregroundColor: editor.textColor ?? .labelColor]))
        let written = NSRange(location: range.location, length: (spaced as NSString).length)
        editor.layoutManager?.removeTemporaryAttribute(.foregroundColor, forCharacterRange: written)
        if final {
            anchor = NSMaxRange(written); pendingLength = 0
        } else {
            pendingLength = written.length
            editor.layoutManager?.addTemporaryAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, forCharacterRange: written)
        }
        if follows { editor.setSelectedRange(NSRange(location: NSMaxRange(written), length: 0)) }
        editor.didChangeText()
        if follows { editor.scrollRangeToVisible(editor.selectedRange()) }
    }

    public func end() {
        guard active else { return }
        if let editor {
            let length = (editor.string as NSString).length
            let range = NSRange(location: min(start, length), length: max(0, min(anchor + pendingLength, length) - min(start, length)))
            last = range.length > 0 ? (range, (editor.string as NSString).substring(with: range)) : nil
        }
        active = false; pendingLength = 0; detached = false
        if let editor { undim(editor) }
    }

    public var canRemoveLast: Bool { last != nil }

    /// Removes the text the ended dictation left, unless the user changed it since. One undo step.
    @discardableResult public func removeLast() -> Bool {
        guard let last, let editor, let storage = editor.textStorage else { return false }
        self.last = nil
        guard NSMaxRange(last.range) <= storage.length, (storage.string as NSString).substring(with: last.range) == last.text,
              editor.shouldChangeText(in: last.range, replacementString: "") else { return false }
        storage.replaceCharacters(in: last.range, with: "")
        editor.setSelectedRange(NSRange(location: last.range.location, length: 0))
        editor.didChangeText()
        return true
    }

    private func undim(_ editor: ComposerTextView) {
        editor.layoutManager?.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: 0, length: editor.textStorage?.length ?? 0))
    }

    /// The editor is about to replace `range` with `replacement` for the user (typing, paste, delete, a dropped file).
    func editorWillChange(_ range: NSRange, replacement: String) {
        let length = (replacement as NSString).length, delta = length - range.length
        guard active else {
            // An edit before the dictated text moves it; any other edit makes it the user's text.
            if let kept = last { last = NSMaxRange(range) <= kept.range.location ? (NSRange(location: kept.range.location + delta, length: kept.range.length), kept.text) : nil }
            return
        }
        guard !writing else { return }
        if NSMaxRange(range) <= start { start += delta } else if range.location < start { start = range.location + length }
        if NSMaxRange(range) <= anchor {
            anchor += delta
        } else if range.location < anchor + pendingLength {
            detached = pendingLength > 0
            anchor = max(range.location + length, anchor + pendingLength + delta); pendingLength = 0
        }
    }
}
