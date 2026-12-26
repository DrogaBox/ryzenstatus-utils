// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// "Last Restart" on the Hardware Validation page: what each piece of
/// evidence is worth, what the page says for it, and that nothing is claimed
/// when it is not known.
enum RestartDiagnosticsTests {
    static func run(_ suite: TestSuite) {
        macOSRecords(suite)
        panicReports(suite)
        panicFolder(suite)
        unreadableReports(suite)
        chipsetRegister(suite)
        causes(suite)
        staleBits(suite)
        texts(suite)
        kextSelector(suite)
        readsOnlyOnThePage(suite)
    }

    private typealias Cause = RestartDiagnostics.Cause
    private typealias Record = (record: RestartDiagnostics.Record, seconds: Int)

    private static func evaluate(inOrder: Bool?, panic: String? = nil, chipset: UInt32? = nil) -> RestartDiagnostics.Report {
        RestartDiagnostics.evaluate(.init(endedInOrder: inOrder, panicReport: panic, chipset: chipset))
    }

    private static func bits(_ bits: UInt32...) -> UInt32 { bits.reduce(0) { $0 | 1 << $1 } }

    // MARK: - Evidence

    /// The records of a real machine: an ordered restart at 20:34, and before
    /// that a start with no shutdown in front of it, which was a panic.
    private static func macOSRecords(_ suite: TestSuite) {
        let ordered: [Record] = [(.start, 1_798_068_903), (.shutdown, 1_798_068_863), (.start, 1_798_054_129)]
        suite.expect(RestartDiagnostics.endedInOrder(ordered, startedAt: 1_798_068_903) == true,
                     "a shutdown record right before this start is an ordered end")
        let cut: [Record] = [(.start, 1_798_045_601), (.start, 1_798_022_938), (.shutdown, 1_798_022_779)]
        suite.expect(RestartDiagnostics.endedInOrder(cut, startedAt: 1_798_045_601) == false,
                     "two starts in a row: the session between them was cut off")
        suite.expect(RestartDiagnostics.endedInOrder(cut, startedAt: 1_798_045_603) == false
                         && RestartDiagnostics.endedInOrder(cut, startedAt: 1_798_045_604) == nil
                         && RestartDiagnostics.endedInOrder(ordered, startedAt: 1_798_090_000) == nil,
                     "records that do not begin with this start say nothing about it")
        suite.expect(RestartDiagnostics.endedInOrder(ordered, startedAt: nil) == nil
                         && RestartDiagnostics.endedInOrder([Record](), startedAt: 1_798_068_903) == nil
                         && RestartDiagnostics.endedInOrder([ordered[0]], startedAt: 1_798_068_903) == nil
                         && RestartDiagnostics.endedInOrder(Array(ordered.dropFirst()), startedAt: 1_798_068_863) == nil,
                     "missing records are not an answer")
        // Nothing behind the second record can change the answer.
        var asked = 0
        let months = AnyIterator<Record> {
            asked += 1
            return (asked % 2 == 1 ? .start : .shutdown, 1_798_068_903 - asked + 1)
        }
        suite.expect(RestartDiagnostics.endedInOrder(months, startedAt: 1_798_068_903) == true && asked == 2,
                     "two records are read, not all of them (\(asked))")
    }

    private static func panicReports(_ suite: TestSuite) {
        let start = Date(timeIntervalSince1970: 1_798_045_601)
        func found(_ files: (String, TimeInterval)...) -> String? {
            RestartDiagnostics.panicReport(in: files.map { ($0.0, start.addingTimeInterval($0.1)) }, startedAt: start)
        }
        suite.expect(found(("Kernel-2026-12-23-140642.panic", 1)) == "Kernel-2026-12-23-140642.panic"
                         && found(("Kernel_2023-05-01-101010_Mac.panic", 90)) != nil
                         && found(("panic-full-2026-12-23-140642.0002.ips", 90)) != nil,
                     "a panic report written since this start is about the session before it")
        suite.expect(found(("Kernel-2026-12-20-101010.panic", -86_400)) == nil && found(("Kernel-x.panic", -61)) == nil,
                     "an older panic is not the cause of this restart")
        suite.expect(found(("Kernel_2026-12-23-140334_Mac.gpuRestart", 5), ("WindowServer-2026-12-23-140240.ips", 5),
                           (".contents.panic", 5), ("panic-full.txt", 5), ("", 5)) == nil,
                     "a GPU restart, an app's crash and hidden files are not a panic")
        suite.expect(found(("Kernel-a.panic", 2), ("Kernel-b.panic", 40), ("Kernel-c.panic", -90)) == "Kernel-b.panic",
                     "the newest report counts")
    }

    private static func panicFolder(_ suite: TestSuite) {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent("restart-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: folder) }
        try? manager.createDirectory(at: folder.appendingPathComponent("Retired"), withIntermediateDirectories: true)
        for name in ["Kernel-new.panic", ".contents.panic", "Retired/Kernel-old.panic"] {
            manager.createFile(atPath: folder.appendingPathComponent(name).path, contents: Data("x".utf8))
        }
        let names = (SystemDiagnosticsReader.panicReports(in: folder.path) ?? []).map(\.name).filter { $0 != "Retired" }
        suite.expect(Set(names) == ["Kernel-new.panic", "Kernel-old.panic"],
                     "reports are found in the folder and in Retired (\(names))")
        suite.expect(SystemDiagnosticsReader.panicReports(in: folder.path + "/missing")?.isEmpty == true,
                     "without the folder there are no reports")
        // As for a user who is not an administrator.
        try? manager.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.path)
        suite.expect(SystemDiagnosticsReader.panicReports(in: folder.path) == nil,
                     "a folder that cannot be read is not a folder without reports")
        try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
    }

    /// Without the reports a panic looks like any other abrupt end, so no
    /// other cause is claimed.
    private static func unreadableReports(_ suite: TestSuite) {
        func unread(inOrder: Bool?, chipset: UInt32? = nil) -> RestartDiagnostics.Report {
            RestartDiagnostics.evaluate(.init(endedInOrder: inOrder, panicReportsRead: false, chipset: chipset))
        }
        for chipset: UInt32? in [nil, 0, bits(1), bits(16), bits(1, 16), bits(19)] {
            let report = unread(inOrder: false, chipset: chipset)
            suite.expect(report.cause == .unknown && report.candidates.isEmpty && report.level == .check,
                         "an abrupt end with unread reports stays unknown (\(String(describing: chipset)))")
        }
        suite.expect(unread(inOrder: true).cause == .normal && unread(inOrder: nil).cause == .unknown,
                     "the records of macOS mean the same without the reports")
        for language in AppLanguage.allCases {
            let s = FeatureStrings.systemChecks(language)
            suite.expect(s.restartNote(unread(inOrder: false, chipset: 0)) == s.restartNoReportsNote
                             && s.restartNote(unread(inOrder: nil)) == s.restartNoRecordNote
                             && s.restartNoReportsNote != s.restartAbruptNote,
                         "\(language): the page says that the panic reports could not be read")
        }
    }

    private static func chipsetRegister(_ suite: TestSuite) {
        let single: [(UInt32, Cause)] = [
            (1, .powerButton), (16, .resetButton), (0, .overheating), (9, .overheating),
            (25, .watchdog), (23, .processorError), (27, .processorError), (30, .processorError),
        ]
        for (bit, cause) in single {
            suite.expect(RestartDiagnostics.recordedCauses(1 << bit) == [cause]
                             && evaluate(inOrder: false, chipset: 1 << bit).cause == cause,
                         "bit \(bit) of the register is \(cause)")
        }
        let known = Set(single.map(\.0))
        for bit in UInt32(0)..<32 where !known.contains(bit) {
            suite.expect(RestartDiagnostics.recordedCauses(1 << bit).isEmpty, "bit \(bit) names no cause on its own")
        }
        suite.expect(RestartDiagnostics.recordedCauses(bits(0, 9)) == [.overheating],
                     "two bits of the same cause are one cause")
        // Bit 11 has no known meaning and changes nothing.
        suite.expect(RestartDiagnostics.recordedCauses(0x0008_0800).isEmpty
                         && RestartDiagnostics.recordedCauses(0x0800_0800) == [.processorError],
                     "a software reset names no cause, a data fabric error does")
    }

    // MARK: - What it means

    private static func causes(_ suite: TestSuite) {
        suite.expect(evaluate(inOrder: true).cause == .normal && evaluate(inOrder: true, chipset: bits(19)).cause == .normal,
                     "an ordered end is a normal restart")
        suite.expect(evaluate(inOrder: false, panic: "Kernel-x.panic").cause == .kernelPanic
                         && evaluate(inOrder: true, panic: "Kernel-x.panic").cause == .kernelPanic
                         && evaluate(inOrder: nil, panic: "Kernel-x.panic").cause == .kernelPanic
                         && evaluate(inOrder: false, panic: "Kernel-x.panic", chipset: bits(1, 25)).cause == .kernelPanic,
                     "a panic report is the best evidence there is, also after the shutdown record")
        suite.expect(evaluate(inOrder: false).cause == .unknown,
                     "without the chipset's register an abrupt end stays unknown")
        suite.expect(evaluate(inOrder: false, chipset: 0).cause == .powerLoss
                         && evaluate(inOrder: false, chipset: bits(11)).cause == .powerLoss,
                     "an abrupt end with no cause in the register is most likely a power cut")
        for bit: UInt32 in [2, 4, 17, 18, 19, 20, 21, 22, 24, 26, 29, 31] {
            suite.expect(evaluate(inOrder: false, chipset: 1 << bit).cause == .unknown,
                         "bit \(bit) rules a power cut out and names nothing else")
        }
        let levels: [(RestartDiagnostics.Report, SystemCheckLevel)] = [
            (evaluate(inOrder: true), .good), (evaluate(inOrder: nil), .info), (evaluate(inOrder: false), .check),
            (evaluate(inOrder: false, panic: "x.panic"), .problem), (evaluate(inOrder: false, chipset: bits(0)), .problem),
            (evaluate(inOrder: false, chipset: bits(27)), .problem), (evaluate(inOrder: false, chipset: bits(1)), .check),
            (evaluate(inOrder: false, chipset: 0), .check),
        ]
        suite.expect(levels.allSatisfy { $0.0.level == $0.1 }, "the symbol follows how serious the cause is")
        let report = evaluate(inOrder: false, chipset: bits(16, 19))
        suite.expect(report.chipset == bits(16, 19) && report.cause == .resetButton,
                     "the software reset of an earlier restart does not hide the button")
    }

    /// The kext never clears the register, so a bit can be days old.
    private static func staleBits(_ suite: TestSuite) {
        for bit: UInt32 in [0, 1, 9, 16, 23, 25, 27] {
            suite.expect(evaluate(inOrder: true, chipset: 1 << bit).cause == .normal,
                         "bit \(bit) is an old one when macOS shut down in order")
            suite.expect(evaluate(inOrder: nil, chipset: 1 << bit).cause == .unknown,
                         "bit \(bit) alone, without the records of macOS, is not an answer")
        }
        let several = evaluate(inOrder: false, chipset: bits(1, 16, 19))
        suite.expect(several.cause == .unknown && several.candidates == [.powerButton, .resetButton],
                     "two causes in the register: neither is claimed, both are shown")
        suite.expect(evaluate(inOrder: false, chipset: bits(1)).candidates.isEmpty, "one cause has no list")
    }

    private static func kextSelector(_ suite: TestSuite) {
        let folder = "../../SMCAMDProcessor_Source/AMDRyzenCPUPowerManagement/"
        let client = SourceText.file(folder + "AMDRyzenCPUPMUserClient.cpp")
        let driver = SourceText.file(folder + "AMDRyzenCPUPowerManagement.cpp")
        suite.expect(AMDKextSelector.resetStatusRead.rawValue == 109 && client.contains("case 109: {")
                         && client.contains("arguments->scalarOutput[0] = provider->resetStatus;"),
                     "selector 109 is the kext's, one scalar")
        suite.expect(driver.components(separatedBy: " readResetStatus(").count == 2,
                     "the kext reads the register once, when it starts")
        let model = SourceText.file("Services/AMD/ProcessorModel.swift")
        suite.expect(model.contains("""
                                          kextVersion.compare("3.48.0", options: .numeric) == .orderedDescending else { return nil }
                                """.trimmingCharacters(in: .whitespaces)),
                     "a kext that does not have the selector is not asked")
    }

    // MARK: - The page

    private static func texts(_ suite: TestSuite) {
        let abrupt = evaluate(inOrder: false)
        let several = evaluate(inOrder: false, chipset: bits(1, 16))
        for language in AppLanguage.allCases {
            let s = FeatureStrings.systemChecks(language)
            suite.expect(Set(Cause.allCases.map(s.restartText)).count == Cause.allCases.count,
                         "\(language): every cause has a sentence of its own")
            suite.expect(s.restartNote(evaluate(inOrder: nil)) == s.restartNoRecordNote
                             && s.restartNote(abrupt) == s.restartAbruptNote
                             && s.restartNote(several) == s.restartSeveralNote,
                         "\(language): an unknown cause says why it is unknown")
            suite.expect(s.restartNote(evaluate(inOrder: false, chipset: bits(1))) == s.restartRecordedNote
                             && s.restartNote(evaluate(inOrder: false, chipset: 0)) == s.restartPowerLossNote
                             && s.restartNote(evaluate(inOrder: true)) == nil,
                         "\(language): a cause from the chipset says where it comes from")
        }
    }

    private static func readsOnlyOnThePage(_ suite: TestSuite) {
        let root = SourceText.root
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        let callers = files.filter {
            (try? String(contentsOf: $0, encoding: .utf8))?.contains("SystemDiagnosticsReader.restartReport()") == true
        }.map(\.lastPathComponent)
        suite.expect(callers == ["SystemChecksModel.swift"],
                     "only the checks of the Hardware Validation page read it (\(callers))")
        MainActor.assumeIsolated {
            let model = SystemChecksModel(usb: nil, audio: nil, sleep: nil, restart: evaluate(inOrder: true))
            suite.expect(model.restart?.cause == .normal && SystemChecksModel.shared.restart == nil
                             && !SystemChecksModel.shared.readingHardware,
                         "nothing is read before the page is on screen")
        }
    }
}
