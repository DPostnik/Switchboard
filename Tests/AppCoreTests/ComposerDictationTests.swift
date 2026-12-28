import AVFoundation
import AppKit
import AppCore
import Testing
@testable import AppTranscript

@MainActor private func dictationEditor(_ text: String) -> (ComposerTextView, ComposerDictation) {
    let editor = ComposerTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 22))
    editor.isRichText = false; editor.font = .systemFont(ofSize: 14)
    editor.string = text
    editor.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
    let dictation = ComposerDictation()
    dictation.editor = editor
    return (editor, dictation)
}

@MainActor private func dimmed(_ editor: ComposerTextView, at index: Int) -> Bool {
    editor.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: index, effectiveRange: nil) != nil
}

@Test @MainActor func composerDictationReplacesThePhraseAndKeepsFinishedOnes() {
    let (editor, dictation) = dictationEditor("Начало")
    dictation.begin()
    dictation.update("при", final: false)
    #expect(editor.string == "Начало при")
    dictation.update("привет мир", final: false)
    #expect(editor.string == "Начало привет мир" && dimmed(editor, at: 8) && !dimmed(editor, at: 2))
    dictation.update("Привет, мир.", final: true)
    #expect(editor.string == "Начало Привет, мир." && !dimmed(editor, at: 8))
    dictation.update(" вторая фраза ", final: false)
    #expect(editor.string == "Начало Привет, мир. вторая фраза")
    // The caret was at the end of the text, so it follows the words.
    #expect(editor.selectedRange() == NSRange(location: (editor.string as NSString).length, length: 0))
    dictation.end()
    #expect(!dimmed(editor, at: 22))
    dictation.update("после конца", final: true)
    #expect(editor.string == "Начало Привет, мир. вторая фраза")
}

@Test @MainActor func composerDictationKeepsItsPlaceWhenTheUserEdits() {
    let (editor, dictation) = dictationEditor("ab")
    dictation.begin()
    dictation.update("слова", final: false)
    // Typed before the insertion point: the phrase moves with the text.
    editor.insertText("X", replacementRange: NSRange(location: 0, length: 0))
    editor.setSelectedRange(NSRange(location: 1, length: 0))
    dictation.update("слова дальше", final: true)
    #expect(editor.string == "Xab слова дальше")
    // The user's caret stays where the user put it.
    #expect(editor.selectedRange() == NSRange(location: 1, length: 0))
    dictation.update("фраза", final: false)
    // Typed inside the dimmed phrase: it is the user's now, and the rest of that phrase is not written over it.
    editor.insertText("!", replacementRange: NSRange(location: (editor.string as NSString).length - 1, length: 0))
    dictation.update("фраза целиком", final: false)
    dictation.update("фраза целиком", final: true)
    #expect(editor.string == "Xab слова дальше фраз!а")
    dictation.update("новая", final: true)
    #expect(editor.string == "Xab слова дальше фраз!а новая")
    // The composer's text was replaced without the dictation ending: the next words still land inside the text.
    editor.string = ""
    dictation.update("после отправки", final: true)
    #expect(editor.string == "после отправки")
}

@Test @MainActor func composerDictationRemovesItsTextOnceUnlessTheUserChangedIt() {
    let (editor, dictation) = dictationEditor("Начало")
    #expect(!dictation.removeLast())
    dictation.begin()
    dictation.update("Привет.", final: true)
    dictation.update("ещё", final: false)
    // Typed before the dictated text while it runs and after it ended: the text still goes as a whole.
    editor.insertText("X", replacementRange: NSRange(location: 0, length: 0))
    #expect(!dictation.canRemoveLast)
    dictation.end()
    editor.insertText("Y", replacementRange: NSRange(location: 0, length: 0))
    #expect(editor.string == "YXНачало Привет. ещё" && dictation.canRemoveLast)
    #expect(dictation.removeLast() && editor.string == "YXНачало")
    #expect(!dictation.removeLast() && editor.string == "YXНачало")
    // An edit inside or after the dictated text makes it the user's.
    dictation.begin()
    dictation.update("слова", final: true)
    dictation.end()
    editor.insertText("!", replacementRange: NSRange(location: (editor.string as NSString).length, length: 0))
    #expect(!dictation.removeLast() && editor.string == "YXНачало слова!")
    // The composer's text was replaced without an edit notice: nothing else is removed.
    dictation.begin()
    dictation.update("хвост", final: true)
    dictation.end()
    editor.string = "совсем другой текст здесь"
    #expect(!dictation.removeLast() && editor.string == "совсем другой текст здесь")
}

@Test @MainActor func composerEscapeGoesToTheDictationFirst() {
    let (editor, dictation) = dictationEditor("")
    var cancelled = 0, used = true
    editor.onCancel = { cancelled += 1 }
    dictation.onEscape = { used }
    editor.cancelOperation(nil)
    used = false
    editor.cancelOperation(nil)
    #expect(cancelled == 1)
}

@Test func dictationPreviewTracksCommittedAndInterimTail() {
    var preview = DictationPreview()
    #expect(preview.isEmpty)
    preview.update("  при  ", final: false)
    #expect(preview.tail() == .init(committed: "", interim: "при", truncated: false))
    preview.update("привет мир", final: false)
    #expect(preview.tail() == .init(committed: "", interim: "привет мир", truncated: false))
    preview.update("Привет, мир.", final: true)
    #expect(preview.tail() == .init(committed: "Привет, мир.", interim: "", truncated: false))
    preview.update("   ", final: true)
    #expect(preview.tail() == .init(committed: "Привет, мир.", interim: "", truncated: false))
    preview.update("вторая фраза", final: false)
    #expect(preview.tail() == .init(committed: "Привет, мир.", interim: "вторая фраза", truncated: false))

    // Trims older committed words on a word boundary while keeping the live interim phrase intact.
    preview.update("one two three four five", final: true)
    preview.update("six seven", final: false)
    let trimmed = preview.tail(limit: 20)
    #expect(trimmed == .init(committed: "four five", interim: "six seven", truncated: true))

    // When interim alone exceeds the limit, drops committed text and keeps the interim tail.
    preview.update("alpha beta gamma delta", final: false)
    #expect(preview.tail(limit: 12) == .init(committed: "", interim: "gamma delta", truncated: true))

    preview.reset()
    #expect(preview.isEmpty)
    #expect(preview.tail() == .init(committed: "", interim: "", truncated: false))
}

@Test @MainActor func dictationCaptureRejectsMissingInputDeviceWithoutCrashing() {
    let capture = DictationCapture(hasInputDevice: { false })
    #expect(!capture.isInputAvailable)
    #expect(throws: DictationCapture.Unavailable.self) {
        try capture.start(onFrame: { _ in }, onInterruption: {})
    }

    var emptyHardwareDesc = AudioStreamBasicDescription()
    let emptyHardware = AVAudioFormat(streamDescription: &emptyHardwareDesc)!
    let syntheticOutput = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
    let realHardware = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    #expect(!DictationCapture.isUsableInput(hardwareFormat: emptyHardware, outputFormat: syntheticOutput))
    #expect(!DictationCapture.isUsableInput(hardwareFormat: realHardware, outputFormat: emptyHardware))
    #expect(DictationCapture.isUsableInput(hardwareFormat: realHardware, outputFormat: realHardware))
}
