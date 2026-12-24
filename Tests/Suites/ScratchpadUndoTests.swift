// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Combine
import SwiftUI

/// Undo stays inside its note, and a click on a task's box changes that task
/// and no other. The window is never ordered in and no note is saved.
enum ScratchpadUndoTests {
    static func run(_ suite: TestSuite) {
        _ = NSApplication.shared
        for target in ["", "note!"] { switching(suite, target: target) }
        outsideReplacement(suite)
        preview(suite)
        spelling(suite)
        parsing(suite)
        document(suite)
    }

    private final class Pad: ObservableObject {
        @Published var text: String
        @Published var previewing = false
        var id: UUID
        weak var editor: NSTextView?

        init(_ text: String) { self.text = text; id = UUID() }

        /// As the pad does it: the note first, then its text.
        func open(_ id: UUID, _ text: String) {
            self.id = id
            self.text = text
        }

        func toggle(_ box: Int) {
            guard let editor, let edit = ScratchpadSupport.taskToggleEdit(box: box, in: editor.string) else { return }
            editor.breakUndoCoalescing()
            guard editor.shouldChangeText(in: edit.range, replacementString: edit.replacement) else { return }
            editor.replaceCharacters(in: edit.range, with: edit.replacement)
            editor.didChangeText()
        }
    }

    private struct Host: View {
        @ObservedObject var pad: Pad

        var body: some View {
            ZStack {
                PlainTextEditor(text: $pad.text, isActive: !pad.previewing) { [pad] view in
                    PlainTextEditor.trackDocument(in: view, text: pad.$text) { [pad] in pad.id }
                    pad.editor = view
                }
                if pad.previewing {
                    MarkdownPreview(source: pad.text, taskStates: (done: "Done", notDone: "Not done"),
                                    document: { [pad] in (pad.text, pad.editor) },
                                    isCurrent: { [pad, id = pad.id] in pad.previewing && pad.id == id },
                                    onToggleTask: { [pad] in pad.toggle($0) })
                }
            }
        }
    }

    private final class KeyWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    private static func window(_ pad: Pad) -> (NSWindow, NSView) {
        let window = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 180), styleMask: .borderless,
                               backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: Host(pad: pad))
        window.contentView = host
        settle(host)
        return (window, host)
    }

    private static func settle(_ host: NSView) {
        for _ in 0..<3 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            host.layoutSubtreeIfNeeded()
        }
    }

    private static func find<V: NSView>(_ type: V.Type, in view: NSView) -> V? {
        (view as? V) ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first
    }

    private static func undo(_ window: NSWindow) { _ = window.tryToPerform(Selector(("undo:")), with: nil) }
    private static func redo(_ window: NSWindow) { _ = window.tryToPerform(Selector(("redo:")), with: nil) }

    /// Note A is edited until it reads as note B, which hides the change of
    /// note from anything that looks at the text alone.
    private static func switching(_ suite: TestSuite, target: String) {
        let pad = Pad("note")
        let first = pad.id
        let (window, host) = window(pad)
        defer { window.contentView = nil }
        guard let editor = pad.editor else { return suite.expect(false, "the note opens in an editor") }
        var other = false
        window.undoManager?.registerUndo(withTarget: host) { _ in other = true }
        window.makeFirstResponder(editor)
        if target.isEmpty {
            editor.insertText("", replacementRange: NSRange(location: 0, length: 4))
        } else {
            editor.insertText("!", replacementRange: NSRange(location: 4, length: 0))
        }
        settle(host)
        suite.expect(pad.text == target && editor.undoManager?.canUndo == true, "an edit can be undone in its note")
        pad.open(UUID(), target)
        settle(host)
        undo(window)
        settle(host)
        suite.expect(editor.string == target && pad.text == target && editor.undoManager?.canRedo != true && !other,
                     "undo in another note never brings back the text of the first (\"\(target)\")")
        // A key can arrive before the view is updated.
        pad.open(first, "back")
        suite.expect(editor.string == "back", "the note that opens is in the editor before the next key")
        editor.insertText("?", replacementRange: NSRange(location: 4, length: 0))
        settle(host)
        suite.expect(pad.text == "back?", "the first key goes to the note on screen")
        undo(window)
        suite.expect(editor.string == "back" && pad.text == "back" && editor.undoManager?.canUndo == false,
                     "undo stops where the note was opened")
        redo(window)
        suite.expect(editor.string == "back?" && pad.text == "back?", "and redo gives back only that key")
        window.undoManager?.undo()
        suite.expect(other, "undo of other things in the window is left alone")
    }

    /// The same note emptied from outside, as its retention does.
    private static func outsideReplacement(_ suite: TestSuite) {
        let pad = Pad("note")
        let (window, host) = window(pad)
        defer { window.contentView = nil }
        guard let editor = pad.editor else { return suite.expect(false, "the note opens in an editor") }
        window.makeFirstResponder(editor)
        editor.insertText("!", replacementRange: NSRange(location: 4, length: 0))
        settle(host)
        pad.text = ""
        undo(window)
        settle(host)
        suite.expect(editor.string.isEmpty && pad.text.isEmpty, "undo does not write over a note emptied meanwhile")
    }

    private static func preview(_ suite: TestSuite) {
        let source = "- [ ] one", checked = "- [x] one"
        let pad = Pad(source)
        let (window, host) = window(pad)
        defer { window.contentView = nil }
        guard let editor = pad.editor else { return suite.expect(false, "the note opens in an editor") }
        window.makeFirstResponder(nil)
        pad.previewing = true
        settle(host)
        guard let reading = find(TaskPreviewTextView.self, in: host) else {
            return suite.expect(false, "the reading opens")
        }
        reading.onToggleTask?(2)
        settle(host)
        suite.expect(pad.text == checked && window.firstResponder === reading, "a click checks its task")
        undo(window)
        settle(host)
        suite.expect(pad.previewing && pad.text == source && editor.string == source, "undo works over the reading")
        redo(window)
        settle(host)
        suite.expect(pad.text == checked && editor.string == checked, "and so does redo")
        pad.open(UUID(), checked)
        // The first note's reading stays on screen until the next update.
        reading.onToggleTask?(2)
        suite.expect(pad.text == checked && editor.string == checked && editor.undoManager?.canUndo == false,
                     "a click on its way never reaches another note with the same text")
        settle(host)
        reading.onToggleTask?(2)
        settle(host)
        suite.expect(pad.text == source, "the note now open takes its own click")
    }

    /// "é" as one character or as two reads the same and takes another length.
    private static func spelling(_ suite: TestSuite) {
        let tasks = "\n\n- [ ] A\n- [ ] B"
        let long = String(repeating: "e\u{301}", count: 8)
        let pad = Pad(String(repeating: "é", count: 8) + tasks)
        let (window, host) = window(pad)
        defer { window.contentView = nil }
        guard let editor = pad.editor else { return suite.expect(false, "the note opens in an editor") }
        window.makeFirstResponder(editor)
        editor.insertText(long, replacementRange: NSRange(location: 0, length: 8))
        settle(host)
        suite.expect(pad.text.utf16.elementsEqual((long + tasks).utf16), "the note keeps the letters as they were typed")
        window.makeFirstResponder(nil)
        pad.previewing = true
        settle(host)
        guard let reading = find(TaskPreviewTextView.self, in: host), let storage = reading.textStorage else {
            return suite.expect(false, "the reading opens")
        }
        var boxes: [Int] = []
        storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { value, _, _ in
            if let url = value as? URL, url.scheme == ScratchpadSupport.taskScheme,
               let box = url.host.flatMap(Int.init) { boxes.append(box) }
        }
        suite.expect(boxes == [20, 28], "each box knows where its task is")
        if let second = boxes.last { reading.onToggleTask?(second) }
        settle(host)
        suite.expect(pad.text.utf16.elementsEqual((long + "\n\n- [ ] A\n- [x] B").utf16),
                     "a click on the second box checks the second task")
    }

    private static func parsing(_ suite: TestSuite) {
        var parses = 0
        func parse(_ source: String) -> [ScratchpadMarkdownBlock] {
            parses += 1
            return ScratchpadSupport.markdownPreview(source)
        }
        let view = TaskPreviewTextView(frame: NSRect(x: 0, y: 0, width: 240, height: 200))
        let coordinator = MarkdownPreview.Coordinator()
        coordinator.textView = view
        let states = (done: "Done", notDone: "Not done")
        let source = "- [ ] call\n- [x] milk"
        coordinator.show(source, base: 13, taskStates: states, in: view, parse: parse)
        view.setSelectedRange(NSRange(location: 2, length: 3))
        coordinator.show(source, base: 13, taskStates: states, in: view, parse: parse)
        suite.expect(parses == 1 && view.selectedRange() == NSRange(location: 2, length: 3),
                     "the same note is read once and keeps what is selected")
        let before = view.string
        coordinator.show(source, base: 15, taskStates: states, in: view, parse: parse)
        coordinator.toggleCompleted()
        suite.expect(parses == 1 && view.string != before, "a new size or the finished tasks draw it again without reading it")
        coordinator.show("Café", base: 15, taskStates: states, in: view, parse: parse)
        coordinator.show("Cafe\u{301}", base: 15, taskStates: states, in: view, parse: parse)
        suite.expect(parses == 3, "the same word written another way is read again")
    }

    private static func document(_ suite: TestSuite) {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let short = ScratchpadPad(id: UUID(), name: "A", text: "é", modifiedAt: now)
        var long = short
        long.text = "e\u{301}"
        suite.expect(short != long && short == short, "a note with the same letters written another way is saved")
    }
}
