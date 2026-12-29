import Foundation
import XCTest

@testable import Liny

final class ProtocolTests: XCTestCase {
    func testPromptCommandPreservesArgumentsAndNonCommandText() throws {
        let json = #"""
            {"id":"opaque","version":"v1","command":"/skill:triage","description":"排查",
             "hint":"模块","source":"项目 · .liny/skills/triage/SKILL.md","kind":"skill"}
            """#
        let skill = try JSONDecoder().decode(PhonePrompt.self, from: Data(json.utf8))
        XCTAssertEqual(skill.kind, .skill)
        let raw = "\"A B\"  中文 👋🏻\t1  "
        let input = PhonePromptInput("/Skill:Tr\t" + raw)
        XCTAssertEqual(input.prefix, "/Skill:Tr")
        XCTAssertEqual(input.arguments, raw)
        XCTAssertEqual(input.inserting("正文", for: skill), "正文")
        for text in ["", "/", "/skill:triage 模块"] {
            XCTAssertEqual(PhonePromptInput(text).inserting("正文", for: skill), "正文")
        }
        for text in ["已有说明 👨‍💻", "/Users/sample/test", "/review 另一命令", "/skill:triage\n保留这行", " /skill:tri"] {
            XCTAssertEqual(PhonePromptInput(text).inserting("正文", for: skill), text + "\n\n正文")
        }
    }

    func testPromptCapabilityRequiresFlagIncludingDuringIncrementalPoll() throws {
        var initial = catalog([])
        let legacy = try JSONDecoder().decode(Catalog.self, from: JSONEncoder().encode(initial))
        XCTAssertNil(legacy.promptTemplates)
        initial.providersTag = String(repeating: "a", count: 32)
        let known = try XCTUnwrap(KnownProviders(initial))
        var update = initial
        update.providers = []
        update.providersUnchanged = true
        update.promptTemplates = true
        let wire = try JSONDecoder().decode(Catalog.self, from: JSONEncoder().encode(update))
        XCTAssertEqual(try wire.resolved(known: known).promptTemplates, true)
        update.promptTemplates = false
        XCTAssertEqual(try update.resolved(known: known).promptTemplates, false)
    }

    func testQuestionResponseHasExactlyOneIntentAndAnOpaqueID() throws {
        let json = """
            {"id":"provider:7a","jid":"one","sid":"s","pid":"p","member":"示例","project":"笔记","groupID":"g",
            "kind":"clarification","title":"以什么格式导出？","detail":"导出笔记","acceptsText":true,
            "choices":[{"id":"md","label":"Markdown"}]}
            """
        let question = try JSONDecoder().decode(PhoneQuestion.self, from: Data(json.utf8))
        XCTAssertNil(QuestionReply(question, .text(" \n")))
        XCTAssertNil(QuestionReply(question, .choice("other")))
        for (intent, field) in [
            (QuestionResponse.text(" PDF "), "answer"), (.choice("md"), "choice"), (.dismiss, "dismiss"),
        ] {
            let reply = try XCTUnwrap(QuestionReply(question, intent))
            let payload = try XCTUnwrap(
                JSONSerialization.jsonObject(with: JSONEncoder().encode(reply)) as? [String: Any])
            XCTAssertEqual(Set(payload.keys), ["id", "jid", "requestID", field])
            XCTAssertEqual(reply.id, "provider:7a")
            XCTAssertEqual(reply.jid, question.jid)
            XCTAssertEqual(reply.requestID.count, 32)
            XCTAssertTrue(reply.requestID.allSatisfy { "0123456789abcdef".contains($0) })
            XCTAssertEqual(QuestionReply(question, intent, retry: reply), reply)
            XCTAssertNotEqual(QuestionReply(question, .text("CSV"), retry: reply)?.requestID, reply.requestID)
        }
        let approval = try JSONDecoder().decode(
            PhoneQuestion.self, from: Data(json.replacingOccurrences(of: "clarification", with: "approval").utf8))
        XCTAssertFalse(approval.acceptsAnswer)
        XCTAssertNil(QuestionReply(approval, .text("同意")))
        XCTAssertNil(QuestionReply(approval, .dismiss))
        XCTAssertEqual(QuestionReply(approval, .choice("md"))?.choice, "md")
        let textOnly = """
            {"id":"format","jid":"a","sid":"s","pid":"p","member":"甲","project":"项目",
            "kind":"clarification","title":"如何导出？","detail":"","acceptsText":true}
            """
        let free = try JSONDecoder().decode(PhoneQuestion.self, from: Data(textOnly.utf8))
        XCTAssertTrue(free.options.isEmpty)
        XCTAssertEqual(QuestionReply(free, .text("PDF"))?.answer, "PDF")
    }

    func testCompetitionOpensFirstCandidateAndOnlySendsPresetReference() throws {
        var options = catalog([])
        let preset = TeamPreset(
            id: "p", name: "两份方案", revision: "r", flow: "competition", summary: "方案竞赛",
            members: ["甲", "乙"], verificationCommand: "swift test")
        options.teamPresets = [preset]
        var draft = NewTaskDraft(catalog: options, projectID: "a")
        draft.prompt = "调整搜索栏"
        draft.teamPreset = preset
        let request = draft.submission()
        XCTAssertNil(draft.problem(in: options))
        XCTAssertEqual(request.route, "/send")
        XCTAssertEqual(request.teamPreset, preset.reference)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(request), as: UTF8.self).contains("swift test"))
        let receipt = Receipt(sids: ["a", "b"], jids: ["j1", "j2"])
        XCTAssertEqual(receipt.initialSession(for: request, catalog: options), "a")
        XCTAssertEqual(receipt.initialSession(for: request, savedFlow: "competition"), "a")
        let raw = """
            {"id":"first","state":"failed","source":"sample","output":"test failed","started":2,"ended":5,
             "exitCode":1,"host":"示例机","command":"swift test"}
            """
        let check = try JSONDecoder().decode(CandidateVerification.self, from: Data(raw.utf8))
        XCTAssertEqual(check.title, "验收未通过")
        XCTAssertEqual(check.exitCode, 1)
        XCTAssertEqual(TeamOverview(id: "g", flow: "competition", members: []).title, "方案竞赛")
    }

    func testMacPairingLinkIsStrictlyParsed() throws {
        let client = LinkClient()
        let key = Data(repeating: 17, count: 32).base64EncodedString().dropLast()
        let raw = "https://relay.example.test:18443/#pair=" + key
        XCTAssertEqual(try client.pairingCode("  " + raw + "\n"), String(key))
        XCTAssertEqual(try client.bound(to: raw).origin?.absoluteString, "https://relay.example.test:18443")
        let direct = "liny://studio.local:20123/#pair=" + key
        XCTAssertEqual(try client.pairingCode(direct), String(key))
        XCTAssertEqual(try client.bound(to: direct).origin?.absoluteString, "liny://studio.local:20123")
        XCTAssertEqual(try client.bound(to: "https://other.example.test/").origin?.absoluteString,
                       "https://other.example.test")
        let pinned = try client.bound(to: raw)
        XCTAssertThrowsError(try pinned.pairingCode(raw.replacingOccurrences(of: "18443", with: "18444")))
        XCTAssertThrowsError(try pinned.pairingCode(direct))
        for bad in [
            "", String(key), raw + "&a=b", raw + "=", raw.replacingOccurrences(of: "#", with: "?"),
            raw.replacingOccurrences(of: "18443", with: "65536"), String(raw.dropLast()),
            raw.replacingOccurrences(of: "18443", with: "0"),
            raw.replacingOccurrences(of: "https", with: "http"),
            raw.replacingOccurrences(of: "//", with: "//user:password@"),
            raw.replacingOccurrences(of: "/#", with: "/path/#"),
            raw.replacingOccurrences(of: "/#", with: "/?arg=hello/#"),
            direct.replacingOccurrences(of: ":20123", with: ""),
            direct.replacingOccurrences(of: "liny", with: "file"),
            "http://127.0.0.1:18973/#pair=" + key,
        ] {
            XCTAssertThrowsError(try client.pairingCode(bad))
        }
    }

    func testRequestIDsAreIndependentAndBoundToTheResponse() throws {
        let key = try LinkKey(String(Data(repeating: 11, count: 32).base64EncodedString().dropLast()))
        let data = Data("示例请求".utf8)
        let one = try key.request(data)
        let two = try key.request(data)
        XCTAssertNotEqual(one.id, two.id)
        XCTAssertNotEqual(one.packet, two.packet)
        XCTAssertEqual(one.channel.count, 64)
        XCTAssertEqual(one.id.count, 32)
        XCTAssertThrowsError(try key.open(two, for: one.id))
        XCTAssertThrowsError(try key.open(one, for: one.id))
    }

    func testTemporaryNoticeKeepsLegacyOutboxAndNewReason() throws {
        let packet = Data(#"{"status":503,"body":{"retryable":true,"message":"正在恢复。"}}"#.utf8)
        struct LegacyFailure: Decodable {
            struct Failure: Decodable { let error: String }
            let body: Failure
        }
        XCTAssertThrowsError(try JSONDecoder().decode(LegacyFailure.self, from: packet))
        XCTAssertThrowsError(try LinkClient.decodeReply([String: Bool].self, from: packet)) {
            XCTAssertEqual($0 as? LinkFailure, .temporary("正在恢复。"))
        }
    }

    func testMacCanReadSpecialDiffPaths() throws {
        let file = "测试/对话 #2 + A&B?%2F.swift"
        let path = try LinkClient.path("/diff", id: "job", file: file)
        XCTAssertTrue(path.contains("%2B"))
        XCTAssertFalse(path.contains("+"))
        let parts = try XCTUnwrap(URLComponents(string: path))
        XCTAssertEqual(
            parts.queryItems, [URLQueryItem(name: "id", value: "job"), URLQueryItem(name: "path", value: file)])
        XCTAssertNil(parts.fragment)
    }

    func testOnlyMatchingTaggedHistoryCanResolveAnOmittedTurnsArray() throws {
        let tag = "0123456789abcdef0123456789abcdef"
        let detail = Conversation(session: session("A", project: "a", updated: 1), turns: [])
        let known = try XCTUnwrap(KnownTurns(detail, tag: tag))
        for bad in [tag.uppercased(), String(tag.dropLast()), tag + "0", String(repeating: "g", count: 32)] {
            XCTAssertNil(KnownTurns(detail, tag: bad))
        }
        XCTAssertEqual(try LinkClient.sessionPath(id: "A", known: nil), "/session?id=A&details=1")
        XCTAssertEqual(try LinkClient.sessionPath(id: "B", known: known), "/session?id=B&details=1")
        XCTAssertEqual(try LinkClient.sessionPath(id: "A", known: known), "/session?id=A&details=1&knownTurns=" + tag)
        let encoded = String(decoding: try JSONEncoder().encode(detail.session), as: UTF8.self)
        let json = """
            {"status":200,"body":{"session":\(encoded),"turnsTag":"\(tag)","turnsUnchanged":true}}
            """
        var update = try LinkClient.decodeReply(SessionUpdate.self, from: Data(json.utf8))
        XCTAssertEqual(try update.resolved(id: "A", known: known), detail)
        let malformed = """
            {"status":200,"body":{"session":\(encoded),"turns":null,"turnsTag":"\(tag)","turnsUnchanged":true}}
            """
        XCTAssertThrowsError(try LinkClient.decodeReply(SessionUpdate.self, from: Data(malformed.utf8))) {
            XCTAssertEqual($0 as? LinkFailure, .invalidReply)
        }
        let full = #"{"status":200,"body":{"session":\#(encoded),"turns":[]}}"#
        let complete = try LinkClient.decodeReply(SessionUpdate.self, from: Data(full.utf8))
        XCTAssertEqual(try complete.resolved(id: "A", known: nil), detail)
        XCTAssertThrowsError(try update.resolved(id: "A", known: nil))
        XCTAssertThrowsError(try update.resolved(id: "B", known: known))
        let other = Conversation(session: session("B", project: "a", updated: 1), turns: [])
        XCTAssertThrowsError(try update.resolved(id: "A", known: KnownTurns(other, tag: tag)))
        update.turnsUnchanged = nil
        XCTAssertThrowsError(try update.resolved(id: "A", known: known))
        update.turnsUnchanged = true
        update.turnsTag = String(repeating: "0", count: 32)
        XCTAssertThrowsError(try update.resolved(id: "A", known: known))
    }

    func testReplyStatusSelectsTheBodyDecoderAndPreservesRejectionReasons() throws {
        func decode(_ json: String) throws -> [String: String] {
            try LinkClient.decodeReply([String: String].self, from: Data(json.utf8))
        }
        XCTAssertEqual(try decode(#"{"status":200,"body":{"error":"历史记录"}}"#), ["error": "历史记录"])
        XCTAssertThrowsError(try decode(#"{"status":404,"body":{"error":"已经归档"}}"#)) {
            XCTAssertEqual($0 as? LinkFailure, .rejected("已经归档"))
        }
        for malformed in [#"{"status":200,"body":42}"#, #"{"status":500,"body":{}}"#, #"{"status":302,"body":{}}"#] {
            XCTAssertThrowsError(try decode(malformed)) { XCTAssertEqual($0 as? LinkFailure, .invalidReply) }
        }
    }

    func testPendingEngineReceiptKeepsTheIntentForLaterVerification() {
        let pending = #"{"status":504,"body":{"pending":true}}"#
        XCTAssertThrowsError(try LinkClient.decodeReply([String: Bool].self, from: Data(pending.utf8))) {
            XCTAssertEqual($0 as? LinkFailure, .pendingReceipt)
        }
        for status in [408, 429, 500, 503] {
            let response = #"{"status":\#(status),"body":{"error":"暂时无法取得回执"}}"#
            XCTAssertThrowsError(try LinkClient.decodeReply([String: Bool].self, from: Data(response.utf8))) {
                XCTAssertEqual($0 as? LinkFailure, .temporary("暂时无法取得回执"))
            }
        }
    }

    func testOnlyConfirmedProviderSnapshotsCanReuseModels() throws {
        let tag = String(repeating: "a", count: 32)
        let provider = Provider(
            id: "custom", title: "自定义", available: true, message: "", version: "", models: [], defaultModel: nil)
        var initial = Catalog(
            projects: [], sessions: [], providers: [provider], bots: [], selected: "", revision: 1, providersTag: tag)
        let known = try XCTUnwrap(KnownProviders(initial))
        var update = Catalog(
            projects: [Project(id: "next", name: "项目")], sessions: [], providers: [], bots: [], selected: "",
            revision: 2, providersTag: tag, providersUnchanged: true)
        let decoded = try JSONDecoder().decode(Catalog.self, from: JSONEncoder().encode(update))
        let result = try decoded.resolved(known: known)
        XCTAssertEqual(result.projects, update.projects)
        XCTAssertEqual(result.providers, initial.providers)
        XCTAssertEqual(KnownProviders(result)?.tag, tag)
        XCTAssertThrowsError(try update.resolved(known: nil))
        XCTAssertNil(KnownProviders(update))
        update.providers = [provider]
        XCTAssertThrowsError(try update.resolved(known: known))
        update.providers = []
        update.providersTag = String(repeating: "b", count: 32)
        XCTAssertThrowsError(try update.resolved(known: known))
        update.providersUnchanged = false
        XCTAssertEqual(try update.resolved(known: known).providers, [])
        initial.providersTag = "invalid"
        XCTAssertNil(KnownProviders(initial))
    }

    func testDispatchSettingsFollowProjectAndBot() throws {
        let bot = Bot(
            id: "review", name: "审查", provider: "codex", model: "small", effort: "high", mode: "ask", auto: false)
        let provider = Provider(
            id: "claude", title: "Claude", available: true, message: "", version: "", models: [], defaultModel: nil)
        let catalog = Catalog(
            projects: [Project(id: "example", name: "示例")], sessions: [], providers: [provider],
            bots: [bot], selected: "", revision: 1)
        var draft = NewTaskDraft(catalog: catalog)
        XCTAssertEqual(draft.targets.first?.mode, "ask")
        draft.chooseProject("example", in: catalog)
        XCTAssertEqual(draft.targets.first?.mode, "agent")
        draft.chooseTargets(draft.targets + [bot.target])
        draft.prompt = "  检查文本\n第二行  "
        let work = draft.submission()
        XCTAssertEqual(work.prompt, "检查文本\n第二行")
        XCTAssertEqual(work.targets.map(\.provider), ["claude", "codex"])
        XCTAssertNil(work.targets[0].auto)
        XCTAssertEqual(work.targets[1].auto, false)
        XCTAssertNil(draft.problem(in: catalog))
        draft.targets[1].model = "other"
        XCTAssertNotNil(draft.problem(in: catalog))
        XCTAssertEqual(try JSONDecoder().decode(Submission.self, from: JSONEncoder().encode(work)), work)
    }

    private func session(
        _ id: String, project: String, updated: Double, auto: Bool = false, botID: String = ""
    ) -> Session {
        Session(
            id: id, pid: project, title: "示例任务", updated: updated, provider: "codex", model: "model-" + id,
            effort: "high", mode: "edit", auto: auto, botID: botID, status: "已完成", running: false, unread: false,
            groupID: nil)
    }

    private func catalog(_ sessions: [Session], selected: String = "current") -> Catalog {
        Catalog(
            projects: [Project(id: "a", name: "相册"), Project(id: "b", name: "相册")],
            sessions: sessions,
            providers: ["claude", "codex"].map {
                Provider(id: $0, title: $0, available: true, message: "", version: "", models: [], defaultModel: nil)
            },
            bots: [
                Bot(
                    id: "review", name: "审查", provider: "codex", model: "updated", effort: "low",
                    mode: "ask", auto: false)
            ], selected: selected, revision: 1)
    }

    func testFastIsPerConversationAndIndependentOfEffort() throws {
        var previous = session("current", project: "a", updated: 3)
        previous.codexFast = true
        var state = catalog([previous])
        let old = state.providers[1]
        XCTAssertFalse(old.offersFast(for: previous.target))
        XCTAssertNil(previous.target.withCodexSpeed(in: state).codexFast)

        let json = """
            {"id":"codex","title":"ChatGPT","available":true,"message":"","version":"",
             "models":[{"id":"model-current","title":"A","efforts":["high"]},
                       {"id":"basic","title":"B","efforts":[],"supportsFast":false}],
             "defaultModel":"basic","supportsCodexFast":true}
            """
        let agent = try JSONDecoder().decode(Provider.self, from: Data(json.utf8))
        state.providers[1] = agent
        XCTAssertTrue(agent.offersFast(for: previous.target))
        XCTAssertFalse(agent.offersFast(for: Target(provider: "codex")))
        XCTAssertFalse(agent.offersFast(for: state.bots[0].target))
        let plan = ReplyPlan(session: previous, selection: previous.target, auto: false, catalog: state)
        let reply = plan.submission(prompt: "继续")
        XCTAssertEqual(reply.targets[0].codexFast, true)
        XCTAssertEqual(reply.targets[0].effort, "high")
        XCTAssertEqual(try JSONDecoder().decode(Submission.self, from: JSONEncoder().encode(reply)), reply)

        var draft = NewTaskDraft(catalog: state)
        let standard = draft.submission().withCodexSpeed(in: state)
        XCTAssertEqual(standard.targets[0].codexFast, false)
        draft.chooseTargets([
            previous.target, Target(provider: "codex", model: "basic", codexFast: true),
            Target(provider: "claude", codexFast: true), state.bots[0].target,
        ])
        let submission = draft.submission().withCodexSpeed(in: state)
        let bytes = try JSONEncoder().encode(submission)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let targets = try XCTUnwrap(object["targets"] as? [[String: Any]])
        XCTAssertEqual(targets[0]["codexFast"] as? Bool, true)
        XCTAssertEqual(targets[1]["codexFast"] as? Bool, false)
        XCTAssertNil(targets[2]["codexFast"])
        XCTAssertNil(targets[3]["codexFast"])
    }

    func testNewTaskPrefersMacSelectionOnlyWithinItsProject() {
        let current = session("current", project: "a", updated: 5)
        let latest = session("latest", project: "b", updated: 4, auto: true)
        let catalog = catalog([
            session("pinned", project: "b", updated: 1), session("newest", project: "a", updated: 10),
            current, latest,
        ])
        let global = NewTaskDraft(catalog: catalog)
        XCTAssertEqual(global.pid, "a")
        XCTAssertEqual(global.targets, [current.target])
        XCTAssertEqual(NewTaskDraft(catalog: catalog, projectID: "a").targets, [current.target])
        let other = NewTaskDraft(catalog: catalog, projectID: "b").submission()
        XCTAssertEqual(other.pid, "b")
        XCTAssertEqual(other.sid, "")
        XCTAssertEqual(other.targets, [latest.target])
        XCTAssertTrue(other.auto)
    }

    func testEmptyProjectAndFreeChatStartWithIndependentDefaults() {
        let catalog = catalog([session("current", project: "a", updated: 1)])
        var draft = NewTaskDraft(catalog: catalog, projectID: "b")
        XCTAssertEqual(draft.pid, "b")
        XCTAssertEqual(draft.targets, [Target(provider: "claude", mode: "agent")])
        XCTAssertTrue(draft.auto)
        let free = NewTaskDraft(catalog: catalog, projectID: "scratch")
        XCTAssertEqual(free.pid, "scratch")
        XCTAssertEqual(free.targets, [Target(provider: "claude", mode: "ask")])
        XCTAssertTrue(free.auto)
        XCTAssertNil(free.problem(in: catalog))

        draft.prompt = "检查列表"
        draft.chooseProject("a", in: catalog)
        XCTAssertEqual(draft.targets, [catalog.sessions[0].target])
        XCTAssertFalse(draft.auto)
        draft.chooseProject("scratch", in: catalog)
        XCTAssertEqual(draft.targets, free.targets)
        XCTAssertTrue(draft.auto)
        XCTAssertEqual(draft.prompt, "检查列表")
    }

    func testRemovedProjectCanBeReselectedWithoutLosingExplicitTeam() {
        let catalog = catalog([session("current", project: "a", updated: 1)])
        var draft = NewTaskDraft(catalog: catalog, projectID: "removed")
        XCTAssertEqual(draft.pid, "removed")
        XCTAssertEqual(draft.problem(in: catalog), "项目已移除，请重新选择。")
        draft.chooseTargets(draft.targets + [catalog.bots[0].target])
        draft.auto = false
        draft.chooseProject("scratch", in: catalog)
        XCTAssertNil(draft.problem(in: catalog))
        XCTAssertEqual(draft.targets, [Target(provider: "claude", mode: "ask"), catalog.bots[0].target])
        XCTAssertFalse(draft.submission().auto)
    }

    func testFreeChatUsesCurrentBotSettingsForItsMostRecentSession() {
        let catalog = catalog([
            session("current", project: "a", updated: 5),
            session("previous", project: "scratch", updated: 4, auto: true, botID: "review"),
        ])
        let draft = NewTaskDraft(catalog: catalog, projectID: "scratch")
        XCTAssertEqual(draft.targets, [catalog.bots[0].target])
        XCTAssertNil(draft.problem(in: catalog))
        XCTAssertFalse(draft.submission().auto)
    }

    private func review(_ id: String, model: String, groupID: String? = "team", botID: String = "review") -> Session {
        Session(
            id: id, pid: "a", title: "示例任务", updated: 1, provider: "codex", model: model, effort: "high",
            mode: "ask", auto: false, botID: botID, status: "已完成", running: false, unread: false, groupID: groupID)
    }

    func testTeamReplyPreviewAndSubmissionKeepOnlyTheCurrentBotsAssignment() throws {
        let member = review("one", model: "assigned")
        let other = review("two", model: "second")
        let bot = Bot(
            id: "review", name: "审查", provider: "codex", model: "global", effort: "low", mode: "agent", auto: true)
        let alternate = Bot(
            id: "another", name: "审查", provider: "claude", model: "other", effort: "max", mode: "edit", auto: true)
        let catalog = Catalog(
            projects: [Project(id: "a", name: "相册")], sessions: [member, other], providers: [],
            bots: [bot, alternate], selected: member.id, revision: 1)
        for session in [member, other] {
            for choice in [session.target, bot.target] {
                let reply = ReplyPlan(session: session, selection: choice, auto: true, catalog: catalog)
                XCTAssertEqual(reply.recipient, session.target)
                XCTAssertFalse(reply.auto)
                let request = reply.submission(prompt: "  再核对一次\n")
                XCTAssertEqual(request.pid, session.pid)
                XCTAssertEqual(request.sid, session.id)
                XCTAssertEqual(request.prompt, "再核对一次")
                XCTAssertEqual(request.targets, [reply.recipient])
                XCTAssertEqual(request.auto, reply.auto)
                XCTAssertNil(request.teamPreset)
                XCTAssertEqual(try JSONDecoder().decode(Submission.self, from: JSONEncoder().encode(request)), request)
            }
        }
        var stale = alternate.target
        stale.model = "old"
        let switched = ReplyPlan(session: member, selection: stale, auto: false, catalog: catalog)
        XCTAssertEqual(switched.recipient, alternate.target)
        XCTAssertTrue(switched.submission(prompt: "继续").auto)
        let custom = Target(provider: "codex", model: "manual", effort: "medium", mode: "edit")
        let manual = ReplyPlan(session: member, selection: custom, auto: true, catalog: catalog)
        XCTAssertEqual(manual.recipient, custom)
        XCTAssertTrue(manual.auto)
        XCTAssertEqual(NewTaskDraft(catalog: catalog).submission().targets, [bot.target])
    }

    func testStandaloneBotRepliesStillUseMacSettings() {
        for group in [nil, ""] as [String?] {
            let session = review("one", model: "old", groupID: group)
            let catalog = catalog([session])
            let reply = ReplyPlan(session: session, selection: session.target, auto: true, catalog: catalog)
            XCTAssertEqual(reply.recipient, catalog.bots[0].target)
            XCTAssertFalse(reply.submission(prompt: "继续").auto)
        }
    }

    func testDuplicatePeerNamesUseSessionModelsOrStableNumbers() {
        let first = review("one", model: "alpha")
        let second = review("two", model: "beta")
        let unique = review("three", model: "gamma", botID: "")
        let catalog = catalog([first, second, unique])
        XCTAssertEqual(
            catalog.peerLabels(catalog.sessions),
            ["one": "审查 · alpha", "two": "审查 · beta", "three": "codex"])
        for model in ["alpha", ""] {
            let peer = review("two", model: model)
            let expected = ["one": "审查 1", "two": "审查 2"]
            XCTAssertEqual(catalog.peerLabels([first, peer]), expected)
            XCTAssertEqual(catalog.peerLabels([peer, first]), expected)
        }
    }

    func testMacPresetPreviewSendsOnlyItsReferenceAndPreservesManualChoices() throws {
        let json = """
            {"projects":[{"id":"p","name":"相册"}],"sessions":[],"providers":[],"bots":[],"selected":"","revision":9,
             "teamPresets":[{"id":"summary","name":"联合评审","revision":"r1","flow":"synthesis",
             "summary":"并行后汇总 · 甲、乙 → 丙","members":["甲 · 检查实现","乙 · 复核边界","丙 · 汇总分歧"]}]}
            """
        let catalog = try JSONDecoder().decode(Catalog.self, from: Data(json.utf8))
        let preset = try XCTUnwrap(catalog.teamPresets?.first)
        XCTAssertEqual(preset.members, ["甲 · 检查实现", "乙 · 复核边界", "丙 · 汇总分歧"])
        var draft = NewTaskDraft(catalog: catalog, projectID: "p")
        draft.prompt = "  检查相册\n列出问题  "
        draft.teamPreset = preset
        XCTAssertNil(draft.problem(in: catalog))
        let submission = draft.submission()
        XCTAssertTrue(submission.hasRecipients)
        let data = try JSONEncoder().encode(submission)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(body.keys), ["requestID", "pid", "sid", "prompt", "auto", "targets", "teamPreset"])
        XCTAssertEqual(body["teamPreset"] as? [String: String], ["id": "summary", "revision": "r1"])
        XCTAssertEqual(body["pid"] as? String, "p")
        XCTAssertEqual(body["sid"] as? String, "")
        XCTAssertEqual(body["prompt"] as? String, "检查相册\n列出问题")
        XCTAssertEqual(body["auto"] as? Bool, false)
        XCTAssertEqual((body["targets"] as? [Any])?.count, 0)
        XCTAssertEqual(try JSONDecoder().decode(Submission.self, from: data), submission)

        var original = self.catalog([])
        original.teamPresets = [preset]
        var edited = NewTaskDraft(catalog: original, projectID: "a")
        edited.prompt = draft.prompt
        edited.chooseTargets([Target(provider: "codex", model: "test", mode: "ask"), original.bots[0].target])
        edited.explicitModes.insert(edited.targets[0].id)
        edited.auto = false
        let manual = edited.submission()
        edited.teamPreset = preset
        edited.chooseProject("b", in: original)
        XCTAssertEqual(edited.submission().teamPreset, preset.reference)
        XCTAssertEqual(edited.submission().pid, "b")
        edited.teamPreset = nil
        XCTAssertEqual(edited.prompt, draft.prompt)
        XCTAssertEqual(edited.submission().targets, manual.targets)
        XCTAssertEqual(edited.submission().auto, manual.auto)
        XCTAssertNil(edited.problem(in: original))
    }

    func testOldMacAndChangingPresetNeverSilentlyReplaceTheSelectedTeam() throws {
        let json = #"{"projects":[],"sessions":[],"providers":[],"bots":[],"selected":"","revision":7}"#
        let old = try JSONDecoder().decode(Catalog.self, from: Data(json.utf8))
        XCTAssertNil(old.teamPresets)
        let manual = NewTaskDraft(catalog: catalog([])).submission()
        let data = try JSONEncoder().encode(manual)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(body["teamPreset"])
        XCTAssertEqual(try JSONDecoder().decode(Submission.self, from: data), manual)

        func make(_ revision: String) -> TeamPreset {
            TeamPreset(
                id: "chain", name: "接力", revision: revision, flow: "relay", summary: "甲 → 乙", members: ["甲", "乙"])
        }
        var current = catalog([])
        current.teamPresets = [make("v1")]
        var draft = NewTaskDraft(catalog: current)
        draft.teamPreset = current.teamPresets?.first
        current.teamPresets = [make("v2")]
        XCTAssertNotNil(draft.problem(in: current))
        XCTAssertNotNil(draft.problem(in: old))
        XCTAssertEqual(draft.submission().teamPreset?.revision, "v1")
        draft.teamPreset = current.teamPresets?.first
        XCTAssertNil(draft.problem(in: current))
        XCTAssertEqual(draft.submission().teamPreset?.revision, "v2")
    }

    func testLegacyPendingPresetUsesOnlyTheMatchingRevisionForNavigation() throws {
        let json = """
            {"token":"example","pending":{"requestID":"abc","pid":"p","sid":"","prompt":"测试",
            "targets":[],"auto":false,"teamPreset":{"id":"demo","revision":"r1"}}}
            """
        let record = try JSONDecoder().decode(DeviceRecord.self, from: Data(json.utf8))
        XCTAssertNil(record.pendingTeamFlow)
        let request = try XCTUnwrap(record.pending)
        let receipt = Receipt(sids: ["A", "B"], jids: ["one", "two"])
        var current = catalog([])
        func parallel(_ revision: String) -> TeamPreset {
            TeamPreset(
                id: "demo", name: "并行", revision: revision, flow: "parallel", summary: "甲、乙", members: ["甲", "乙"])
        }
        XCTAssertEqual(receipt.initialSession(for: request), "B")
        current.teamPresets = [parallel("r2")]
        XCTAssertEqual(receipt.initialSession(for: request, catalog: current), "B")
        current.teamPresets = [parallel("r1")]
        XCTAssertEqual(receipt.initialSession(for: request, catalog: current), "A")
    }

    func testReceiptChecksTemplateSizeAndKeepsManualFirstMemberRules() {
        let preset = TeamPreset(
            id: "t", name: "接力", revision: "1", flow: "relay", summary: "甲 → 乙", members: ["甲", "乙"])
        var current = catalog([])
        current.teamPresets = [preset]
        let value = Submission(pid: "a", sid: "", prompt: "测试", auto: false, targets: [], teamPreset: preset.reference)
        let receipt = Receipt(sids: ["A", "B"], jids: ["x", "y"])
        XCTAssertEqual(receipt.initialSession(for: value, catalog: current), "B")
        XCTAssertNil(Receipt(sids: ["A"], jids: ["x"]).initialSession(for: value, catalog: current))
        XCTAssertNil(Receipt(sids: ["A", "A"], jids: ["x", "y"]).initialSession(for: value))
        XCTAssertNil(Receipt(sids: ["A", "B"], jids: ["x"]).initialSession(for: value))
        XCTAssertNil(Receipt(sids: [], jids: []).initialSession(for: value))
        let manual = Submission(
            pid: "a", sid: "", prompt: "测试", auto: true,
            targets: current.providers.map {
                Target(provider: $0.id)
            })
        XCTAssertEqual(receipt.initialSession(for: manual), "A")
        XCTAssertNil(Receipt(sids: ["A"], jids: ["x"]).initialSession(for: manual))
        let reply = Submission(pid: "a", sid: "A", prompt: "续聊", auto: true, targets: [manual.targets[0]])
        XCTAssertNil(Receipt(sids: ["B"], jids: ["y"]).initialSession(for: reply))
    }
}


extension ProtocolTests {
    func testSessionKeepsActiveAttemptEarlierReviewAndTailSeparate() throws {
        let legacy = """
            {"id":"s","pid":"p","title":"示例","updated":1,"provider":"demo","model":"test","effort":"",
             "mode":"ask","auto":false,"botID":"","status":"进行中","running":true,"unread":true,
             "groupID":"g","attentionReason":"待合并","attentionID":"old"}
            """
        let decoder = JSONDecoder()
        let previous = try decoder.decode(Session.self, from: Data(legacy.utf8))
        XCTAssertNil(previous.activeID)
        XCTAssertNil(previous.lastTurnID)
        XCTAssertNil(previous.lastPhase)
        var row = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(legacy.utf8)) as? [String: Any])
        row["activeID"] = "active"
        row["lastTurnID"] = "next"
        row["lastPhase"] = "queued"
        let updated = try decoder.decode(Session.self, from: JSONSerialization.data(withJSONObject: row))
        XCTAssertEqual(updated.attentionID, "old")
        XCTAssertEqual(updated.activeID, "active")
        XCTAssertEqual(updated.lastTurnID, "next")
        XCTAssertEqual(updated.lastPhase, "queued")
        XCTAssertTrue(updated.unread)
    }
}


extension ProtocolTests {
    func testFullHistoryAcceptsLegacyEmptyResponsesAndRejectsConflictingCounts() throws {
        let current = session("A", project: "a", updated: 1)
        let encoded = String(decoding: try JSONEncoder().encode(current), as: UTF8.self)
        func read(_ fields: String) throws -> [Turn] {
            let json = """
                {"status":200,"body":{"session":\(encoded),\(fields)}}
                """
            let update = try LinkClient.decodeReply(SessionUpdate.self, from: Data(json.utf8))
            return try update.resolved(id: "A", known: nil).turns
        }

        XCTAssertEqual(try read(#""turns":[]"#), [])
        XCTAssertEqual(try read(#""turns":[],"turnCount":0"#), [])
        for fields in [
            #""turns":[],"turnCount":2"#, #""turns":[],"turnCount":null"#,
            #""turnCount":0"#, #""turnCount":0,"turns":null"#,
        ] {
            XCTAssertThrowsError(try read(fields)) {
                XCTAssertEqual($0 as? LinkFailure, .invalidReply)
            }
        }
    }
}


extension ProtocolTests {
    func testDiffRepliesKeepTheirOriginalScopeAndExactUTF8Revision() throws {
        let text = "@@ -8,2 +9,2 @@\r\n 一\r\n-旧\r\n+新👩🏽‍💻\r\n"
        let file = "甲/A+B #&%2F.swift"
        let body = [
            "text": text, "pid": "one", "sid": "source", "jid": "j1", "path": file,
            "revision": "bcd688496e3faccf71bf1d25e522acfc59607a8df127eb734c7457a121ac62a2",
        ]
        func resolved(_ fields: [String: String]) throws -> String {
            let bytes = try JSONSerialization.data(withJSONObject: ["status": 200, "body": fields] as [String: Any])
            let patch = try LinkClient.decodeReply(LinkClient.Patch.self, from: bytes)
            return try patch.resolved(id: "j1", file: file, sid: "source", pid: "one")
        }
        XCTAssertEqual(try resolved(["text": text]), text)
        XCTAssertEqual(try resolved(body), text)
        for (key, value) in [
            ("pid", "two"), ("sid", "peer"), ("jid", "j2"), ("path", "乙/A+B #&%2F.swift"),
            ("revision", String(repeating: "1", count: 64)),
            ("text", text.replacingOccurrences(of: "新", with: "另")),
            ("text", text.replacingOccurrences(of: "\r\n", with: "\n")),
        ] {
            var changed = body
            changed[key] = value
            XCTAssertThrowsError(try resolved(changed)) { XCTAssertEqual($0 as? LinkFailure, .invalidReply) }
        }
        let url = try LinkClient.path("/diff", id: "j1", file: file)
        XCTAssertTrue(url.contains("A%2BB%20"))
        XCTAssertFalse(url.contains("+"))
        XCTAssertTrue(url.contains("%252F"))
    }
}
