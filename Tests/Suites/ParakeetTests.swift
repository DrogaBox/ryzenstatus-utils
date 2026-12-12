// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Martial
// Copyright (C) 2026 RyzenStatus

import CoreML
import Foundation

enum ParakeetTests {
    static func run(_ suite: TestSuite) {
        tdt(suite)
        scriptFilter(suite)
        text(suite)
        windows(suite)
        stitching(suite)
        seam(suite)
        computeUnits(suite)
        vocabulary(suite)
    }

    /// A joint network that answers from a script, frame by frame, and blanks
    /// four frames ahead once a frame's script is used up.
    private final class ScriptedSteps: ParakeetJointStepping {
        var script: [Int: [ParakeetJointDecision]]
        var fed: [Int] = []
        var resets = 0

        init(_ script: [Int: [ParakeetJointDecision]]) {
            self.script = script
        }

        func resetDecoder() throws { resets += 1 }

        func advanceDecoder(with token: Int) throws { fed.append(token) }

        final class State: ParakeetDecoderState {}
        func saveDecoder() throws -> ParakeetDecoderState { State() }
        func restoreDecoder(_ state: ParakeetDecoderState) throws {}

        func joint(atFrame frame: Int, topK: Bool) throws -> ParakeetJointDecision {
            if var answers = script[frame], !answers.isEmpty {
                let answer = answers.removeFirst()
                script[frame] = answers
                return answer
            }
            return step(ParakeetShape.blankId, bin: 4)
        }
    }

    private static func step(_ token: Int, bin: Int, probability: Float = 0.9) -> ParakeetJointDecision {
        ParakeetJointDecision(token: token, probability: probability, durationBin: bin)
    }

    private static func tdt(_ suite: TestSuite) {
        let blank = ParakeetShape.blankId
        let steps = ScriptedSteps([
            0: [step(10, bin: 1)],
            1: [step(blank, bin: 2)],
            3: [step(11, bin: 0), step(12, bin: 2)],
        ])
        let tokens = (try? ParakeetTdt().decode(steps, encoderLength: 10, frameCount: 10, audioFrames: 10,
                                                    contextFrames: 0, isLast: false, frameOffset: 0)) ?? []
        suite.expect(tokens.map(\.id) == [10, 11, 12] && tokens.map(\.frame) == [0, 3, 3],
                     "tokens are read where the durations lead, blanks are skipped")
        suite.expect(steps.fed == [blank, 10, 11, 12] && steps.resets == 1,
                     "the decoder starts from the blank and learns each token once")

        let shifted = (try? ParakeetTdt().decode(ScriptedSteps([0: [step(10, bin: 1)]]), encoderLength: 10,
                                                     frameCount: 10, audioFrames: 10, contextFrames: 0,
                                                     isLast: false, frameOffset: 161)) ?? []
        suite.expect(shifted.map(\.frame) == [161],
                     "a later window counts its frames from the start of the audio")

        let stuck = (try? ParakeetTdt().decode(ScriptedSteps([0: [step(20, bin: 0), step(21, bin: 0)]]),
                                                   encoderLength: 10, frameCount: 10, audioFrames: 10,
                                                   contextFrames: 0, isLast: false, frameOffset: 0)) ?? []
        suite.expect(stuck.map(\.id) == [20, 21] && stuck.map(\.duration) == [0, 1],
                     "a second token on the same frame moves the reading on by one frame")

        let flushed = (try? ParakeetTdt().decode(ScriptedSteps([2: [step(30, bin: 1)]]), encoderLength: 3,
                                                     frameCount: 3, audioFrames: 3, contextFrames: 0,
                                                     isLast: true, frameOffset: 0)) ?? []
        suite.expect(flushed.map(\.id) == [30] && flushed.map(\.frame) == [2],
                     "the last window looks again at its last frames for a pending token")

        let padding = (try? ParakeetTdt().decode(ScriptedSteps([5: [step(40, bin: 1)]]), encoderLength: 10,
                                                     frameCount: 10, audioFrames: 4, contextFrames: 0,
                                                     isLast: false, frameOffset: 0)) ?? []
        suite.expect(padding.isEmpty, "the padding after the audio is never read")

        suite.expect((try? ParakeetTdt().decode(ScriptedSteps([:]), encoderLength: 1, frameCount: 1,
                                                    audioFrames: 1, contextFrames: 0, isLast: true,
                                                    frameOffset: 0))?.isEmpty == true,
                     "a single frame is too short to decode")
        suite.expect((try? ParakeetTdt().decode(ScriptedSteps([0: [step(1, bin: 9)]]), encoderLength: 10,
                                                    frameCount: 10, audioFrames: 10, contextFrames: 0,
                                                    isLast: false, frameOffset: 0)) == nil,
                     "a duration bin the model does not have is an error")
    }

    private static func scriptFilter(_ suite: TestSuite) {
        let vocabulary = [1: "\u{2581}привет", 2: "\u{2581}bonjour", 506: "\u{2581}the", 4: "\u{2581}le"]
        let french = ParakeetScriptFilter(languageCode: "fr-FR", vocabulary: vocabulary)
        var label = 1
        var score: Float = 0.9
        french?.apply(label: &label, score: &score,
                      decision: ParakeetJointDecision(token: 1, probability: 0.9, durationBin: 1,
                                                          topKIds: [1, 2], topKLogits: [5, 4]))
        suite.expect(label == 2 && score > 0 && score < 0.5,
                     "in French a Cyrillic token gives way to the best Latin one")

        label = 506
        french?.apply(label: &label, score: &score,
                      decision: ParakeetJointDecision(token: 506, probability: 0.9, durationBin: 1,
                                                          topKIds: [506, 4], topKLogits: [3, 2]))
        suite.expect(label == 4, "in French an English-only word gives way to the next best one")

        let english = ParakeetScriptFilter(languageCode: "en", vocabulary: vocabulary)
        label = 506
        english?.apply(label: &label, score: &score,
                       decision: ParakeetJointDecision(token: 506, probability: 0.9, durationBin: 1,
                                                           topKIds: [506, 4], topKLogits: [3, 2]))
        suite.expect(label == 506, "in English, English words stay")

        suite.expect(ParakeetScriptFilter(languageCode: nil, vocabulary: vocabulary) == nil
                        && ParakeetScriptFilter(languageCode: "ja-JP", vocabulary: vocabulary) == nil,
                     "no language, or one Parakeet does not know, filters nothing")
        suite.expect(ParakeetLanguages.isSupported("fr_CA") && ParakeetLanguages.isSupported("uk")
                        && !ParakeetLanguages.isSupported("ja") && ParakeetLanguages.supported.count == 25,
                     "Parakeet knows its 25 European languages and no other")
    }

    private static func text(_ suite: TestSuite) {
        let vocabulary = [0: "\u{2581}Bon", 1: "jour", 2: ",", 3: "\u{2581}ça", 4: "\u{2581}va", 5: "\u{2581}?"]
        let tokens = (0...5).map { ParakeetToken(id: $0, frame: $0, confidence: 0.8, duration: 1) }
        suite.expect(ParakeetText.text(of: tokens, vocabulary: vocabulary) == "Bonjour, ça va ?",
                     "word pieces join, and ▁ starts a new word")
        suite.expect(ParakeetText.text(of: [ParakeetToken(id: ParakeetShape.blankId, frame: 0,
                                                                  confidence: 1, duration: 1)],
                                           vocabulary: vocabulary) == "",
                     "a token without a piece writes nothing")
        suite.expect(abs(ParakeetText.confidence(of: tokens, text: "Bonjour") - 0.8) < 0.0001
                        && ParakeetText.confidence(of: [], text: " ") == 0.1,
                     "confidence is the mean token probability, low when nothing was heard")
    }

    private static func windows(_ suite: TestSuite) {
        let total = 40 * ParakeetShape.sampleRate
        let plan = ParakeetWindows.plan(totalSamples: total)
        suite.expect(plan.count == 3 && plan.last?.isLast == true && plan.last?.end == total
                        && plan.dropLast().allSatisfy { !$0.isLast },
                     "40 s are read in three windows, the last one up to the end")
        suite.expect(plan.allSatisfy { $0.sampleCount <= ParakeetShape.windowSamples },
                     "no window is longer than what the model takes")
        suite.expect(plan.map(\.frameOffset) == [0, 161, 322] && plan.map(\.contextFrames) == [0, 1, 1],
                     "each window after the first starts 161 frames later, with one frame of context")
        let overlaps = zip(plan, plan.dropFirst()).map { $0.end - ($1.start + $1.contextSamples) }
        suite.expect(overlaps.allSatisfy { $0 == 2 * ParakeetShape.sampleRate },
                     "consecutive windows share 2 s of audio")
        suite.expect(ParakeetWindows.plan(totalSamples: 10).count == 1,
                     "a short audio is one window")
    }

    private static func stitching(_ suite: TestSuite) {
        let vocabulary = [1: "\u{2581}un", 2: "\u{2581}deux", 3: "\u{2581}trois", 4: "\u{2581}quatre",
                          5: "\u{2581}cinq", 6: "\u{2581}six", 7: "\u{2581}Lundi", 8: "\u{2581}lundi"]
        func token(_ id: Int, _ frame: Int) -> ParakeetToken {
            ParakeetToken(id: id, frame: frame, confidence: 0.9, duration: 1)
        }
        let stitcher = ParakeetStitcher(vocabulary: vocabulary)
        let left = [token(1, 150), token(2, 160), token(3, 170), token(4, 180)]
        let right = [token(3, 170), token(4, 180), token(5, 190), token(6, 200)]
        let merged = stitcher.stitch([left, right])
        suite.expect(ParakeetText.text(of: merged, vocabulary: vocabulary) == "un deux trois quatre cinq six",
                     "the words both windows heard are kept once")
        suite.expect(stitcher.stitch([left, []]) == left && stitcher.stitch([[], right]) == right,
                     "an empty window adds nothing")
        let apart = stitcher.stitch([[token(1, 10)], [token(2, 400)]])
        suite.expect(apart.map(\.id) == [1, 2], "windows that do not touch are put end to end")
        suite.expect(stitcher.collapseSeamDuplicates([token(7, 100), token(8, 110)]).map(\.id) == [8],
                     "a word repeated at a seam with a capital is kept once, in lower case")
        suite.expect(stitcher.collapseSeamDuplicates([token(7, 100), token(8, 400)]).count == 2,
                     "the same word said twice far apart stays twice")
        suite.expect(ParakeetStitcher.isSpliceSafe("\u{2581}mot") && ParakeetStitcher.isSpliceSafe(",")
                        && !ParakeetStitcher.isSpliceSafe("jour"),
                     "a splice starts at a word or a punctuation mark, never inside a word")
    }

    /// A decoder that behaves as Parakeet does at a window's start: fresh
    /// (only the blank fed), it answers blank until a sentence starts. The
    /// script is in frames of the whole audio; `origin` is the audio frame of
    /// the window's frame 0.
    private final class SentenceSteps: ParakeetJointStepping {
        let script: [Int: Int]
        let sentenceStarts: Set<Int>
        var origin = 0
        private(set) var history: [Int] = []
        private(set) var restored: [[Int]] = []

        init(script: [Int: Int], sentenceStarts: Set<Int>) {
            self.script = script
            self.sentenceStarts = sentenceStarts
        }

        final class State: ParakeetDecoderState {
            let history: [Int]
            init(_ history: [Int]) { self.history = history }
        }

        func resetDecoder() throws { history = [] }
        func advanceDecoder(with token: Int) throws { history.append(token) }
        func saveDecoder() throws -> ParakeetDecoderState { State(history) }
        func restoreDecoder(_ state: ParakeetDecoderState) throws {
            history = (state as? State)?.history ?? []
            restored.append(history)
        }

        func joint(atFrame frame: Int, topK: Bool) throws -> ParakeetJointDecision {
            let blank = ParakeetShape.blankId
            guard let token = script[frame + origin],
                  history != [blank] || sentenceStarts.contains(token)
            else { return ParakeetJointDecision(token: blank, probability: 0.99, durationBin: 1) }
            return ParakeetJointDecision(token: token, probability: 0.9, durationBin: 1)
        }
    }

    /// The window seam bug: a 45 s Spanish file lost "ensayos, que corrige un
    /// brazo, una mirada o la altura de un salto" between its first two
    /// windows, because the second window's decoder started blank in the
    /// middle of a sentence and Parakeet stayed silent until the next one.
    /// The decoder state is now handed from one window to the next.
    private static func seam(_ suite: TestSuite) {
        // A sentence from frame 140 to 216, one word every 4 frames, then the
        // next sentence at 220: 20 s of audio, so two windows (0-185 and
        // 161-249 in audio frames).
        var vocabulary: [Int: String] = [100: "\u{2581}Empieza", 200: "\u{2581}Ahora", 201: "\u{2581}sigue", 202: "\u{2581}fin"]
        var script: [Int: Int] = [140: 100]
        for (index, frame) in stride(from: 144, through: 216, by: 4).enumerated() {
            vocabulary[index + 1] = "\u{2581}w\(index + 1)"
            script[frame] = index + 1
        }
        script[220] = 200
        script[224] = 201
        script[228] = 202
        let expected = (["Empieza"] + (1...19).map { "w\($0)" } + ["Ahora", "sigue", "fin"]).joined(separator: " ")

        let plan = ParakeetWindows.plan(totalSamples: 20 * ParakeetShape.sampleRate)
        suite.expect(plan.count == 2 && plan[0].handOffFrame == 161 && plan[1].handOffFrame == nil,
                     "a window hands over at the frame where the next one's new audio starts; the last one does not")

        func run(carrying: Bool) -> (text: String, restored: [[Int]], windows: [[ParakeetToken]],
                                     stitched: [ParakeetToken]) {
            let steps = SentenceSteps(script: script, sentenceStarts: [100, 200])
            var seam = ParakeetSeam()
            var windows: [[ParakeetToken]] = []
            for window in plan {
                steps.origin = window.frameOffset - window.contextFrames
                let frames = ParakeetShape.frames(forSamples: window.sampleCount)
                if carrying {
                    windows.append((try? ParakeetTdt().decode(steps, encoderLength: frames, frameCount: frames,
                                                               window: window, seam: &seam)) ?? [])
                } else {
                    // What the windows did before: each one from a blank decoder.
                    windows.append((try? ParakeetTdt().decode(steps, encoderLength: frames, frameCount: frames,
                                                               audioFrames: window.audioFrames,
                                                               contextFrames: window.contextFrames,
                                                               isLast: window.isLast,
                                                               frameOffset: window.frameOffset)) ?? [])
                }
            }
            let stitched = ParakeetStitcher(vocabulary: vocabulary).stitch(windows)
            return (ParakeetText.text(of: stitched, vocabulary: vocabulary), steps.restored, windows, stitched)
        }

        let before = run(carrying: false)
        suite.expect(!before.text.contains("w12") && !before.text.contains("w19") && before.text.contains("Ahora"),
                     "a blank decoder at a window's start loses the words up to the next sentence (the bug)")
        let after = run(carrying: true)
        suite.expect(after.text == expected,
                     "with the decoder handed over, every word is kept once and in order: \(after.text)")
        // Tokens before audio frame 161: Empieza (140) and w1-w5 (144-160).
        suite.expect(after.restored == [[ParakeetShape.blankId, 100, 1, 2, 3, 4, 5]],
                     "the second window starts from the decoder as it was just before audio frame 161")

        // Timing across the seam: the second window starts one context frame
        // early, and its tokens used to land one frame (80 ms) late.
        func heard(_ tokens: [ParakeetToken], _ frames: ClosedRange<Int>) -> [String] {
            tokens.filter { frames.contains($0.frame) }.map { "\($0.id)@\($0.frame)" }
        }
        let shared = 161...185
        let first = heard(after.windows[0], shared)
        let second = heard(after.windows.count > 1 ? after.windows[1] : [], shared)
        suite.expect(!first.isEmpty && first == second,
                     "a word both windows hear gets the same audio frame from each: \(first) vs \(second)")
        suite.expect(after.stitched.map(\.frame) == script.keys.sorted(),
                     "every stitched token keeps the audio frame it was spoken at, before and after the seam")
    }

    private static func computeUnits(_ suite: TestSuite) {
        suite.expect(ParakeetEngine.computeUnits == .cpuOnly,
                     "every Parakeet model loads on the CPU only: the GPU path returns garbage on Intel-class Macs")
    }

    private static func vocabulary(_ suite: TestSuite) {
        let dictionary = try? ParakeetVocabulary(data: Data(#"{"0": "<unk>", "8191": "▁x"}"#.utf8))
        suite.expect(dictionary?.count == 2 && dictionary?.pieces[8191] == "\u{2581}x",
                     "the vocabulary file maps ids to pieces")
        let array = try? ParakeetVocabulary(data: Data(#"["a", "b"]"#.utf8))
        suite.expect(array?.pieces[1] == "b", "a plain list is read by position")
        suite.expect((try? ParakeetVocabulary(data: Data("42".utf8))) == nil,
                     "anything else is refused")
    }
}
