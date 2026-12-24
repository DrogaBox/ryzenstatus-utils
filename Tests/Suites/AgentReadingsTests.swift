// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// What the agents' files and servers say, read the way they mean it.
enum AgentReadingsTests {
    static func run(_ suite: TestSuite) {
        let now = Date(timeIntervalSince1970: 1_790_100_000)
        compaction(suite, now: now)
        unstartedWindow(suite)
        codexPlan(suite)
        openCodeTwo(suite, now: now)
        openCodeTwoCutStepNewPrompt(suite, now: now)
        renewals(suite)
        strip(suite)
    }

    private static func line(_ json: String) -> Data { Data(json.utf8) }

    private static func json(_ text: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
    }

    private static func at(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: seconds) }

    /// A summary written by a compaction is not a prompt.
    private static func compaction(_ suite: TestSuite, now: Date) {
        let reader = ClaudeReader()
        var compactIdle = AgentLogState()
        let compactSummary = line(#"{"type":"user","isCompactSummary":true,"timestamp":1790088025,"sessionId":"s","message":{"role":"user","content":"This session is being continued from a previous conversation"}}"#)
        suite.expect(reader.parse(compactSummary, state: &compactIdle, now: now).isEmpty && !compactIdle.turnOpen,
                     "a Claude compaction summary never opens a turn")
        let afterCompact = line(#"{"type":"user","timestamp":1790088026,"sessionId":"s","message":{"content":"continue"}}"#)
        suite.expect(reader.parse(afterCompact, state: &compactIdle, now: now)
                        == [.turnBegan(Date(timeIntervalSince1970: 1_790_088_026))],
                     "a prompt after a Claude compaction summary still opens its turn")
        var quotedCompact = AgentLogState()
        let quotedPrompt = line(#"{"type":"user","timestamp":1790088029,"message":{"content":"explain \"isCompactSummary\":true"}}"#)
        suite.expect(reader.parse(quotedPrompt, state: &quotedCompact, now: now)
                        == [.turnBegan(Date(timeIntervalSince1970: 1_790_088_029))],
                     "a prompt quoting the compaction marker still opens its turn")
        var compactOpen = AgentLogState()
        let running = line(#"{"type":"assistant","timestamp":1790088027,"message":{"content":[{"type":"tool_use","name":"Bash","id":"toolu_compact"}],"stop_reason":"tool_use"}}"#)
        _ = reader.parse(running, state: &compactOpen, now: now)
        suite.expect(reader.parse(compactSummary, state: &compactOpen, now: now).isEmpty
                        && compactOpen.turnOpen && compactOpen.runningCommands.contains("toolu_compact"),
                     "a Claude compaction summary inside a turn reports no activity and drops no running command")
    }

    private static func unstartedWindow(_ suite: TestSuite) {
        let now = at(1_790_629_708)
        // A window starts with its first request. Until then the server places
        // its end a whole window after each reading, so it never comes closer.
        func session(_ used: Int, endsIn seconds: Int) -> AgentLimitWindow? {
            AgentCodexServer.limits(json("""
            {"rateLimits":{"limitId":"codex","primary":{"usedPercent":\(used),"windowDurationMins":300,"resetsAt":\(1_790_629_708 + seconds)}}}
            """), observed: now)?.windows.first
        }
        suite.expect(session(0, endsIn: 18_000)?.usedPercent == 0 && session(0, endsIn: 18_000)?.resetsAt == nil
                        && session(0, endsIn: 17_998)?.resetsAt == nil,
                     "a window nothing was spent on yet has no renewal to count down to")
        suite.expect(session(0, endsIn: 17_000)?.resetsAt == now.addingTimeInterval(17_000)
                        && session(1, endsIn: 18_000)?.resetsAt == now.addingTimeInterval(18_000),
                     "a window under way keeps its renewal, even while its use still rounds to zero")

    }

    private static func codexPlan(_ suite: TestSuite) {
        let now = at(1_790_629_708)
        let fallback = AgentCodexServer.summary(json(#"{"rateLimits":{"limitId":"codex","planType":"plus","primary":{"usedPercent":5,"windowDurationMins":300}},"rateLimitsByLimitId":{"codex":{"limitId":"codex","primary":{"usedPercent":5,"windowDurationMins":300}}},"rateLimitResetCredits":null}"#), now: now)
        let otherPlan = AgentCodexServer.summary(json(#"{"rateLimits":{"limitId":"codex_other","planType":"business"},"rateLimitsByLimitId":{"codex_other":{"limitId":"codex_other","planType":"business"}},"rateLimitResetCredits":null}"#), now: now)
        suite.expect(fallback?.plan == "plus" && otherPlan?.plan == nil, "the account's main plan is the one kept")
        let plans = AgentUsageStore()
        let older = now.addingTimeInterval(-60)
        plans.updateCodexPlan("plus", observedAt: older)
        plans.updateCodexPlan("prolite", observedAt: now)
        plans.updateCodexPlan("plus", observedAt: older)
        plans.apply([.plan("plus", observedAt: older)], file: "old", provider: .codex, tracksTurns: true,
                    modified: now)
        suite.expect(plans.codexPlan == "prolite",
                     "a newer account plan replaces stale Plus state, and an older log cannot change it back")
        suite.expect(AgentPlans.codex(planType: "prolite") == AgentPlan(name: "Pro", monthlyPrice: nil),
                     "Codex's own name for Pro reads as Pro")
        // https://developers.openai.com/api/docs/pricing, read on 2026-12-23.
        if let shipped = AgentPriceSource.bundled() {
            let sol = AgentPricing.price(for: "gpt-5.6-sol", in: shipped)
            let astra = AgentPricing.price(for: "gpt-6.3-astra", in: shipped)
            suite.expect(sol?.input == 5 && sol?.output == 30 && sol?.cacheRead == 0.5 && sol?.cacheWrite == 6.25,
                         "GPT-5.6 Sol costs its list price since its promotion ended")
            suite.expect(astra?.input == 8 && astra?.output == 40 && astra?.cacheRead == 0.4 && astra?.cacheWrite == 10,
                         "GPT-6.3 Astra has a price")
        }
    }

    private static func openCodeTwo(_ suite: TestSuite, now: Date) {
        // OpenCode 2 killed in the middle of a reply has no parentID to match.
        var killedTwo = AgentLogState()
        _ = AgentLogParser.parseOpenCode(line(#"{"id":"u1","session_id":"s_k2","time_created":1790091300,"role":"user"}"#), state: &killedTwo, now: now)
        _ = AgentLogParser.parseOpenCode(line(#"{"id":"a1","session_id":"s_k2","time_created":1790091301,"role":"assistant","version":2,"tokens":{"input":5}}"#), state: &killedTwo, now: now)
        let laterTwo = AgentLogParser.parseOpenCode(line(#"{"id":"u2","session_id":"s_k2","time_created":1790178000,"role":"user"}"#), state: &killedTwo, now: now)
        let restartedTwo = AgentLogParser.parseOpenCode(line(#"{"id":"a2","session_id":"s_k2","time_created":1790178001,"role":"assistant","version":2,"tokens":{"input":5},"finish":"stop","time":{"completed":1790178010000}}"#), state: &killedTwo, now: now)
        suite.expect(laterTwo == [.turnActive(at(1_790_178_000))]
                        && restartedTwo.starts(with: [.turnEnded(nil, completed: false, duration: nil), .turnBegan(at(1_790_178_000))])
                        && restartedTwo.contains(.turnEnded(at(1_790_178_010), completed: true, duration: 10))
                        && killedTwo.openCodeSessions["s_k2"]?.writingReplyID == "",
                     "an OpenCode 2 reply that arrives completed after a killed reply restarts from the newer prompt and leaves none writing")


        // Same queued-prompt sequence in OpenCode 2, where rows omit parentID.
        var longTwo = AgentLogState()
        var allTwo: [AgentLogEntry] = []
        for json in [
            #"{"id":"u1","session_id":"s_l2","time_created":1790091400,"role":"user"}"#,
            #"{"id":"a1","session_id":"s_l2","time_created":1790091401,"role":"assistant","version":2,"tokens":{"input":5}}"#,
            #"{"id":"u2","session_id":"s_l2","time_created":1790091460,"role":"user"}"#,
            #"{"id":"a1","session_id":"s_l2","time_created":1790091401,"role":"assistant","version":2,"tokens":{"input":9},"finish":"tool-calls","time":{"completed":1790091500000}}"#,
            #"{"id":"a2","session_id":"s_l2","time_created":1790091501,"role":"assistant","version":2,"tokens":{"input":5},"finish":"stop","time":{"completed":1790091520000}}"#,
        ] {
            allTwo += AgentLogParser.parseOpenCode(line(json), state: &longTwo, now: now)
        }
        suite.expect(allTwo.filter { if case .turnBegan = $0 { return true }; return false }.count == 1
                        && allTwo.filter { if case .turnEnded = $0 { return true }; return false }
                            == [.turnEnded(at(1_790_091_520), completed: true, duration: 120)]
                        && longTwo.openCodeSessions["s_l2"]?.writingReplyID == "",
                     "an OpenCode 2 prompt sent while a reply is still being written joins the task, which ends once")
    }

    /// The part of OpenCode 2's own layout that the reader looks at.
    private static let openCodeTwoTables = """
        CREATE TABLE session_v2 (id TEXT PRIMARY KEY, project_id TEXT, slug TEXT, directory TEXT, version TEXT,
          time_created INTEGER, time_updated INTEGER);
        CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT, type TEXT, seq INTEGER,
          time_created INTEGER, time_updated INTEGER, data TEXT);

        """

    /// A new prompt after a step was cut short must not join the abandoned task.
    private static func openCodeTwoCutStepNewPrompt(_ suite: TestSuite, now: Date) {
        let model = #""model":{"id":"ox-alpha","providerID":"stealth","variant":"default"}"#
        let folder = FileManager.default.temporaryDirectory.appending(path: "ryzenstatus-opencode2-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: "opencode.db").path
        guard NotchAgentTests.openCodeExec(path, openCodeTwoTables + """
        INSERT INTO session_v2 (id, project_id, slug, directory, version, time_created, time_updated)
          VALUES ('ses_cut_new', 'global', 'cut-new', '/Users/me/code/cut', '2.0.27', 1790092000000, 1790092000000);
        INSERT INTO session_message VALUES ('msg_u', 'ses_cut_new', 'user', 0, 1790092000000, 1790092000000,
          '{"text":"","time":{"created":1790092000000}}');
        INSERT INTO session_message VALUES ('msg_a1', 'ses_cut_new', 'assistant', 1, 1790092001000, 1790092001000,
          '{"agent":"build",\(model),"content":[],"time":{"created":1790092001000}}');
        """) else {
            suite.expect(false, "an OpenCode 2 database opens with a step being written")
            return
        }
        let cursor = AgentLogCursor(path: path, provider: .opencode)
        let store = AgentUsageStore()
        store.reportsTransitions = true
        var events: [AgentUsageEvent] = []
        func read(at seconds: TimeInterval) {
            AgentOpenCodeReader.readAppended(cursor) { data in
                let entries = AgentLogParser.parseOpenCode(data, state: &cursor.state, now: at(seconds))
                events += store.apply(entries, file: "\(path)#\(cursor.state.session)", provider: .opencode,
                                      tracksTurns: true, modified: now, now: at(seconds))
            }
        }
        read(at: 1_790_092_002)
        guard NotchAgentTests.openCodeExec(path, """
        UPDATE session_message SET time_updated = 1790092300000,
          data = '{"agent":"build",\(model),"content":[],"time":{"created":1790092001000,"completed":1790092300000}}'
          WHERE id = 'msg_a1';
        """) else {
            suite.expect(false, "OpenCode 2 closes the step it cut short")
            return
        }
        read(at: 1_790_092_301)
        suite.expect(events.isEmpty && store.live.count == 1 && cursor.state.openCodeSessions["ses_cut_new"]?.writingReplyID == "",
                     "a cut-short step closes no turn, but no longer counts as being written")
        guard NotchAgentTests.openCodeExec(path, """
        INSERT INTO session_message VALUES ('msg_u2', 'ses_cut_new', 'user', 2, 1790092901000, 1790092901000,
          '{"text":"","time":{"created":1790092901000}}');
        INSERT INTO session_message VALUES ('msg_a2', 'ses_cut_new', 'assistant', 3, 1790092902000, 1790092912000,
          '{"agent":"build",\(model),"content":[],"finish":"stop","cost":0.125,"tokens":{"input":200,"output":40,"reasoning":0,"cache":{"read":0,"write":0}},"time":{"created":1790092902000,"completed":1790092912000}}');
        """) else {
            suite.expect(false, "OpenCode 2 saves a new prompt after the abandoned step")
            return
        }
        read(at: 1_790_092_913)
        suite.expect(events == [.finished(provider: .opencode, duration: 11, cost: 0.125, tokens: 240, project: "cut")],
                     "a prompt after the idle wait closes the abandoned task quietly and measures only its own reply")
    }


    private static func renewals(_ suite: TestSuite) {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func week(_ used: Double, resets: Date?) -> AgentLimitWindow {
            AgentLimitWindow(id: "claude-week", kind: .weekly, minutes: 10_080, scope: nil, usedPercent: used, resetsAt: resets)
        }
        let warned = week(88, resets: now.addingTimeInterval(-60))
        suite.expect(!AgentLimitSupport.renewalIsReal(warned, current: week(86, resets: now.addingTimeInterval(86_400)), now: now),
                     "a week the reading shows running with about the same use has not renewed")
        suite.expect(!AgentLimitSupport.renewalIsReal(warned, current: week(75, resets: now.addingTimeInterval(86_400)), now: now),
                     "two sources a few points apart are not a renewal")
        suite.expect(AgentLimitSupport.renewalIsReal(warned, current: week(2, resets: now.addingTimeInterval(604_800)), now: now),
                     "a week whose use has fallen to near nothing has renewed")
        suite.expect(AgentLimitSupport.renewalIsReal(warned, current: week(88, resets: now.addingTimeInterval(-10)), now: now),
                     "a reading whose own renewal time has passed agrees that it renewed")
        suite.expect(!AgentLimitSupport.bankedReset(week(85, resets: nil), to: week(78, resets: nil), observedAt: now),
                     "a small fall between readings is not a banked reset")
        suite.expect(AgentLimitSupport.bankedReset(week(85, resets: nil), to: week(3, resets: nil), observedAt: now),
                     "a fall to near nothing is a banked reset")
    }

    private static func strip(_ suite: TestSuite) {
        let now = at(1_790_629_708)
        func session(_ provider: AgentProvider, startedAgo: TimeInterval) -> AgentLiveSession {
            AgentLiveSession(id: provider.rawValue, provider: provider, started: now.addingTimeInterval(-startedAgo),
                             lastActivity: now, model: "claude-opus-5-5", project: "app",
                             tokens: AgentTokens(input: 1200, cacheWrite: 0, cacheRead: 0, output: 300), cost: 4.56)
        }
        func snapshot(_ live: [AgentLiveSession], limits: [AgentProvider: AgentLimits] = [:]) -> AgentUsageSnapshot {
            AgentUsageSummary.snapshot(records: [], limits: limits, live: live, plans: [:],
                                       providers: [.claude, .codex], now: now)
        }
        let limited = snapshot([], limits: [.claude: AgentLimits(provider: .claude, windows: [
            AgentLimitWindow(id: "w", kind: .weekly, minutes: 10_080, scope: nil, usedPercent: 79,
                             resetsAt: now.addingTimeInterval(86_400))], observedAt: now, source: .claudeApp)])
        let codexTight = AgentLimits(provider: .codex, windows: [
            AgentLimitWindow(id: "cs", kind: .session, minutes: 300, scope: nil, usedPercent: 88,
                             resetsAt: now.addingTimeInterval(3_600)),
            AgentLimitWindow(id: "cw", kind: .weekly, minutes: 10_080, scope: nil, usedPercent: 40,
                             resetsAt: now.addingTimeInterval(86_400))], observedAt: now, source: .sessionLog)
        let together = snapshot([session(.claude, startedAgo: 754), session(.codex, startedAgo: 60)],
                                limits: [.claude: limited.limits[.claude]!, .codex: codexTight])
        suite.expect(NotchAgentSupport.stripReading(together, readout: .limit, display: .used, now: now)
                        == AgentFormat.percent(0.88)
                        && NotchAgentSupport.stripProvider(together, readout: .limit, focus: .mostUsed, now: now) == .codex,
                     "with several agents working the strip shows the tightest limit in that agent's colour")
        // Codex's session window renews with no new reading from either agent.
        let renewedAt = now.addingTimeInterval(3_601)
        suite.expect(NotchAgentSupport.stripReading(together, readout: .limit, display: .used, now: renewedAt)
                        == AgentFormat.percent(0.79)
                        && NotchAgentSupport.stripProvider(together, readout: .limit, focus: .mostUsed, now: renewedAt) == .claude,
                     "once the tightest window renews, the number and its colour move to the other working agent together")
        suite.expect(NotchAgentSupport.stripReading(together, readout: .limit, display: .used, focus: .weekly, now: now)
                        == AgentFormat.percent(0.79)
                        && NotchAgentSupport.stripProvider(together, readout: .limit, focus: .weekly, now: now) == .claude
                        && NotchAgentSupport.stripReading(together, readout: .limit, display: .used, focus: .session, now: now)
                            == AgentFormat.percent(0.88),
                     "the tightest of the chosen windows wins, and an agent without one does not stand in for it")
        let onlyClaude = snapshot([session(.claude, startedAgo: 754)], limits: [.claude: limited.limits[.claude]!, .codex: codexTight])
        suite.expect(NotchAgentSupport.stripReading(onlyClaude, readout: .limit, display: .used, now: now)
                        == AgentFormat.percent(0.79),
                     "an idle agent's limit never reaches the strip")
        let unlimitedFirst = snapshot([session(.claude, startedAgo: 754), session(.codex, startedAgo: 60)],
                                      limits: [.codex: codexTight])
        suite.expect(NotchAgentSupport.stripReading(unlimitedFirst, readout: .limit, display: .used, now: now)
                        == AgentFormat.percent(0.88)
                        && NotchAgentSupport.stripProvider(unlimitedFirst, readout: .elapsed, focus: .mostUsed, now: now) == .claude
                        && NotchAgentSupport.stripSampleSnapshot(unlimitedFirst, provider: .claude, focus: .mostUsed, now: now)
                            == unlimitedFirst,
                     "a working agent without a known limit leaves the reading to one that has one, with no example data")
        let tied = snapshot([session(.claude, startedAgo: 754), session(.codex, startedAgo: 60)],
                            limits: [.claude: limited.limits[.claude]!,
                                     .codex: AgentLimits(provider: .codex, windows: [
                                        AgentLimitWindow(id: "t", kind: .weekly, minutes: 10_080, scope: nil, usedPercent: 79,
                                                         resetsAt: now.addingTimeInterval(86_400))],
                                                         observedAt: now, source: .sessionLog)])
        suite.expect(NotchAgentSupport.stripProvider(tied, readout: .limit, focus: .mostUsed, now: now) == .claude,
                     "on a tie the first working agent keeps the strip")
    }
}
