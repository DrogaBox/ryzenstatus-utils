// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// A new version put over the app while it runs, and opened: it asks the old
/// one to quit and starts after it. Every other second copy only shows the one
/// that runs, and nobody is ever asked twice.
enum SingleInstanceTakeoverTests {
    static func run(_ suite: TestSuite) {
        whoIsReplaced(suite)
        decisions(suite)
        identity(suite)
        answersRequest(suite)
    }

    private static func whoIsReplaced(_ suite: TestSuite) {
        let installed = "/Applications/RyzenStatus.app"
        func replaces(runningPath: String? = installed, runningBuild: String? = "1/1/A", path: String = installed,
                      arguments: [String] = ["RyzenStatus"]) -> Bool {
            SingleInstance.replaces(runningPath: runningPath, runningBuild: runningBuild, path: path,
                                    build: "2/2/B", launchedWith: arguments)
        }
        suite.expect(replaces(), "another build at the same path replaces the one that runs")
        suite.expect(replaces(runningBuild: nil), "a copy that does not say its build is an older one")
        suite.expect(!replaces(runningBuild: "2/2/B"), "the same build installed again does not")
        suite.expect(!replaces(path: "/Volumes/RyzenStatus/RyzenStatus.app"), "a copy on the disk image does not")
        suite.expect(!replaces(path: "/Users/me/Downloads/RyzenStatus.app"), "a copy in Downloads does not")
        suite.expect(!replaces(runningPath: nil), "a process that is no app is never asked to quit")
        suite.expect(!replaces(runningPath: "/Applications/Safari.app"),
                     "another app that got the old copy's pid is never asked to quit")
        suite.expect(!replaces(arguments: ["RyzenStatus", SingleInstance.shownArgument, "YES"]),
                     "a copy started to show the running one does not")
    }

    private typealias Look = (SingleInstance.Attempt, SingleInstance.Holder?)

    /// Runs `decide` over what each look finds; the last one repeats.
    private static func decide(_ looks: [Look], replaces: Bool = true, quits: Bool = true)
        -> (decision: SingleInstance.Decision, asked: [pid_t], waited: TimeInterval) {
        var index = 0
        var waited: TimeInterval = 0
        var asked: [pid_t] = []
        let decision = SingleInstance.decide(
            claim: { looks[min(index, looks.count - 1)].0 },
            holder: { looks[min(index, looks.count - 1)].1 },
            replaces: { _, _ in replaces },
            askToQuit: { asked.append($0); return quits },
            pause: { waited += $0; index += 1 })
        return (decision, asked, waited)
    }

    private static func decisions(_ suite: TestSuite) {
        let old = SingleInstance.Holder.running(7, build: "1/1/A")

        let shown = decide([(.taken, old)], replaces: false)
        suite.expect(shown.decision == .handOver(7) && shown.asked.isEmpty && shown.waited == 0,
                     "a copy that replaces nothing shows the running one at once")

        let taken = decide([(.taken, old), (.taken, old), (.taken, .quitting), (.taken, .quitting), (.claimed, .quitting)])
        suite.expect(taken.decision == .start && taken.asked == [7],
                     "the old copy is asked once, and the new one starts when it is gone")

        let crashed = decide([(.taken, old), (.claimed, old)])
        suite.expect(crashed.decision == .start, "an old copy that goes without a word leaves the way free too")

        let refused = decide([(.taken, old)], quits: false)
        suite.expect(refused.decision == .handOver(7) && refused.asked == [7] && refused.waited == 0,
                     "if it cannot be asked, it is shown at once")

        // A dialog of the old copy keeps it from quitting, or it hangs.
        let stays = decide([(.taken, old)])
        suite.expect(stays.decision == .handOver(7) && stays.asked == [7]
                     && abs(stays.waited - SingleInstance.quittingWait) < 0.2,
                     "an old copy that does not begin to quit is shown, never asked again (\(stays.waited))")

        // Saving a recording takes longer than the wait for an answer.
        let long = [Look](repeating: (.taken, .quitting), count: 300)
        let saving = decide([(.taken, old)] + long + [(.claimed, .quitting)])
        suite.expect(saving.decision == .start && saving.waited > SingleInstance.quittingWait,
                     "an old copy that is on its way out gets the time to finish")
        let stuck = decide([(.taken, old), (.taken, .quitting)])
        suite.expect(stuck.decision == .handOver(7) && abs(stuck.waited - SingleInstance.takeoverWait) < 0.2,
                     "one that never finishes keeps its place: two copies do not run (\(stuck.waited))")

        let raced = decide([(.taken, old), (.taken, .quitting), (.taken, .running(9, build: "2/2/B"))])
        suite.expect(raced.decision == .handOver(9) && raced.asked == [7],
                     "with two new copies, the one that comes second shows the first")

        let nobody = decide([(.taken, .quitting)])
        suite.expect(nobody.decision == .start && nobody.asked.isEmpty,
                     "a copy that was already quitting is not asked, and does not stop this one")
    }

    private static func identity(_ suite: TestSuite) {
        let build = SingleInstance.build
        suite.expect(SingleInstance.executableUUID() != nil, "this executable has an identifier")
        suite.expect(!build.contains(where: \.isWhitespace), "a build is one word in the file (\(build))")
        let holder = SingleInstance.Holder.running(4321, build: build)
        suite.expect(SingleInstance.Holder(text: holder.text) == holder, "a copy's build reads back")
        suite.expect(SingleInstance.Holder(text: "running 4321") == .running(4321, build: nil),
                     "a file without a build is still read")
        suite.expect(SingleInstance.Holder(text: "running 4321 a b") == nil, "more words name no copy")
    }

    /// Opening its bundle cannot reach a copy that was replaced on disk, so
    /// the app has to answer the request of the copy that leaves.
    private static func answersRequest(_ suite: TestSuite) {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = (try? String(contentsOf: root.appendingPathComponent("Sources/RyzenStatus/App/AppDelegate.swift"),
                                  encoding: .utf8)) ?? ""
        let answer = source.range(of: "SingleInstance.onShowRequest").map { source[$0.upperBound...].prefix(160) } ?? ""
        suite.expect(answer.contains("applicationShouldHandleReopen"),
                     "the running copy answers as if its bundle had been opened")
    }
}
