"""A host suggests the split. The user, on any device, is the one who starts it."""

import json
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_engine import engine, init, result, uid
import test_subagents as base
from test_subagents import ALL, text

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import team_proposal


def propose(members, **fields):
    return "LINY_TEAM " + json.dumps(dict(members=members, **fields), ensure_ascii=False)


TWO = [
    dict(agent="GPT", assignment="整理样例甲的接口", scopes=["甲"]),
    dict(agent="Gemini", assignment="只读：检查样例乙的界面", after=[1]),
]


class Host(base.Runner):
    """The first host answer can carry a suggestion. Later ones are plain summaries."""

    def __init__(self):
        super().__init__()
        self.replies = []

    def poll(self, jid, offset):
        job = self.jobs.get(jid)
        if (
            job and job["tag"] == "host" and self.replies
            and jid not in self.cancelled and not self.frames[jid]
        ):
            self.completed.append("host")
            sid = job["sid"]
            return "ok", offset + 30, [init(sid), result(sid, self.replies.pop(0))]
        return super().poll(jid, offset)


class ProposalTests(unittest.TestCase):
    start = base.DelegationTests.start
    send = base.DelegationTests.send

    def setUp(self):
        self.root = Path(self.enterContext(TemporaryDirectory())).resolve()
        self.project = self.root / "sample"
        self.project.mkdir()
        (self.project / "one.txt").write_text("original\n")
        self.sid = uid()
        self.runner = Host()
        self.enterContext(
            patch.object(engine.localrun, "LocalRunner", return_value=self.runner)
        )
        self.start()

    def ask(self, reply, host="claude", **kw):
        self.runner.replies.append(reply)
        turn = self.send("看看样例怎么改进", host, mode="edit", **kw)
        self.engine.idle()
        self.assertEqual(turn["phase"], "done", turn.get("error"))
        return turn

    def control(self, turn, action, **kwargs):
        ticket = uid()
        self.engine.command(dict(op="teamProposal", jid=turn["jid"], action=action, ticket=ticket, **kwargs))
        receipt = next(
            e for e in reversed(self.engine.history)
            if e.get("kind") == "controlReceipt" and e.get("ticket") == ticket
        )
        return receipt["message"]

    def body(self, turn):
        return "\n".join(b["body"] for b in turn["blocks"] if b["kind"] == "text")

    def test_host_is_told_how_to_suggest_and_members_are_not(self):
        turn = self.ask("先看完了。\n" + propose(TWO, task="改进样例"))
        note = text(self.runner.jobs[turn["jid"]]["message"])
        self.assertIn("LINY_TEAM", note)
        self.assertIn("ChatGPT", note)
        self.assertNotIn("Claude、", note)
        self.assertEqual(self.control(turn, "start"), "")
        self.engine.idle()
        child = next(
            j for j in self.runner.jobs.values() if "你是本轮受邀的子 Agent" in text(j["message"])
        )
        self.assertNotIn("提议分工", text(child["message"]))

    def test_no_hint_without_another_enabled_agent_or_for_a_solo_message(self):
        self.engine.configure_agents(dict(enabled=["claude"], deepseekKey=""))
        turn = self.ask("只有我一个。")
        self.assertNotIn("LINY_TEAM", text(self.runner.jobs[turn["jid"]]["message"]))
        self.engine.configure_agents(dict(enabled=ALL, deepseekKey="offline-fixture"))
        self.sid = uid()
        turn = self.ask("只发给主持人。", solo=True)
        self.assertNotIn("LINY_TEAM", text(self.runner.jobs[turn["jid"]]["message"]))

    def test_suggestion_becomes_a_card_and_readable_text(self):
        turn = self.ask("先看完了。\n\n" + propose(TWO, task="改进样例", host="合并后跑检查"))
        card = turn["teamProposal"]
        self.assertEqual(card["state"], "open")
        self.assertEqual([m["provider"] for m in card["members"]], ["codex", "agy"])
        self.assertEqual(card["members"][0]["writeScopes"], ["甲"])
        self.assertEqual(card["members"][1]["dependencies"], [card["members"][0]["memberID"]])
        shown = self.body(turn)
        self.assertNotIn("LINY_TEAM", shown)
        self.assertIn("建议分工：改进样例", shown)
        self.assertIn("1. ChatGPT：整理样例甲的接口（范围 甲）", shown)
        self.assertIn("（接在第 1 位之后）", shown)
        self.assertIn("Claude（主持）：合并后跑检查", shown)
        self.assertNotIn("questions", turn)
        public = next(
            e["turn"] for e in reversed(self.engine.history)
            if e.get("kind") == "turn" and e["turn"]["jid"] == turn["jid"]
        )
        self.assertEqual(public["teamProposal"]["id"], card["id"])
        self.assertFalse(any(key.startswith("_") for key in public))

    def test_start_runs_the_suggested_members_once_and_the_host_sums_up(self):
        turn = self.ask(
            "先看完了。\n" + propose(TWO, task="改进样例", host="合并后跑检查"),
            agentPresets=[dict(provider="codex", codexFast=False)],
        )
        self.assertEqual(self.control(turn, "start"), "")
        self.assertEqual(self.control(turn, "start"), "")
        self.engine.idle()
        card = turn["teamProposal"]
        self.assertEqual(card["state"], "started")
        rounds = [t for t in self.engine.turns.values() if t.get("proposalFrom") == turn["jid"]]
        self.assertEqual([t["jid"] for t in rounds], [card["startedJID"]])
        follow = rounds[0]
        self.assertEqual(follow["phase"], "done", follow.get("error"))
        self.assertEqual((follow["sid"], follow["provider"], follow["mode"]), (turn["sid"], "claude", "edit"))
        cards = [b for b in follow["blocks"] if b["kind"] == "subagent"]
        self.assertEqual([b["provider"] for b in cards], ["codex", "agy"])
        self.assertIs(self.runner.jobs[cards[0]["id"]]["options"]["codexFast"], False)
        self.assertNotIn("codexFast", self.runner.jobs[cards[1]["id"]]["options"])
        self.assertEqual([b["body"] for b in cards], [m["assignment"] for m in TWO])
        self.assertTrue(all(b["state"] == "ok" for b in cards))
        self.assertIn("共同目标\n改进样例", follow["prompt"])
        self.assertIn("你自己承担的部分\n合并后跑检查", follow["prompt"])
        self.assertNotIn("planner", self.runner.completed)
        self.assertEqual(self.runner.completed[-1], "host")
        self.assertIn("codex 的独立结论", text(self.runner.jobs[follow["jid"]]["message"]))

    def test_phone_adjusts_scopes_and_order_without_changing_assignments(self):
        turn = self.ask("先看完了。\n" + propose(TWO))
        rows = turn["teamProposal"]["members"]
        plan = [dict(writeScopes=["./src/"], dependencies=[1]), dict(writeScopes=["src/file"], dependencies=[0])]
        self.assertTrue(self.control(turn, "start", scopePlan=plan))
        self.assertEqual(turn["teamProposal"]["state"], "open")
        plan[0]["dependencies"] = []
        self.assertEqual(self.control(turn, "start", scopePlan=plan), "")
        self.engine.idle()
        changed = turn["teamProposal"]["members"]
        self.assertEqual([m["memberID"] for m in changed], [m["memberID"] for m in rows])
        self.assertEqual(changed[0]["writeScopes"], ["src"])
        self.assertEqual(changed[1]["dependencies"], [rows[0]["memberID"]])
        follow = self.engine.turns[turn["teamProposal"]["startedJID"]]
        cards = [b for b in follow["blocks"] if b["kind"] == "subagent"]
        self.assertEqual([b["body"] for b in cards], [m["assignment"] for m in TWO])
        self.assertEqual(cards[1]["dependencies"], [rows[0]["memberID"]])

    def test_confirmed_proposal_reuses_frozen_citations_for_host_and_member(self):
        source = self.ask("只在原快照里的结论")
        self.sid = uid()
        ref = dict(sid=source["sid"], jid=source["jid"], kind="reply", title="同名项目")
        turn = self.ask(propose(TWO[:1]), sessionRefs=[ref])
        source["blocks"].clear()
        self.assertEqual(self.control(turn, "start"), "")
        self.engine.idle()
        follow = self.engine.turns[turn["teamProposal"]["startedJID"]]
        self.assertEqual(follow["sessionRefs"], turn["sessionRefs"])
        card = next(b for b in follow["blocks"] if b["kind"] == "subagent")
        for key in (follow["jid"], card["id"]):
            sent = text(self.runner.jobs[key]["message"])
            self.assertIn("只在原快照里的结论", sent)
            self.assertIn(source["jid"], sent)

    def test_adjusted_proposal_does_not_reintroduce_removed_citations(self):
        source = self.ask("只在原快照里的结论")
        self.sid = uid()
        ref = dict(sid=source["sid"], jid=source["jid"], kind="reply", title="同名项目")
        turn = self.ask(propose(TWO[:1]), sessionRefs=[ref])
        follow = self.send("更改分工并移除引用", "claude", members=["codex"], proposalSource=turn["jid"])
        self.engine.idle()
        self.assertEqual(follow["phase"], "done", follow.get("error"))
        self.assertFalse(follow.get("sessionRefs"))
        self.assertNotIn("只在原快照里的结论", text(self.runner.jobs[follow["jid"]]["message"]))

    def drafted(self, **kw):
        docs = ["docs/样例-PRD.md", "docs/样例-TODO.md"]
        self.runner.answers = {"host": {docs[0]: "目标".encode(), docs[1]: b"- [ ] one"}}
        line = "LINY_TEAM " + json.dumps(dict(task="改进样例", docs=docs, host="整合"), ensure_ascii=False)
        turn = self.ask("文档写好了。\n" + line, **kw)
        self.runner.answers = {}
        return turn, docs

    def test_requirement_becomes_documents_then_a_task_pool(self):
        turn, docs = self.drafted()
        self.assertIn("PRD 的相对路径", text(self.runner.jobs[turn["jid"]]["message"]))
        card = turn["teamProposal"]
        self.assertEqual((card["docs"], card["state"]), (docs, "open"))
        self.assertNotIn("claude", {m["provider"] for m in card["members"]})
        self.assertNotIn("LINY_TEAM", self.body(turn))
        # The user can still edit the documents before starting.
        (self.project / docs[1]).write_text("- [ ] 改过的任务")
        self.runner.plan = json.dumps([dict(id="T1", assignment="修改甲"), dict(id="T2", assignment="修改乙")])
        self.assertEqual(self.control(turn, "start"), "")
        self.engine.idle()
        row = self.engine.turns[card["startedJID"]]
        self.assertEqual(row["phase"], "done", row["error"])
        self.assertTrue(row["swarm"])
        self.assertEqual([b["body"] for b in row["blocks"] if b["kind"] == "subagent"], ["修改甲", "修改乙"])
        planner = self.runner.jobs[row["_planner"]["jid"]]
        self.assertEqual(planner["files"][docs[1]], "- [ ] 改过的任务".encode())
        self.assertIn(docs[0], text(planner["message"]))

    def test_unmerged_documents_keep_the_card_open(self):
        turn, docs = self.drafted(auto=False)
        self.assertIn("请先合并", self.control(turn, "start"))
        self.assertEqual(turn["teamProposal"]["state"], "open")
        self.engine.command(dict(op="apply", jid=turn["jid"]))
        self.engine.idle()
        self.assertEqual(self.control(turn, "start"), "")
        self.engine.idle()

    def test_copied_document_template_or_outside_path_is_ignored(self):
        for docs in (["PRD 的相对路径", "TODO 的相对路径"], ["../PRD.md"], [], ["/tmp/PRD.md"]):
            self.sid = uid()
            turn = self.ask("完成。\nLINY_TEAM " + json.dumps(dict(task="t", docs=docs)))
            self.assertNotIn("teamProposal", turn)

    def test_dismiss_and_reopen(self):
        turn = self.ask("先看完了。\n" + propose(TWO))
        self.assertEqual(self.control(turn, "dismiss"), "")
        self.assertEqual(turn["teamProposal"]["state"], "dismissed")
        self.assertIn("已处理", self.control(turn, "start"))
        self.assertEqual(self.control(turn, "reopen"), "")
        self.assertEqual(self.control(turn, "start"), "")
        self.engine.idle()
        self.assertEqual(turn["teamProposal"]["state"], "started")
        self.assertIn("已处理", self.control(turn, "dismiss"))

    def test_retry_after_card_save_failure_survives_restart(self):
        turn = self.ask(propose(TWO))
        for action, before, after in [("dismiss", "open", "dismissed"), ("reopen", "dismissed", "open")]:
            with self.subTest(action=action):
                with patch.object(self.engine, "save", side_effect=OSError("保存失败")):
                    self.assertIn("保存失败", self.control(turn, action))
                self.assertEqual(turn["teamProposal"]["state"], before)
                self.assertEqual(self.control(turn, action), "")
                self.engine.stop()
                self.start()
                self.engine.restore()
                self.engine.idle()
                turn = self.engine.turns[turn["jid"]]
                self.assertEqual(turn["teamProposal"]["state"], after)

    def test_a_stopped_member_keeps_the_card_open_with_a_reason(self):
        turn = self.ask("先看完了。\n" + propose(TWO))
        self.engine.configure_agents(dict(enabled=["claude", "codex"], deepseekKey=""))
        message = self.control(turn, "start")
        self.assertIn("Gemini 已停用", message)
        self.assertIn("调整", message)
        self.assertEqual(turn["teamProposal"]["state"], "open")
        self.assertNotIn("startedJID", turn["teamProposal"])
        self.assertFalse([t for t in self.engine.turns.values() if t.get("proposalFrom")])

    def test_adjusted_round_from_the_composer_closes_the_card(self):
        turn = self.ask("先看完了。\n" + propose(TWO))
        follow = self.send(
            "按调整后的分工来", "claude", members=[dict(provider="codex", assignment="只读：看样例甲")],
            mode="edit", proposalSource=turn["jid"],
        )
        self.engine.idle()
        self.assertEqual(turn["teamProposal"]["state"], "started")
        self.assertEqual(turn["teamProposal"]["startedJID"], follow["jid"])
        self.assertEqual(self.control(turn, "start"), "")
        self.assertIn("已处理", self.control(turn, "dismiss"))
        self.engine.idle()
        self.assertEqual(len([t for t in self.engine.turns.values() if t.get("proposalFrom")]), 1)

    def test_opted_in_sender_gets_one_automatic_round_only(self):
        self.runner.replies.append("第一轮汇总。\n" + propose(TWO[:1], task="再来一轮"))
        turn = self.ask("先看完了。\n" + propose(TWO, task="改进样例"), autoTeam=True)
        self.engine.idle()
        card = turn["teamProposal"]
        self.assertEqual(card["state"], "started")
        follow = self.engine.turns[card["startedJID"]]
        self.assertEqual(follow["phase"], "done", follow.get("error"))
        # The summary suggested another round. That one waits for the user.
        self.assertEqual(follow["teamProposal"]["state"], "open")
        self.assertEqual(
            len([t for t in self.engine.turns.values() if t.get("proposalFrom")]), 1
        )

    def test_a_pending_question_holds_the_automatic_round(self):
        ask = 'LINY_QUESTION {"question":"先做甲还是乙","options":["甲","乙"]}'
        turn = self.ask("先看完了。\n" + propose(TWO) + "\n" + ask, autoTeam=True)
        self.assertEqual(turn["teamProposal"]["state"], "open")
        self.assertEqual(turn["questions"][0]["question"], "先做甲还是乙")
        self.assertNotIn("LINY_TEAM", self.body(turn))

    def test_restart_after_the_decision_was_saved_queues_the_same_round(self):
        turn = self.ask("先看完了。\n" + propose(TWO))
        jid = uid()
        turn["teamProposal"].update(state="started", startedJID=jid)
        turn["_proposalPending"] = True
        self.engine.save(turn)
        self.engine.stop()
        self.start()
        self.engine.restore()
        self.engine.idle()
        again = self.engine.turns[turn["jid"]]
        self.assertNotIn("_proposalPending", again)
        self.assertEqual(self.engine.turns[jid]["proposalFrom"], turn["jid"])
        self.assertEqual(self.engine.turns[jid]["phase"], "done")

    def adjusted(self, turn, **fields):
        return dict(
            jid=uid(), sid=turn["sid"], project=turn["project"], provider="claude",
            prompt="按新分工执行", members=[dict(provider="codex", assignment="只读：看样例")],
            proposalSource=turn["jid"],
        ) | fields

    def test_stale_adjustments_do_not_reopen_or_duplicate_a_decision(self):
        turn = self.ask(propose(TWO))
        stale = self.adjusted(turn)
        for fields in (dict(sid=uid()), dict(proposalSource=uid()), dict(members=[])):
            with self.assertRaises(ValueError):
                self.engine.enqueue(stale | fields)
        self.assertEqual(self.control(turn, "dismiss"), "")
        with self.assertRaisesRegex(ValueError, "已处理"):
            self.engine.enqueue(stale)
        self.assertEqual(self.control(turn, "reopen"), "")
        self.assertEqual(self.control(turn, "start"), "")
        with self.assertRaisesRegex(ValueError, "已开始"):
            self.engine.enqueue(stale)
        self.engine.idle()
        self.assertNotIn(stale["jid"], self.engine.turns)
        self.assertEqual(sum(t.get("proposalFrom") == turn["jid"] for t in self.engine.turns.values()), 1)

    def test_adjusted_roster_is_checked_at_send_and_can_replace_stopped_members(self):
        turn = self.ask(propose(TWO))
        self.engine.configure_agents(dict(enabled=["claude", "codex"], deepseekKey=""))
        with self.assertRaisesRegex(ValueError, "Gemini 已停用"):
            self.engine.enqueue(self.adjusted(turn, members=[dict(provider="agy")]))
        self.assertEqual(turn["teamProposal"]["state"], "open")
        msg = self.adjusted(turn)
        self.engine.enqueue(msg)
        self.engine.enqueue(msg)
        self.engine.idle()
        self.assertEqual(turn["teamProposal"]["startedJID"], msg["jid"])

    def test_adjustment_is_queued_even_if_the_source_cannot_be_saved(self):
        turn = self.ask(propose(TWO))
        msg = self.adjusted(turn)
        save = self.engine.save

        def fail_source(row, *args, **kw):
            if row is turn:
                raise OSError("模拟卡片写入失败")
            return save(row, *args, **kw)

        with patch.object(self.engine, "save", fail_source):
            self.engine.enqueue(msg)
            self.engine.enqueue(msg)
            self.engine.idle(allow_problem=True)
        self.assertEqual(self.engine.turns[msg["jid"]]["phase"], "done")
        self.assertEqual(turn["teamProposal"]["state"], "started")
        self.engine.stop()
        self.start()
        self.engine.restore()
        self.engine.idle()
        again = self.engine.turns[turn["jid"]]
        self.assertEqual(again["teamProposal"]["startedJID"], msg["jid"])
        self.assertEqual(self.control(again, "start"), "")
        self.assertEqual(sum(t.get("proposalFrom") == turn["jid"] for t in self.engine.turns.values()), 1)

    def test_crash_after_adjusted_turn_saved_reconciles_before_restart_dispatch(self):
        turn = self.ask(propose(TWO))
        msg = self.adjusted(turn)
        follow = engine.new_turn(msg, self.engine.root)
        self.engine.stage(follow).mkdir()
        self.engine.save(follow, False)
        self.engine.stop()
        self.start()
        self.engine.restore()
        self.engine.idle()
        again = self.engine.turns[turn["jid"]]
        self.assertEqual(again["teamProposal"]["startedJID"], msg["jid"])
        self.assertEqual(self.engine.turns[msg["jid"]]["phase"], "done")
        self.assertEqual(self.control(again, "start"), "")
        self.assertEqual(len(self.engine.turns), 2)

    def test_failed_recovery_cleanup_never_reopens_a_queued_round(self):
        turn = self.ask(propose(TWO))
        jid = uid()
        turn["teamProposal"].update(state="started", startedJID=jid)
        turn["_proposalPending"] = True
        self.engine.save(turn)
        self.engine.stop()
        self.start()
        save = self.engine.save
        failed = []

        def fail_once(row, *args, **kw):
            if row["jid"] == turn["jid"] and jid in self.engine.turns and not failed:
                failed.append(True)
                raise OSError("模拟清理失败")
            return save(row, *args, **kw)

        with patch.object(self.engine, "save", fail_once):
            self.engine.restore()
            self.engine.idle(allow_problem=True)
        self.assertTrue(failed)
        again = self.engine.turns[turn["jid"]]
        self.assertEqual(again["teamProposal"]["state"], "started")
        self.assertEqual(again["teamProposal"]["startedJID"], jid)
        self.assertEqual(self.control(again, "start"), "")
        self.assertEqual(len(self.engine.turns), 2)
        self.assertFalse(any("重新点" in e.get("message", "") for e in self.engine.history))

    def test_only_an_interrupted_autostart_resumes_not_old_open_cards(self):
        old = self.ask(propose(TWO))
        old["_autoTeam"] = True  # A historical open card has no recorded intent.
        self.engine.save(old)
        with patch.object(team_proposal, "autostart"):
            turn = self.ask(propose(TWO), autoTeam=True)
        self.engine.stop()
        self.start()
        self.engine.restore()
        self.engine.idle()
        self.assertEqual(self.engine.turns[old["jid"]]["teamProposal"]["state"], "open")
        again = self.engine.turns[turn["jid"]]
        self.assertEqual(again["teamProposal"]["state"], "started")
        self.assertEqual(self.engine.turns[again["teamProposal"]["startedJID"]]["phase"], "done")
        self.assertEqual(len(self.engine.turns), 3)

    def test_questions_before_and_after_team_are_all_preserved(self):
        q1 = 'LINY_QUESTION {"question":"先检查哪项？","options":["甲","乙"]}'
        q2 = 'LINY_QUESTION {"question":"请指定目录。"}'
        for lines in ([q1, propose(TWO)], [q1, propose(TWO), q2], [propose(TWO), q1, q2]):
            with self.subTest(lines=lines):
                turn = self.ask("\r\n".join(lines), autoTeam=True)
                self.assertEqual(turn["teamProposal"]["state"], "open")
                self.assertEqual([q["question"] for q in turn["questions"]], ["先检查哪项？", "请指定目录。"][:len(lines)-1])
                self.assertEqual(turn["questions"][0]["options"], ["甲", "乙"])
                self.assertNotIn("LINY_", self.body(turn))
                self.assertTrue(turn["_explicitQuestion"])

    def test_trailer_spans_visible_blocks_and_preserves_locations(self):
        question = 'LINY_QUESTION {"question":"先检查哪项？"}'
        row = propose(TWO)
        template = team_proposal.guidance(self.engine, dict(provider="claude")).splitlines()[1]
        for parts in (["示例：", row], ["~~~json", row], ["```", question, row],
                      [row, "LINY_QUESTION {broken"], [template], [row, row]):
            with self.subTest(parts=parts):
                t = dict(jid=uid(), provider="claude", blocks=[dict(kind="text", body=p) for p in parts])
                team_proposal.capture(self.engine, t)
                self.assertNotIn("teamProposal", t)
                self.assertEqual([b["body"] for b in t["blocks"]], parts)
        blocks = [dict(kind="text", body="回复\n" + question), dict(kind="tool", body="示例："),
                  dict(kind="text", body=row), dict(kind="text", body="隐藏内容", hidden=True),
                  dict(kind="text", body="\n")]
        t = dict(jid=uid(), provider="claude", blocks=blocks)
        team_proposal.capture(self.engine, t)
        engine.answer_queue.capture(t)
        self.assertEqual(blocks[0]["body"], "回复\n先检查哪项？")
        self.assertIn("建议分工", blocks[2]["body"])
        self.assertEqual(t["questions"][0]["question"], "先检查哪项？")
        self.assertEqual(blocks[3]["body"], "隐藏内容")

    def test_illegal_scope_characters_cannot_poison_turn_storage(self):
        for invalid in ("bad\ud800", "bad\nname", "bad\x7f", "bad\x01"):
            with self.assertRaises(ValueError):
                team_proposal.crew.fields(dict(writeScopes=[invalid]))
            payload = json.dumps(dict(members=[dict(agent="GPT", assignment="看样例", scopes=[invalid, "ok"])]))
            card = team_proposal._normalize(payload, "claude")
            self.assertEqual(card["members"][0]["writeScopes"], ["ok"])
            json.dumps(card, ensure_ascii=False).encode()

    def test_text_that_only_mentions_the_marker_is_left_alone(self):
        samples = [
            "格式如下：\n" + propose(TWO),
            "```\n" + propose(TWO) + "\n```",
            propose(TWO) + "\n以上是我的建议。",
            "LINY_TEAM 不是 JSON",
            propose([dict(agent="不存在的模型", assignment="随便")]),
            propose([dict(agent="GPT", assignment="…")]),
        ]
        for sample in samples:
            with self.subTest(sample=sample[:24]):
                self.sid = uid()
                turn = self.ask(sample)
                self.assertNotIn("teamProposal", turn)

    def test_rows_are_cleaned_one_by_one(self):
        rows = [
            dict(agent="claude", assignment="主持人不邀请自己"),
            dict(agent="deep seek", assignment="  看\n手机端  ", scopes=["../外面", "/绝对", "Mobile", "Mobile"], after=[2, 3, 4, 99, True]),
            dict(agent="GPT", assignment=""),
            "不是对象",
            *[dict(agent="Grok", assignment=f"第 {n} 项") for n in range(8)],
        ]
        turn = self.ask(propose(rows))
        card = turn["teamProposal"]
        self.assertEqual(card["host"], "主持人不邀请自己")
        self.assertEqual(len(card["members"]), 9)
        first = card["members"][0]
        self.assertEqual((first["provider"], first["assignment"]), ("deepseek", "看 手机端"))
        self.assertEqual(first["writeScopes"], ["Mobile"])
        self.assertEqual(first["dependencies"], [])
        self.assertEqual(len({m["memberID"] for m in card["members"]}), 9)

    def test_large_roster_keeps_the_last_reviewer_and_all_prerequisites(self):
        rows = [
            dict(agent="Gemini", assignment=f"只读：核对样例 {i}", scopes=[f"src/{i}"])
            for i in range(1, 128)
        ]
        scopes = [f"notes/{i}.md" for i in range(20)]
        rows.append(dict(agent="Claude", assignment="只读：复核全部结果，给出下一轮方向",
                         after=list(range(1, 128)), scopes=scopes))
        turn = self.ask(propose(rows), host="codex")
        members = turn["teamProposal"]["members"]
        self.assertEqual(len(members), 128)
        self.assertEqual(len({m["memberID"] for m in members}), 128)
        self.assertEqual(members[-1]["writeScopes"], scopes)
        self.assertEqual(members[-1]["dependencies"], [m["memberID"] for m in members[:-1]])
        self.assertIn("128. Claude", self.body(turn))
        self.assertEqual(self.control(turn, "start"), "")
        self.engine.idle()
        follow = self.engine.turns[turn["teamProposal"]["startedJID"]]
        self.assertEqual(follow["phase"], "done", follow.get("error"))
        cards = [b for b in follow["blocks"] if b["kind"] == "subagent"]
        self.assertEqual([b["memberID"] for b in cards], [m["memberID"] for m in members])
        self.assertTrue(all(b["state"] == "ok" for b in cards))
        self.assertEqual(self.runner.completed, ["host"] + ["agy"] * 127 + ["claude", "host"])
        review = self.runner.jobs[cards[-1]["id"]]
        self.assertEqual(review["options"]["mode"], "ask")
        self.assertEqual(text(review["message"]).count("agy 的独立结论"), 127)
        self.assertIn("claude 的独立结论", text(self.runner.jobs[follow["jid"]]["message"]))

    def test_cycle_keeps_incoming_and_downstream_dependencies_after_restart(self):
        rows = [
            dict(agent="GPT", assignment="输出汇总", after=[2]),
            dict(agent="Gemini", assignment="复核", after=[3, 4]),
            dict(agent="GPT", assignment="甲", after=[4, 5]),
            dict(agent="Gemini", assignment="乙", after=[3]),
            dict(agent="GPT", assignment="准备样例"),
        ]
        turn = self.ask(propose(rows))
        self.engine.stop()
        self.start()
        self.engine.restore()
        self.engine.idle()
        members = self.engine.turns[turn["jid"]]["teamProposal"]["members"]
        ids = [m["memberID"] for m in members]
        self.assertEqual([m["dependencies"] for m in members], [[ids[1]], [ids[2], ids[3]], [ids[4]], [], []])
        paths = team_proposal.crew.ancestors(members)
        self.assertCountEqual(paths[ids[0]], ids[1:])

    def test_circular_order_falls_back_to_parallel(self):
        rows = [
            dict(agent="GPT", assignment="甲", after=[2]),
            dict(agent="Gemini", assignment="乙", after=[1]),
        ]
        turn = self.ask(propose(rows))
        self.assertEqual([m["dependencies"] for m in turn["teamProposal"]["members"]], [[], []])
        self.assertEqual(self.control(turn, "start"), "")
        self.engine.idle()
        follow = self.engine.turns[turn["teamProposal"]["startedJID"]]
        self.assertEqual(follow["phase"], "done", follow.get("error"))

    def test_member_and_group_turns_never_carry_a_card(self):
        self.runner.answers = {}
        turn = self.send("让 GPT 看看样例", "claude", mode="edit")
        self.engine.idle()
        self.assertNotIn("teamProposal", turn)
        self.assertEqual(self.control(turn, "start"), "这份分工建议已不存在，请刷新。")


class StructuredProposalTests(unittest.TestCase):
    start = base.DelegationTests.start
    send = base.DelegationTests.send
    control = ProposalTests.control
    body = ProposalTests.body

    def setUp(self):
        self.root = Path(self.enterContext(TemporaryDirectory())).resolve()
        self.project = self.root / "sample"
        self.project.mkdir()
        (self.project / "one.txt").write_text("original\n")
        self.sid = uid()
        self.runner = Host()
        self.enterContext(
            patch.object(engine.localrun, "LocalRunner", return_value=self.runner)
        )
        self.start()

    def make_active_turn(self, host="claude", mode="edit", *, auto=True, auto_team=False, **extra):
        msg = dict(
            jid=uid(),
            sid=self.sid,
            project=str(self.project),
            provider=host,
            prompt="按需求制定协作方案",
            mode=mode,
            auto=auto,
            agentPresets=self.engine.agent_presets if hasattr(self.engine, "agent_presets") else [],
            modelCatalog={},
            **({"autoTeam": True} if auto_team else {}),
        )
        turn = engine.new_turn(msg, self.engine.root)
        self.engine.bind_sources(turn)
        turn["phase"] = "run"
        turn["_orchestrationVersion"] = 1
        turn["_attemptID"] = "attempt-1"
        turn.update(extra)
        self.engine.stage(turn).mkdir(parents=True, exist_ok=True)
        self.engine.turns[turn["jid"]] = turn
        self.engine.save(turn)
        return turn

    def binding(self, turn, *, call_id="call-1", role="host", attempt_id="attempt-1", **extra):
        data = {
            "project_id": turn["project"],
            "session_id": turn["sid"],
            "task_id": turn["jid"],
            "attempt_id": attempt_id,
            "call_id": call_id,
            "role": role,
        }
        data.update(extra)
        return data

    def test_members_payload_validates_does_not_dispatch_and_reuses_lifecycle(self):
        turn = self.make_active_turn(host="claude")
        handler = team_proposal.bind(self.engine)
        args = {
            "task": "改进接口与界面",
            "host": "整合改动并运行全量检查",
            "members": [
                {"id": "api", "agent": "GPT", "assignment": "整理接口契约", "scopes": ["./Backend/api.py"]},
                {
                    "id": "ui",
                    "agent": "Gemini",
                    "assignment": "只读：核对界面展示",
                    "after": ["api"],
                    "read_only": True,
                },
                {"agent": "DeepSeek", "assignment": "补齐回归测试", "scopes": ["Tests/test_api.py"], "after": [1]},
            ],
        }
        receipt = handler("propose_team", args, self.binding(turn))
        self.assertEqual(receipt["status"], "ok")
        self.assertEqual(receipt["call_id"], "call-1")
        self.assertIsNone(receipt["error"])
        res = receipt["result"]
        self.assertEqual(res["kind"], "members")
        self.assertEqual(res["state"], "open")
        self.assertEqual(res["member_count"], 3)
        self.assertEqual([m["provider"] for m in res["members"]], ["codex", "agy", "deepseek"])
        self.assertEqual(res["members"][0]["writeScopes"], ["Backend/api.py"])
        self.assertEqual(res["members"][1]["dependencies"], [res["members"][0]["memberID"]])
        self.assertTrue(res["members"][1]["readOnly"])
        self.assertEqual(res["members"][2]["dependencies"], [res["members"][0]["memberID"]])

        # Proposal creation alone never dispatches any worker or follow-up turn.
        self.assertEqual(turn["teamProposal"]["state"], "open")
        self.assertNotIn("startedJID", turn["teamProposal"])
        self.assertEqual([t for t in self.engine.turns.values() if t.get("proposalFrom")], [])

        # Complete the turn and verify dismiss -> reopen -> adjust -> start -> duplicate start.
        self.engine.complete(turn)
        self.assertEqual(turn["phase"], "done")
        self.assertEqual(self.control(turn, "dismiss"), "")
        self.assertEqual(turn["teamProposal"]["state"], "dismissed")
        self.assertEqual(self.control(turn, "reopen"), "")
        self.assertEqual(turn["teamProposal"]["state"], "open")

        plan = [
            dict(writeScopes=["Backend/api.py"], dependencies=[]),
            dict(writeScopes=[], dependencies=[0]),
            dict(writeScopes=["Tests/test_api.py"], dependencies=[0, 1]),
        ]
        self.assertEqual(self.control(turn, "start", scopePlan=plan), "")
        self.assertEqual(self.control(turn, "start", scopePlan=plan), "")
        self.engine.idle()
        rounds = [t for t in self.engine.turns.values() if t.get("proposalFrom") == turn["jid"]]
        self.assertEqual(len(rounds), 1)
        follow = rounds[0]
        self.assertEqual(follow["phase"], "done", follow.get("error"))
        self.assertEqual(turn["teamProposal"]["state"], "started")
        self.assertEqual(turn["teamProposal"]["startedJID"], follow["jid"])
        cards = [b for b in follow["blocks"] if b["kind"] == "subagent"]
        self.assertEqual([b["provider"] for b in cards], ["codex", "agy", "deepseek"])
        self.assertEqual(cards[2]["dependencies"], [res["members"][0]["memberID"], res["members"][1]["memberID"]])

    def test_docs_payload_creates_pool_and_starts_after_completion(self):
        docs_dir = self.project / "docs"
        docs_dir.mkdir()
        (docs_dir / "Sample-PRD.md").write_text("# PRD\n目标\n")
        (docs_dir / "Sample-TODO.md").write_text("- [ ] T1\n- [ ] T2\n")
        turn = self.make_active_turn(host="claude")
        args = {
            "task": "按文档并行开发",
            "host": "负责集成与最终验收",
            "docs": ["./docs/Sample-PRD.md", "docs/Sample-TODO.md"],
        }
        receipt = team_proposal.handle(
            "propose_team", args, self.binding(turn, call_id="docs-1", engine=self.engine)
        )
        self.assertEqual(receipt["status"], "ok")
        self.assertIsNone(receipt["error"])
        self.assertEqual(receipt["result"]["kind"], "docs")
        self.assertEqual(receipt["result"]["docs"], ["docs/Sample-PRD.md", "docs/Sample-TODO.md"])
        self.assertTrue(receipt["result"]["docs_merged"])
        self.assertEqual(receipt["result"]["unmerged_docs"], [])
        self.assertEqual(turn["teamProposal"]["state"], "open")
        self.assertEqual([t for t in self.engine.turns.values() if t.get("proposalFrom")], [])

        self.engine.complete(turn)
        self.runner.plan = json.dumps([dict(id="T1", assignment="任务甲"), dict(id="T2", assignment="任务乙")])
        self.assertEqual(self.control(turn, "start"), "")
        self.assertEqual(self.control(turn, "start"), "")
        self.engine.idle()
        rounds = [t for t in self.engine.turns.values() if t.get("proposalFrom") == turn["jid"]]
        self.assertEqual(len(rounds), 1)
        row = rounds[0]
        self.assertEqual(row["phase"], "done", row.get("error"))
        self.assertTrue(row["swarm"])
        self.assertEqual([b["body"] for b in row["blocks"] if b["kind"] == "subagent"], ["任务甲", "任务乙"])

    def test_mutually_exclusive_and_malformed_args_are_rejected(self):
        (self.project / "docs").mkdir()
        (self.project / "docs" / "PRD.md").write_text("ok")
        turn = self.make_active_turn()
        handler = team_proposal.bind(self.engine)
        cases = [
            (
                "both_members_and_docs",
                dict(task="冲突", members=[dict(agent="GPT", assignment="做甲")], docs=["docs/PRD.md"]),
                "mutually_exclusive",
            ),
            ("neither_members_nor_docs", dict(task="缺少载荷", host="主持"), "invalid_args"),
            ("missing_task", dict(members=[dict(agent="GPT", assignment="做甲")]), "invalid_args"),
            ("unknown_top_field", dict(task="t", extra=1, members=[dict(agent="GPT", assignment="做甲")]), "invalid_args"),
            ("unknown_member_field", dict(task="t", members=[dict(agent="GPT", assignment="做甲", bad=1)]), "invalid_args"),
            ("host_invites_self", dict(task="t", members=[dict(agent="claude", assignment="自己干")]), "invalid_member"),
            ("unknown_agent", dict(task="t", members=[dict(agent="不存在", assignment="做甲")]), "unknown_member"),
            ("placeholder_assignment", dict(task="t", members=[dict(agent="GPT", assignment="…")]), "invalid_args"),
            ("bad_read_only", dict(task="t", members=[dict(agent="GPT", assignment="做甲", read_only="yes")]), "invalid_args"),
        ]
        for label, payload, expected_code in cases:
            with self.subTest(label=label):
                res = handler("propose_team", payload, self.binding(turn, call_id=f"c-{label}"))
                self.assertEqual(res["status"], "error")
                self.assertEqual(res["error"]["code"], expected_code)
                self.assertNotIn("teamProposal", turn)

        # Unsupported action and unauthorized roles.
        bad_action = handler("submit_plan", dict(task="t"), self.binding(turn, call_id="c-act"))
        self.assertEqual((bad_action["status"], bad_action["error"]["code"]), ("error", "unsupported_action"))
        for role in ("member", "worker", "planner", "summarizer"):
            res = handler(
                "propose_team",
                dict(task="t", members=[dict(agent="GPT", assignment="做甲")]),
                self.binding(turn, call_id=f"c-{role}", role=role),
            )
            self.assertEqual((res["status"], res["error"]["code"]), ("error", "unauthorized_role"))

        # Ask mode forbids docs task pool.
        ask_turn = self.make_active_turn(mode="ask")
        ask_res = handler("propose_team", dict(task="t", docs=["docs/PRD.md"]), self.binding(ask_turn, call_id="c-ask"))
        self.assertEqual((ask_res["status"], ask_res["error"]["code"]), ("error", "invalid_mode"))

    def test_disabled_member_rejected_at_proposal_and_at_start(self):
        self.engine.configure_agents(dict(enabled=["claude", "codex"], deepseekKey=""))
        turn = self.make_active_turn(host="claude")
        handler = team_proposal.bind(self.engine)
        blocked = handler(
            "propose_team",
            dict(task="测试停用", members=[dict(agent="Gemini", assignment="只读：核对")]),
            self.binding(turn, call_id="c-disabled"),
        )
        self.assertEqual(blocked["status"], "error")
        self.assertEqual(blocked["error"]["code"], "disabled_member")
        self.assertIn("Gemini 已停用", blocked["error"]["message"])
        self.assertNotIn("teamProposal", turn)

        # Enabled at proposal time, then disabled before start -> start refuses and keeps card open.
        self.engine.configure_agents(dict(enabled=ALL, deepseekKey="offline-fixture"))
        ok = handler(
            "propose_team",
            dict(task="测试启动前停用", members=[dict(agent="Gemini", assignment="只读：核对")]),
            self.binding(turn, call_id="c-ok"),
        )
        self.assertEqual(ok["status"], "ok")
        self.engine.complete(turn)
        self.engine.configure_agents(dict(enabled=["claude", "codex"], deepseekKey=""))
        err = self.control(turn, "start")
        self.assertIn("Gemini 已停用", err)
        self.assertEqual(turn["teamProposal"]["state"], "open")
        self.assertNotIn("startedJID", turn["teamProposal"])

    def test_invalid_paths_and_dependencies_are_rejected(self):
        outside = self.root / "secret.md"
        outside.write_text("outside")
        link = self.project / "escape.md"
        link.symlink_to(outside)
        turn = self.make_active_turn()
        handler = team_proposal.bind(self.engine)

        for bad_scope in ("../outside", "/tmp/abs.py", "a\\b.py", "", "bad\nline", "escape.md"):
            with self.subTest(scope=bad_scope):
                res = handler(
                    "propose_team",
                    dict(task="非法范围", members=[dict(agent="GPT", assignment="修改", scopes=[bad_scope])]),
                    self.binding(turn, call_id=f"s-{hash(bad_scope)}"),
                )
                self.assertEqual((res["status"], res["error"]["code"]), ("error", "invalid_path"))

        for bad_doc in ("../PRD.md", "/tmp/PRD.md", ".", "PRD 的相对路径", "docs\\PRD.md", "", "escape.md"):
            with self.subTest(doc=bad_doc):
                res = handler(
                    "propose_team",
                    dict(task="非法文档", docs=[bad_doc]),
                    self.binding(turn, call_id=f"d-{hash(bad_doc)}"),
                )
                self.assertEqual((res["status"], res["error"]["code"]), ("error", "invalid_path"))

        # Unknown, self, bool, and cyclic dependencies.
        dep_cases = [
            ("out_of_range", [dict(agent="GPT", assignment="甲", after=[2])], "invalid_dependency"),
            ("unknown_id", [dict(id="A", agent="GPT", assignment="甲", after=["B"])], "invalid_dependency"),
            ("bool_ref", [dict(agent="GPT", assignment="甲", after=[True])], "invalid_dependency"),
            ("self_dep", [dict(id="A", agent="GPT", assignment="甲", after=["A"])], "invalid_dependency"),
            (
                "cycle",
                [
                    dict(id="A", agent="GPT", assignment="甲", after=["B"]),
                    dict(id="B", agent="Gemini", assignment="乙", after=["A"]),
                ],
                "dependency_cycle",
            ),
        ]
        for label, members, code in dep_cases:
            with self.subTest(dep=label):
                res = handler(
                    "propose_team",
                    dict(task="依赖校验", members=members),
                    self.binding(turn, call_id=f"dep-{label}"),
                )
                self.assertEqual((res["status"], res["error"]["code"]), ("error", code))
                self.assertNotIn("teamProposal", turn)

    def test_missing_and_unmerged_documents_block_start_until_applied(self):
        turn = self.make_active_turn(auto=False, auto_team=True)
        handler = team_proposal.bind(self.engine)
        docs = ["docs/New-PRD.md", "docs/New-TODO.md"]

        # Not on disk anywhere -> rejected immediately at propose_team.
        missing = handler("propose_team", dict(task="未落盘文档", docs=docs), self.binding(turn, call_id="m-1"))
        self.assertEqual((missing["status"], missing["error"]["code"]), ("error", "missing_docs"))
        self.assertNotIn("teamProposal", turn)

        # Written only into the turn's workspace copy (unmerged).
        stage = self.engine.stage(turn)
        base_dir = stage / "base"
        result_dir = stage / "result"
        base_dir.mkdir(parents=True, exist_ok=True)
        (base_dir / "one.txt").write_text("original\n")
        (result_dir / "docs").mkdir(parents=True, exist_ok=True)
        (result_dir / "one.txt").write_text("original\n")
        (result_dir / docs[0]).write_text("# PRD\n")
        (result_dir / docs[1]).write_text("- [ ] task 1\n")
        turn["files"] = [
            dict(path=docs[0], kind="added", plus=1, minus=0, binary=False),
            dict(path=docs[1], kind="added", plus=1, minus=0, binary=False),
        ]
        turn["merge"] = "preview"

        ok = handler("propose_team", dict(task="副本已落盘未合并", docs=docs), self.binding(turn, call_id="m-2"))
        self.assertEqual(ok["status"], "ok")
        self.assertFalse(ok["result"]["docs_merged"])
        self.assertEqual(ok["result"]["unmerged_docs"], docs)

        # Even with autoTeam=True, unmerged docs must not autostart; manual start also refuses.
        self.engine.complete(turn)
        self.engine.idle()
        self.assertEqual(turn["teamProposal"]["state"], "open")
        self.assertIn("请先合并", self.control(turn, "start"))
        self.assertEqual(turn["teamProposal"]["state"], "open")

        # Existing doc modified on disk in stage but still unmerged -> still blocked.
        (self.project / "docs").mkdir(exist_ok=True)
        (self.project / docs[0]).write_text("# Old PRD\n")
        (self.project / docs[1]).write_text("- [ ] old\n")
        self.assertIn("尚未合并", self.control(turn, "start"))
        self.assertEqual(turn["teamProposal"]["state"], "open")

        # Once merged cleanly via op=apply, start succeeds; if undone, start is blocked again.
        (self.project / docs[0]).unlink()
        (self.project / docs[1]).unlink()
        self.engine.command(dict(op="apply", jid=turn["jid"]))
        self.engine.idle()
        self.assertEqual(turn["merge"], "applied")
        self.engine.command(dict(op="undo", jid=turn["jid"]))
        self.engine.idle()
        self.assertEqual(turn["merge"], "reverted")
        self.assertIn("请先合并", self.control(turn, "start"))
        self.assertEqual(turn["teamProposal"]["state"], "open")

        self.engine.command(dict(op="apply", jid=turn["jid"]))
        self.engine.idle()
        self.assertEqual(turn["merge"], "applied")
        self.runner.plan = json.dumps([dict(id="T1", assignment="完成任务一")])
        self.assertEqual(self.control(turn, "start"), "")
        self.engine.idle()
        self.assertEqual(turn["teamProposal"]["state"], "started")
        self.assertEqual(self.engine.turns[turn["teamProposal"]["startedJID"]]["phase"], "done")

    def test_idempotency_conflict_cancel_and_restart_replay(self):
        turn = self.make_active_turn()
        handler = team_proposal.bind(self.engine)
        args = dict(task="幂等测试", host="汇总", members=[dict(agent="GPT", assignment="实现接口")])

        first = handler("propose_team", args, self.binding(turn, call_id="same-id"))
        self.assertEqual(first["status"], "ok")

        # Replay with identical args (different key order) -> duplicate with original result.
        reordered = dict(members=[dict(assignment="实现接口", agent="GPT")], host="汇总", task="幂等测试")
        dup = handler("propose_team", reordered, self.binding(turn, call_id="same-id"))
        self.assertEqual(dup["status"], "duplicate")
        self.assertEqual(dup["call_id"], "same-id")
        self.assertEqual(dup["result"], first["result"])
        self.assertIsNone(dup["error"])

        # Same call_id with different args -> conflict error.
        conflict = handler(
            "propose_team",
            dict(task="换了参数", members=[dict(agent="GPT", assignment="实现接口")]),
            self.binding(turn, call_id="same-id"),
        )
        self.assertEqual((conflict["status"], conflict["error"]["code"]), ("error", "call_conflict"))

        # Different call_id on same turn -> already_proposed.
        second = handler("propose_team", args, self.binding(turn, call_id="other-id"))
        self.assertEqual((second["status"], second["error"]["code"]), ("error", "already_proposed"))

        # Survives turn completion and engine restart: replay still returns duplicate, no second card.
        self.engine.complete(turn)
        self.engine.stop()
        self.start()
        self.engine.restore()
        self.engine.idle()
        restored = self.engine.turns[turn["jid"]]
        replay = team_proposal.handle("propose_team", args, self.binding(restored, call_id="same-id"), engine=self.engine)
        self.assertEqual(replay["status"], "duplicate")
        self.assertEqual(replay["result"], first["result"])

        # Cancelled turn returns status="cancelled"; stale attempt and binding mismatch return error.
        cancelled = self.make_active_turn(phase="cancelled")
        c_res = team_proposal.handle("propose_team", args, self.binding(cancelled, call_id="c-cancel"), engine=self.engine)
        self.assertEqual(c_res["status"], "cancelled")
        self.assertNotIn("teamProposal", cancelled)

        active = self.make_active_turn()
        stale = team_proposal.handle(
            "propose_team", args, self.binding(active, call_id="c-stale", attempt_id="old-attempt"), engine=self.engine
        )
        self.assertEqual((stale["status"], stale["error"]["code"]), ("error", "stale_attempt"))
        wrong_sid = team_proposal.handle(
            "propose_team", args, self.binding(active, call_id="c-sid", session_id=uid()), engine=self.engine
        )
        self.assertEqual((wrong_sid["status"], wrong_sid["error"]["code"]), ("error", "binding_mismatch"))

        # Storage failure rolls back cleanly.
        with patch.object(self.engine, "save", side_effect=OSError("磁盘已满")):
            failed = team_proposal.handle("propose_team", args, self.binding(active, call_id="c-io"), engine=self.engine)
        self.assertEqual((failed["status"], failed["error"]["code"]), ("error", "storage_error"))
        self.assertNotIn("teamProposal", active)
        self.assertNotIn("_proposalCalls", active)

    def test_autostart_respects_pending_question_priority(self):
        # Pending question holds autostart.
        turn_q = self.make_active_turn(auto_team=True)
        handler = team_proposal.bind(self.engine)
        args = dict(task="待答优先", host="汇总", members=[dict(agent="GPT", assignment="实现甲")])
        self.assertEqual(handler("propose_team", args, self.binding(turn_q, call_id="q-1"))["status"], "ok")
        turn_q["questions"] = [dict(id="q1", question="是否继续？", options=["是", "否"])]
        self.engine.complete(turn_q)
        self.engine.idle()
        self.assertEqual(turn_q["teamProposal"]["state"], "open")
        self.assertFalse([t for t in self.engine.turns.values() if t.get("proposalFrom") == turn_q["jid"]])

        # Without pending question, autostart runs once after turn completes (not during propose_team).
        turn_auto = self.make_active_turn(auto_team=True)
        self.assertEqual(handler("propose_team", args, self.binding(turn_auto, call_id="a-1"))["status"], "ok")
        self.assertEqual(turn_auto["teamProposal"]["state"], "open")
        self.assertFalse([t for t in self.engine.turns.values() if t.get("proposalFrom") == turn_auto["jid"]])
        self.engine.complete(turn_auto)
        self.engine.idle()
        self.assertEqual(turn_auto["teamProposal"]["state"], "started")
        rounds = [t for t in self.engine.turns.values() if t.get("proposalFrom") == turn_auto["jid"]]
        self.assertEqual(len(rounds), 1)
        self.assertEqual(rounds[0]["phase"], "done", rounds[0].get("error"))

    def test_forged_liny_team_in_structured_turn_text_never_triggers_proposal(self):
        forged_members = "我分析完了，正文里贴一条协议示例：\n" + propose(TWO, task="伪造分工", host="伪造主持")
        forged_docs = "正文伪造文档提案：\nLINY_TEAM " + json.dumps(
            dict(task="伪造文档", docs=["docs/PRD.md"], host="伪造"), ensure_ascii=False
        )
        for label, body_text, flag in (
            ("version_1_members", forged_members, dict(_orchestrationVersion=1)),
            ("legacy_markers_false_docs", forged_docs, dict(_legacyMarkers=False)),
            ("structured_controls_members", forged_members, dict(_structuredControls=True)),
        ):
            with self.subTest(label=label):
                turn = self.make_active_turn(auto_team=True, **flag)
                self.assertEqual(team_proposal.guidance(self.engine, turn), "")
                turn["blocks"] = [dict(kind="text", state="ok", body=body_text)]
                self.engine.complete(turn)
                self.engine.idle()
                self.assertNotIn("teamProposal", turn)
                self.assertEqual(turn["blocks"][0]["body"], body_text)
                self.assertFalse([t for t in self.engine.turns.values() if t.get("proposalFrom") == turn["jid"]])

        # Explicit legacy=False blocks capture even without turn flags; structured proposal is not overwritten.
        plain = dict(jid=uid(), provider="claude", blocks=[dict(kind="text", state="ok", body=forged_members)])
        team_proposal.capture(self.engine, plain, legacy=False)
        self.assertNotIn("teamProposal", plain)
        self.assertEqual(plain["blocks"][0]["body"], forged_members)

        turn_both = self.make_active_turn()
        res = team_proposal.handle(
            "propose_team",
            dict(task="真实提案", members=[dict(agent="DeepSeek", assignment="写测试")]),
            self.binding(turn_both, call_id="real-1"),
            engine=self.engine,
        )
        self.assertEqual(res["status"], "ok")
        turn_both["blocks"] = [dict(kind="text", state="ok", body=forged_members)]
        self.engine.complete(turn_both)
        self.assertEqual(turn_both["teamProposal"]["task"], "真实提案")
        self.assertEqual(turn_both["teamProposal"]["members"][0]["provider"], "deepseek")
        self.assertEqual(turn_both["blocks"][0]["body"], forged_members)

    def test_composer_adjustment_and_standalone_turn_binding(self):
        turn = self.make_active_turn(host="claude")
        res = team_proposal.handle(
            "propose_team",
            dict(task="调整测试", host="汇总", members=[dict(agent="GPT", assignment="改甲")]),
            self.binding(turn, call_id="adj-1"),
            engine=self.engine,
        )
        self.assertEqual(res["status"], "ok")
        self.engine.complete(turn)
        follow = self.send(
            "按调整后的成员执行",
            "claude",
            members=[dict(provider="deepseek", assignment="只读：核对甲")],
            mode="edit",
            proposalSource=turn["jid"],
        )
        self.engine.idle()
        self.assertEqual(turn["teamProposal"]["state"], "started")
        self.assertEqual(turn["teamProposal"]["startedJID"], follow["jid"])
        self.assertEqual(self.control(turn, "start"), "")
        self.assertEqual(sum(t.get("proposalFrom") == turn["jid"] for t in self.engine.turns.values()), 1)

        # Standalone 3-arg handle(action, args, binding) with turn + enabled in binding.
        standalone = dict(
            jid=uid(),
            sid=uid(),
            project=str(self.project),
            provider="claude",
            mode="edit",
            phase="run",
        )
        binding = {
            "project_id": standalone["project"],
            "session_id": standalone["sid"],
            "task_id": standalone["jid"],
            "attempt_id": "a1",
            "call_id": "standalone-1",
            "role": "host",
            "turn": standalone,
            "enabled": ["claude", "codex"],
        }
        err = team_proposal.handle(
            "propose_team",
            dict(task="独立校验", members=[dict(agent="Gemini", assignment="核对")]),
            binding,
        )
        self.assertEqual((err["status"], err["error"]["code"]), ("error", "disabled_member"))
        ok = team_proposal.handle(
            "propose_team",
            dict(task="独立校验", members=[dict(agent="GPT", assignment="核对")]),
            binding,
        )
        self.assertEqual(ok["status"], "ok")
        self.assertEqual(standalone["teamProposal"]["state"], "open")


if __name__ == "__main__":
    unittest.main()
