// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Carbon.HIToolbox
import Foundation

enum FinderCutPasteTests {
    static func run(_ suite: TestSuite) {
        testKeysFollowTheLayout(suite)
        testOnlyCommandAlone(suite)
        testSteps(suite)
        testPasteBelongsToItsCopy(suite)
        testSlowFinderIsNotWaitedFor(suite)
        testNoFixedPasteKey(suite)
    }

    /// The data of an installed keyboard layout, read through Text Input
    /// Services. The active input source is never changed.
    static func layoutData(for identifier: String) -> Data? {
        let filter = [kTISPropertyInputSourceType: kTISTypeKeyboardLayout] as CFDictionary
        let sources = (TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource]) ?? []
        guard let source = sources.first(where: {
            guard let pointer = TISGetInputSourceProperty($0, kTISPropertyInputSourceID) else { return false }
            return Unmanaged<CFString>.fromOpaque(pointer).takeUnretainedValue() as String == identifier
        }), let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return nil }
        return Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue() as Data
    }

    private static func testKeysFollowTheLayout(_ suite: TestSuite) {
        typealias Keys = FinderCutPasteKeySupport
        defer { GlobalShortcut.refreshLayoutLabels() }
        let layouts: [(id: String, name: String, cut: Int, copy: Int, paste: Int)] = [
            ("US", "U.S.", kVK_ANSI_X, kVK_ANSI_C, kVK_ANSI_V),
            ("Dvorak", "Dvorak", kVK_ANSI_B, kVK_ANSI_I, kVK_ANSI_Period),
            ("DVORAK-QWERTYCMD", "Dvorak with QWERTY Command", kVK_ANSI_X, kVK_ANSI_C, kVK_ANSI_V),
            ("Dvorak-Right", "right-handed Dvorak", kVK_ANSI_C, kVK_ANSI_L, kVK_ANSI_Comma),
            ("Turkish", "Turkish F", kVK_ANSI_Minus, kVK_ANSI_V, kVK_ANSI_C),
            ("Russian", "Russian", kVK_ANSI_X, kVK_ANSI_C, kVK_ANSI_V),
        ]
        for layout in layouts {
            guard let data = layoutData(for: "com.apple.keylayout.\(layout.id)") else {
                suite.expect(false, "the \(layout.name) keyboard layout is unavailable")
                continue
            }
            GlobalShortcut.refreshLayoutLabels(layoutData: data)
            let found = (0...127).reduce(into: [Keys.Command: [Int]]()) { found, key in
                if let command = Keys.command(forKeyCode: Int64(key)) { found[command, default: []].append(key) }
            }
            suite.expect(found == [.cut: [layout.cut], .copy: [layout.copy], .paste: [layout.paste]],
                         "on \(layout.name), only the keys that type X, C and V cut, copy and paste")
            suite.expect(Keys.keyCode(for: .paste) == Int64(layout.paste)
                         && GlobalShortcut.pasteKeyCode == CGKeyCode(layout.paste),
                         "on \(layout.name), a paste sent by the app presses the key that is Command-V there")
            let standard = (0...127).filter {
                GlobalShortcut(keyCode: Int64($0), modifiers: [.command]).isStandardPasteCommand
            }
            suite.expect(standard == [layout.paste],
                         "on \(layout.name), plain-text paste gives way on that key and on no other")
        }
        suite.expect(!GlobalShortcut(keyCode: Int64(kVK_ANSI_V), modifiers: [.shift, .command]).isStandardPasteCommand,
                     "a shortcut with more than Command is never the standard paste")
        suite.expect(Keys.command(forKeyCode: Int64(kVK_ANSI_V), label: { _ in nil }) == .paste
                     && Keys.command(forKeyCode: Int64(kVK_ANSI_B), label: { _ in nil }) == nil
                     && Keys.keyCode(for: .paste, label: { _ in nil }) == Int64(kVK_ANSI_V),
                     "before the layout is known, the QWERTY keys stand in")
    }

    private static func testOnlyCommandAlone(_ suite: TestSuite) {
        func command(_ key: Int, _ flags: CGEventFlags) -> FinderCutPasteKeySupport.Command? {
            FinderCutPasteKeySupport.command(forKeyCode: Int64(key), flags: flags, label: { _ in nil })
        }
        suite.expect(command(kVK_ANSI_X, .maskCommand) == .cut
                     && command(kVK_ANSI_X, [.maskCommand, .maskAlphaShift]) == .cut,
                     "Command-X cuts, with Caps Lock too")
        for key in [kVK_ANSI_X, kVK_ANSI_C, kVK_ANSI_V] {
            for extra: CGEventFlags in [.maskShift, .maskControl, .maskAlternate] {
                suite.expect(command(key, [.maskCommand, extra]) == nil,
                             "a shortcut with one more modifier is left to whoever has it")
            }
            suite.expect(command(key, []) == nil, "a letter typed alone is a letter")
        }
    }

    private static func testSteps(_ suite: TestSuite) {
        typealias Keys = FinderCutPasteKeySupport
        func step(_ command: Keys.Command, cuts: Bool = true, hasCut: Bool = true,
                  same: Bool = true, images: Bool = false) -> Keys.Step {
            Keys.step(command, cutsFiles: cuts, hasCut: hasCut, clipboardIsTheCut: same, pastesImages: images)
        }
        suite.expect(step(.cut) == .cut && step(.cut, cuts: false) == .leave, "cut follows its switch")
        suite.expect(step(.copy) == .forgetCut && step(.copy, hasCut: false) == .leave,
                     "a copy gives the cut up and still copies")
        suite.expect(step(.paste) == .move && step(.paste, images: true) == .move, "a paste moves what was cut")
        suite.expect(step(.paste, same: false) == .forgetCut && step(.paste, same: false, images: true) == .saveImage,
                     "something copied after the cut is pasted and the cut files stay where they are")
        for hasCut in [false, true] {
            suite.expect(Keys.step(.paste, cutsFiles: true, hasCut: hasCut, clipboardIsTheCut: false,
                                   clipboardIsMoving: true, pastesImages: true) == .ignore,
                         "a second paste of files on their way neither copies them nor gives a newer cut up")
        }
        suite.expect(Keys.step(.paste, cutsFiles: true, hasCut: true, clipboardIsTheCut: true,
                               clipboardIsMoving: true, pastesImages: false) == .move,
                     "files kept back can be pasted again")
        suite.expect(step(.paste, hasCut: false) == .leave && step(.paste, cuts: false) == .leave,
                     "with nothing cut, a paste is Finder's")
        // The tap thread answers alone only where the main thread would have
        // let the key go and done nothing.
        for command in [Keys.Command.cut, .copy, .paste] {
            for bits in 0..<16 {
                let (cuts, hasCut, same, images) = (bits & 1 != 0, bits & 2 != 0, bits & 4 != 0, bits & 8 != 0)
                if !Keys.mayTake(command, cutsFiles: cuts, hasCut: hasCut, pastesImages: images) {
                    suite.expect(step(command, cuts: cuts, hasCut: hasCut, same: same, images: images) == .leave,
                                 "\(command) \(bits): a key let go without asking had nothing to do here")
                }
            }
        }
        suite.expect(!Keys.mayTake(.copy, cutsFiles: true, hasCut: false, pastesImages: true)
                     && !Keys.mayTake(.paste, cutsFiles: true, hasCut: false, pastesImages: false),
                     "an ordinary copy or paste in Finder never waits for the main thread")
    }

    private static func testPasteBelongsToItsCopy(_ suite: TestSuite) {
        typealias Paste = FinderPasteImageSupport
        /// Reads a pasteboard whose content is replaced after `change` looks at its count.
        func read(changesAt change: Int?, types: [String], data: Data?) -> Paste.Content? {
            var looks = 0
            return Paste.read(expectedChangeCount: 7,
                              changeCount: { looks += 1; return change.map { looks > $0 } == true ? 8 : 7 },
                              types: { types }, data: { _ in data })
        }
        let png = Data([1, 2, 3])
        suite.expect(read(changesAt: nil, types: ["public.png"], data: png) == .image("public.png", png),
                     "a picture is read for its file")
        suite.expect(read(changesAt: nil, types: ["public.utf8-plain-text"], data: nil) == .normalPaste
                     && read(changesAt: nil, types: ["public.png", "public.file-url"], data: png) == .normalPaste,
                     "text and copied files go back to Finder as the paste they are")
        suite.expect(read(changesAt: nil, types: ["public.png"], data: nil) == .image("public.png", nil),
                     "a picture that cannot be read is reported and not pasted as something else")
        for look in 0..<3 {
            suite.expect(read(changesAt: look, types: ["public.png"], data: png) == nil,
                         "another copy during the read cancels the paste")
        }
        suite.expect(read(changesAt: 1, types: ["public.utf8-plain-text"], data: nil) == nil,
                     "another copy cancels a paste with no picture too")

        let start = ContinuousClock.now
        let delivery = Paste.PasteDelivery(changeCount: 7, now: start)
        suite.expect(delivery.accepts(changeCount: 7, now: start + .milliseconds(900)),
                     "a paste goes back to Finder while it is fresh")
        suite.expect(!delivery.accepts(changeCount: 8, now: start), "never over a newer copy")
        suite.expect(!delivery.accepts(changeCount: 7, now: start + .seconds(1)), "and never late")
    }

    /// Finder is asked about its focus on a queue of its own.
    private static func testSlowFinderIsNotWaitedFor(_ suite: TestSuite) {
        let queue = DispatchQueue(label: "FinderCutPasteTests.focus")
        let gate = MainThreadGate(schedule: { queue.async(execute: $0) },
                                  limits: .init(start: 0.25, startAfterStall: 0.25, run: 0.25))
        let finder = DispatchSemaphore(value: 0)
        let clock = ContinuousClock()
        var answers: [Bool] = []
        func ask(_ work: @escaping () -> Void) -> Bool {
            if case .completed = gate.run(work) { return true }
            return false
        }
        let first = clock.measure { answers.append(ask { finder.wait() }) }
        let second = clock.measure { answers.append(ask {}) }
        let third = clock.measure { answers.append(ask {}) }
        suite.expect(answers == [false, false, false] && first < .milliseconds(450) && second < .milliseconds(450),
                     "a Finder that does not answer holds a key for a moment (\(first), \(second))")
        suite.expect(third < .milliseconds(50), "and the keys after it not at all (\(third))")
        finder.signal()
        queue.sync {}
        suite.expect(ask {}, "once it answers again it is asked again")
    }

    private static func testNoFixedPasteKey(_ suite: TestSuite) {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Sources/RyzenStatus")
        let files = (FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL } ?? []).filter { $0.pathExtension == "swift" }
        let fixed = files.filter { file in
            (try? String(contentsOf: file, encoding: .utf8))?.split(separator: "\n").contains {
                $0.contains("virtualKey:") && $0.contains("kVK_ANSI_V")
            } == true
        }
        suite.expect(files.count > 300 && fixed.isEmpty,
                     "no paste is sent with the QWERTY V key (\(fixed.map(\.lastPathComponent)), \(files.count) files)")
    }
}
