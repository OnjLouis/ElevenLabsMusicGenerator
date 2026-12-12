import AppKit

@MainActor
enum VersionHistory {
    static let text = """
    1.5.4

    A separate Windows 7 x64 download now receives signed updates. Music and sound effect generation on Mac is unchanged.

    1.5.3

    Command+Backspace deletes the previous word or the selected text in editable fields. Saved Music v1 settings now select Music v2.5. Previously generated audio stays available.

    1.5.2

    Added native 48 kHz WAV for non-looping Sound Effects. Existing music and sound-effect formats are unchanged. Credit Balance shows the percentage remaining and lists active overage billing and any reported charge after the reset. Status log shows the reported credits used for a sound-effect run. The Mac updater validates its working folders and preserves the previous app if rollback cannot safely finish.

    1.5.1

    Sound Effects now uses ElevenLabs SFX v3 ahead of the v2 retirement on 1 March 2027. Saved sound-effects prompts and your selected mode continue to work, with duration, looping and prompt influence preserved. Music and Video Soundtrack are unchanged.

    1.5.0

    Added Video Soundtrack: combine ordered videos, request music and sound effects, use original audio as a reference, and save a mixed soundtrack or separate tracks. Open it from File with Command-Shift-V.
    Soundtrack progress shows upload, waiting and saving stages with elapsed time. Command-Shift-R opens a stable, readable progress snapshot; generation can take several minutes even for a short video.

    1.4.4

    Maintenance release. The Windows app gains multi-letter dropdown navigation; Mac controls are unchanged.

    """

    static func make() -> (NSAlert, NSTextView) {
        let alert = NSAlert()
        alert.messageText = "Version history"
        alert.addButton(withTitle: "Close").keyEquivalent = "\u{1b}"
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let editor = NSTextView(frame: scroll.bounds)
        editor.isEditable = false
        editor.isSelectable = true
        editor.isRichText = false
        editor.isHorizontallyResizable = false
        editor.isVerticallyResizable = true
        editor.textContainer?.widthTracksTextView = true
        editor.autoresizingMask = [.width]
        editor.font = .systemFont(ofSize: NSFont.systemFontSize)
        editor.string = text
        editor.setAccessibilityLabel("Version history")
        scroll.documentView = editor
        alert.accessoryView = scroll
        alert.window.initialFirstResponder = editor
        return (alert, editor)
    }

    static func show() {
        let (alert, editor) = make()
        let window = alert.window
        DispatchQueue.main.async { window.makeFirstResponder(editor) }
        alert.runModal()
    }
}
