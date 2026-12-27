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

    def control(self, turn, action):
        ticket = uid()
        self.engine.command(dict(op="teamProposal", jid=turn["jid"], action=action, ticket=ticket))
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


if __name__ == "__main__":
    unittest.main()
