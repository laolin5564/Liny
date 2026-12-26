"""The host owns the only visible turn and the only merge into the project."""

import json
import sys
import threading
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_engine import FakeMini, Probe, engine, init, result, uid

ALL = ["claude", "codex", "agy", "grok", "deepseek"]


def text(message):
    return "\n".join(
        part["text"] for part in message["message"]["content"] if part["type"] == "text"
    )


class Runner(FakeMini):
    def __init__(self):
        super().__init__()
        self.blocked = set()
        self.answers = {}
        self.completed = []
        self.waiting = threading.Event()
        self.barrier = None
        self.plan = '[{"index":1,"assignment":"检查样例乙"},{"index":0,"assignment":"检查样例甲"}]'

    def dispatch(self, jid, sid, base, message, options):
        super().dispatch(jid, sid, base, message, options)
        prompt = text(message)
        if "现在只制定工作分工" in prompt:
            tag = "planner"
        elif "你是本轮受邀的子 Agent" in prompt:
            tag = options.get("provider", "claude")
            if self.barrier:
                self.barrier.wait(6)
        else:
            tag = "host"
        self.jobs[jid]["tag"] = tag
        if tag in self.answers:
            self.edits[jid] = self.answers[tag]
        if tag in self.blocked:
            self.waiting.set()

    def poll(self, jid, offset):
        if jid in self.cancelled or self.frames[jid]:
            return super().poll(jid, offset)
        job = self.jobs[jid]
        tag = job["tag"]
        if tag in self.blocked:
            return "running", offset, []
        self.completed.append(tag)
        sid = job["sid"]
        reply = tag + " 的独立结论"
        if tag == "planner":
            reply = self.plan
        return (
            "ok",
            offset + 30,
            [dict(init(sid), model=tag + "-model"), result(sid, reply)],
        )


class DelegationTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(TemporaryDirectory())).resolve()
        self.project = self.root / "sample"
        self.project.mkdir()
        self.file = self.project / "one.txt"
        self.file.write_text("original\n")
        self.sid = uid()
        self.runner = Runner()
        self.enterContext(
            patch.object(engine.localrun, "LocalRunner", return_value=self.runner)
        )
        self.start()

    def start(self):
        self.engine = Probe(self.root / "store", self.runner)
        self.addCleanup(self.engine.stop)
        self.engine.configure_agents(dict(enabled=ALL, deepseekKey="offline-fixture"))

    def send(self, prompt="并行检查样例", host="deepseek", members=None, **kw):
        msg = dict(
            op="send",
            sid=self.sid,
            jid=uid(),
            provider=host,
            prompt=prompt,
            mode="ask",
            project=str(self.project),
            agentPresets=[],
        )
        if members is not None:
            msg["members"] = [
                dict(provider=p) if isinstance(p, str) else p for p in members
            ]
        self.engine.command(msg | kw)
        return self.engine.turns[msg["jid"]]

    def finish(self, t, phase="done"):
        self.engine.idle()
        self.assertEqual(t["phase"], phase, t.get("error"))
        return [b for b in t["blocks"] if b["kind"] == "subagent"]

    def test_each_host_runs_all_other_providers_in_parallel_before_its_own_summary(
        self,
    ):
        for host in ALL:
            with self.subTest(host=host):
                self.sid = uid()
                self.runner.barrier = threading.Barrier(4)
                row = self.send(
                    "让其他几个模型同时去干活，你来汇总",
                    host,
                    instruction="主持人私有设定",
                )
                cards = self.finish(row)
                self.assertEqual({b["provider"] for b in cards}, set(ALL) - {host})
                self.assertTrue(all(b["state"] == "ok" for b in cards))
                self.assertEqual(self.runner.completed[-1], "host")
                self.assertEqual(
                    len({self.runner.jobs[b["id"]]["sid"] for b in cards}), 4
                )
                output = self.runner.jobs[row["jid"]]
                self.assertEqual(output["sid"], self.sid)
                for b in cards:
                    job = self.runner.jobs[b["id"]]
                    self.assertNotEqual(job["sid"], self.sid)
                    self.assertNotIn("主持人私有设定", text(job["message"]))
                    self.assertIn(
                        b["provider"] + " 的独立结论", text(output["message"])
                    )
                    self.assertNotIn(b["id"], self.engine.turns)
                    if b["provider"] == "deepseek":
                        self.assertEqual(job["options"]["chatgpt"], {"managed": True})
                if host == "deepseek":
                    self.assertEqual(output["options"]["chatgpt"], {"managed": True})
                self.assertTrue(
                    all(
                        e["turn"]["jid"] in self.engine.turns
                        for e in self.engine.history
                        if e["kind"] == "turn"
                    )
                )

    def test_two_models_of_same_provider_preserve_separate_roles_and_threads(self):
        row = self.send(
            "测试",
            "codex",
            [
                dict(provider="codex", model="gpt-one", assignment="查一种情况"),
                dict(provider="codex", model="gpt-two", assignment="查另一种情况"),
            ],
            model="host-main",
        )
        cards = self.finish(row)
        self.assertEqual([b["body"] for b in cards], ["查一种情况", "查另一种情况"])
        self.assertEqual(
            [self.runner.jobs[b["id"]]["options"]["model"] for b in cards],
            ["gpt-one", "gpt-two"],
        )
        self.assertEqual(self.runner.jobs[row["jid"]]["options"]["model"], "host-main")

    def test_failed_member_does_not_block_summary_and_followup_targets_only_success(
        self,
    ):
        self.engine.configure_agents(dict(enabled=["agy", "codex"]))
        row = self.send("让 Claude 和 GPT 分别审查，你来总结", "agy")
        cards = self.finish(row)
        self.assertEqual([b["state"] for b in cards], ["error", "ok"])
        self.assertIn("Claude 已停用", cards[0]["detail"])
        self.assertIn("「模型与智能体」", cards[0]["detail"])
        self.assertIn("启用", cards[0]["detail"])
        self.assertNotIn("本轮未发出", cards[0]["detail"])
        self.assertNotIn(cards[0]["id"], self.runner.jobs)
        self.assertIn("停用", text(self.runner.jobs[row["jid"]]["message"]))
        self.engine.stop()
        self.start()
        self.engine.restore()
        follow = self.send("再问问它，证据呢？", "agy")
        [card] = self.finish(follow)
        self.assertEqual(card["provider"], "codex")
        self.assertIn("codex 的独立结论", text(self.runner.jobs[card["id"]]["message"]))

    def test_failed_and_empty_replies_give_a_next_step_without_retrying(self):
        self.runner.blocked = {"claude", "agy"}
        row = self.send(members=["claude", "agy", "codex"])
        self.engine.event(row["jid"], "run", lambda t: sum(
            b.get("crewStatus") == "执行中" for b in t["blocks"]
        ) >= 2 and t["blocks"][2]["state"] == "ok")
        failed, empty, _ = row["_children"]
        error = dict(result(failed["sid"], "本次用量已达上限。"), is_error=True)
        self.runner.frames[failed["jid"]].append(("usage_limit", 1, [error]))
        self.runner.frames[empty["jid"]].append(("ok", 1, [result(empty["sid"], "")]))
        first, second, third = self.finish(row)
        self.assertEqual([b["state"] for b in (first, second, third)], ["error", "error", "ok"])
        self.assertIn("用量已达上限", first["detail"])
        self.assertIn("未返回", second["detail"])
        for card in (first, second):
            self.assertIn("「协作」", card["detail"])
            self.assertIn(card["detail"].splitlines()[0], text(self.runner.jobs[row["jid"]]["message"]))
            self.assertEqual(self.runner.attempts.count(card["id"]), 1)

    def test_joint_result_integrates_once_and_all_files_undo_together(self):
        self.runner.answers = {
            "agy": {"a.txt": b"1"},
            "grok": {"b.txt": b"2"},
            "host": {"c.txt": b"3"},
        }
        row = self.send(
            "分头开发",
            members=[
                dict(provider="agy", assignment="开发甲模块"),
                dict(provider="grok", assignment="开发乙模块"),
            ],
            mode="edit",
        )
        cards = self.finish(row)
        self.assertTrue(all(b["state"] == "ok" for b in cards))
        before = self.runner.jobs[row["jid"]]["files"]
        self.assertEqual(set(before), {"one.txt", "a.txt", "b.txt"})
        self.assertEqual(set(row["written"]), {"a.txt", "b.txt", "c.txt"})
        self.engine.command(dict(op="undo", jid=row["jid"]))
        self.engine.idle()
        self.assertEqual(list(self.project.iterdir()), [self.file])
        self.assertEqual(self.file.read_text(), "original\n")

    def test_conflict_is_reported_to_host_and_auto_false_preserves_original(self):
        self.runner.answers = {
            "agy": {"one.txt": b"first\n"},
            "grok": {"one.txt": b"second\n"},
        }
        row = self.send(
            "实现需求",
            members=[
                dict(provider="agy", assignment="实现需求的甲方案"),
                dict(provider="grok", assignment="实现需求的乙方案"),
            ],
            mode="edit",
            auto=False,
        )
        cards = self.finish(row)
        self.assertEqual([c["state"] for c in cards], ["ok", "ok"])
        self.assertEqual([c["mergeState"] for c in cards], ["merged", "conflict"])
        self.assertEqual(cards[1]["detail"], "grok 的独立结论")
        self.assertEqual(cards[1]["changedPaths"], ["one.txt"])
        self.assertIn("one.txt", cards[1]["mergeDetail"])
        self.assertIn("冲突", cards[1]["mergeDetail"])
        self.assertIn("全部改动", cards[1]["mergeDetail"])
        self.assertIn("追问", cards[1]["mergeDetail"])
        self.assertIn("未并入", text(self.runner.jobs[row["jid"]]["message"]))
        self.assertEqual(self.runner.jobs[row["jid"]]["files"]["one.txt"], b"first\n")
        self.assertEqual(self.file.read_bytes(), b"original\n")
        self.assertEqual(row["merge"], "preview")

        follow = self.send("再问问它们")
        replies = self.finish(follow)
        self.assertEqual([b["memberID"] for b in replies], [b["memberID"] for b in cards])
        self.assertEqual([b["followUpJID"] for b in replies], [b["id"] for b in cards])
        self.assertIn("未并入", text(self.runner.jobs[replies[1]["id"]]["message"]))

    def test_stop_joins_all_children_without_running_host(self):
        self.runner.blocked = {"agy", "codex"}
        row = self.send(members=["agy", "codex"])
        self.assertTrue(self.runner.waiting.wait(4))
        self.engine.command(dict(op="cancel", jid=row["jid"]))
        self.assertTrue(
            all(b["state"] == "stopped" for b in self.finish(row, "cancelled"))
        )
        self.assertNotIn(row["jid"], self.runner.jobs)
        self.assertTrue(self.runner.cancelled)
        self.assertEqual(set(self.runner.jobs), self.runner.cancelled)

    def test_restart_after_partial_completion_does_not_repeat_a_child(self):
        self.runner.blocked = {"agy"}
        row = self.send(members=["codex", "agy"])
        jid = row["jid"]
        self.engine.event(jid, "run", lambda t: t["blocks"][0]["state"] == "ok")
        self.assertTrue(self.runner.waiting.wait(4))
        self.engine.stop()
        self.runner.blocked.clear()
        self.start()
        self.engine.restore()
        restored = self.engine.turns[jid]
        cards = self.finish(restored)
        self.assertTrue(all(b["state"] == "ok" for b in cards))
        self.assertEqual(len(self.runner.attempts), 3)
        self.assertEqual(len(self.engine.turns), 1)
        self.assertEqual(self.runner.completed.count("host"), 1)

    def test_collaboration_steer_goes_into_next_turn_and_cannot_be_promoted(self):
        self.runner.blocked = {"host"}
        first = self.send("进行任务")
        self.assertTrue(self.runner.waiting.wait(4))
        next_turn = self.send("问问 GPT，验证情况", steerTo=first["jid"])
        self.assertFalse(self.engine.can_promote(next_turn))
        self.runner.blocked.clear()
        [card] = self.finish(next_turn)
        self.assertEqual(card["provider"], "codex")
        self.assertIn("host 的独立结论", text(self.runner.jobs[card["id"]]["message"]))

    def test_host_can_first_plan_roles_and_later_summarize(self):
        row = self.send(
            "你来分工，安排他们各检查一个样例", host="claude", members=["codex", "agy"]
        )
        cards = self.finish(row)
        self.assertEqual([b["body"] for b in cards], ["检查样例甲", "检查样例乙"])
        self.assertEqual(self.runner.completed[0], "planner")
        self.assertEqual(self.runner.completed[-1], "host")
        self.assertEqual(len(self.engine.turns), 1)

    def test_no_dispatch_from_manual_team_role_or_negative_quote(self):
        for row in [
            self.send(
                "问问 GPT，这个项目做什么", groupID=uid(), assignment="做自己的部分"
            ),
            self.send("不要问 Claude，自己分析"),
            self.send("翻译「问问 GPT，这个项目做什么」"),
        ]:
            self.assertFalse(self.finish(row))
        self.assertEqual(self.runner.completed, ["host"] * 3)

    def test_child_codex_approval_routed_to_its_worker(self):
        self.runner.blocked = {"codex"}
        row = self.send(
            "实现功能", members=[dict(provider="codex", codexAccess="ask")], mode="edit"
        )
        self.assertTrue(self.runner.waiting.wait(4))
        [child] = row["_children"]
        card = {"id": uid(), "choices": [{"id": "accept"}]}
        self.runner.frames[child["jid"]].append(
            ("running", 1, [dict(type="codexApproval", card=card)])
        )
        self.engine.event(row["jid"], "run", lambda t: t.get("codexApproval") == card)
        with patch.object(self.runner, "answer", create=True) as answer:
            self.engine.command(
                dict(
                    op="codexApproval",
                    jid=row["jid"],
                    requestId=card["id"],
                    choice="accept",
                )
            )
            answer.assert_called_once_with(child["jid"], card["id"], "accept")
        self.runner.blocked.clear()
        self.finish(row)
        self.assertNotIn("codexApproval", row)

    def test_stop_one_keeps_peers_active_and_rejects_cross_turn_id(self):
        self.runner.blocked = {"codex"}
        row = self.send(members=["codex", "agy"])
        self.assertTrue(self.runner.waiting.wait(4))
        member = row["_children"][0]["jid"]
        bad = uid()
        self.engine.command(dict(op="cancelMember", jid=row["jid"], member=bad))
        self.assertFalse((self.engine.runs / bad).exists())
        self.engine.command(dict(op="cancelMember", jid=row["jid"], member=member))
        cards = self.finish(row)
        self.assertEqual([b["state"] for b in cards], ["stopped", "ok"])
        self.assertEqual(self.runner.cancelled, {member})
        self.assertIn("agy 的独立结论", text(self.runner.jobs[row["jid"]]["message"]))

    def test_reference_can_be_deleted_and_compacted_in_one_joint_change(self):
        self.runner.answers = {"agy": {"one.txt": None}}
        row = self.send(
            "请删除引用文件",
            members=["agy"],
            mode="edit",
            attachments=[
                dict(kind="reference", path=str(self.file), name="one.txt", id=uid())
            ],
        )
        [card] = self.finish(row)
        self.assertFalse(self.file.exists())
        stage = self.engine.runs / card["id"]
        self.assertFalse((stage / "base").exists())
        self.assertFalse((stage / "result").exists())
        self.assertIn("original", engine.changes.diff(stage, "one.txt"))

    def test_retry_transfer_never_relaunches_the_original_member(self):
        self.runner.blocked = {"agy"}
        self.runner.answers = {"agy": {"one.txt": b"child\n"}}
        row = self.send("编辑文件", members=["agy"], mode="edit")
        self.assertTrue(self.runner.waiting.wait(4))
        member = row["_children"][0]["jid"]
        self.runner.fail_download[member].append(RuntimeError("重试接收"))
        self.runner.blocked.clear()
        [card] = self.finish(row)
        self.assertEqual(card["state"], "ok")
        self.assertEqual(self.runner.attempts.count(member), 1)
        self.assertEqual(self.runner.downloads.count(member), 2)
        self.assertEqual(self.file.read_text(), "child\n")

    def test_never_dispatch_an_unstarted_child_after_stop_or_restart(self):
        opening = threading.Event()
        gate = threading.Event()
        original = engine.subagents._open_child

        def hold(*args):
            opening.set()
            self.assertTrue(gate.wait(6))
            return original(*args)

        with patch.object(engine.subagents, "_open_child", side_effect=hold):
            row = self.send(members=["codex", "agy"])
            self.assertTrue(opening.wait(4))
            self.engine.command(dict(op="cancel", jid=row["jid"]))
            gate.set()
            self.finish(row, "cancelled")
        self.assertEqual(self.runner.attempts, [])

    def test_explicit_roles_take_precedence_and_incomplete_plans_fail(self):
        parent = dict(
            _children=[
                dict(member=dict(assignment="修复实现")),
                dict(member=dict(assignment="")),
            ]
        )
        self.assertFalse(
            engine.subagents._assign(parent, '[{"index":0,"assignment":"重复"}]')
        )
        self.assertIn("缺少", parent["_planError"])
        self.assertTrue(
            engine.subagents._assign(
                parent,
                '[{"index":0,"assignment":"重复"},{"index":1,"assignment":"补齐测试"}]',
            )
        )
        self.assertEqual(
            [job["member"]["assignment"] for job in parent["_children"]],
            ["修复实现", "补齐测试"],
        )
        self.assertNotIn("_planError", parent)
        for request in ("解决搜索问题", "检查并优化 SwiftUI 界面", "清理有问题的测试"):
            self.assertEqual(
                engine.subagents._mode(dict(mode="agent"), dict(provider="codex", assignment=request)),
                "agent",
            )

    def test_host_can_pick_two_members_from_larger_pool(self):
        row = self.send("你选两个子 Agent 来帮忙检查样例")
        cards = self.finish(row)
        self.assertEqual(len(cards), 2)
        self.assertEqual([b["body"] for b in cards], ["检查样例甲", "检查样例乙"])
        self.assertEqual(len(self.runner.attempts), 4)
        self.assertEqual(self.runner.completed[0], "planner")
        self.assertEqual(self.runner.completed[-1], "host")

    def test_shared_write_request_is_divided_by_host_before_members_edit(self):
        self.runner.plan = (
            '[{"index":0,"assignment":"实现甲模块，只改 a.txt"},'
            '{"index":1,"assignment":"只读：评审现有实现并列出风险"},'
            '{"host":true,"assignment":"补齐说明文档"}]'
        )
        self.runner.answers = {"agy": {"a.txt": b"1"}, "grok": {"one.txt": b"clash\n"}}
        row = self.send("实现需求", members=["agy", "grok"], mode="edit")
        cards = self.finish(row)
        self.assertEqual(self.runner.completed[0], "planner")
        self.assertEqual(
            [b["body"] for b in cards],
            ["实现甲模块，只改 a.txt", "只读：评审现有实现并列出风险"],
        )
        self.assertEqual(
            [self.runner.jobs[b["id"]]["options"]["mode"] for b in cards],
            ["edit", "ask"],
        )
        self.assertTrue(all(b["state"] == "ok" for b in cards))
        host = text(self.runner.jobs[row["jid"]]["message"])
        self.assertIn("补齐说明文档", host)
        writer = text(self.runner.jobs[cards[0]["id"]]["message"])
        self.assertIn("Grok：只读：评审现有实现并列出风险", writer)
        self.assertNotIn("Gemini：", writer)
        stages = [
            e["turn"].get("teamwork")
            for e in self.engine.history
            if e["kind"] == "turn" and e["turn"]["jid"] == row["jid"]
        ]
        self.assertEqual(
            [s for i, s in enumerate(stages) if i == 0 or stages[i - 1] != s],
            [None, "plan", "members", ""],
        )
        self.assertEqual(row["written"], ["a.txt"])
        self.assertEqual(self.file.read_text(), "original\n")

    def test_unusable_plan_keeps_one_writer_and_read_only_reviewers(self):
        self.runner.plan = "我不确定怎么分。"
        self.runner.answers = {"agy": {"a.txt": b"1"}, "grok": {"a.txt": b"2"}}
        row = self.send("实现需求", members=["agy", "grok", "codex"], mode="edit")
        cards = self.finish(row)
        review = engine.subagents.REVIEW_FALLBACK
        self.assertEqual([b["body"] for b in cards], ["实现需求", review, review])
        self.assertEqual(
            [self.runner.jobs[b["id"]]["options"]["mode"] for b in cards],
            ["edit", "ask", "ask"],
        )
        self.assertTrue(all(b["state"] == "ok" for b in cards))
        self.assertIn("只读评审", text(self.runner.jobs[row["jid"]]["message"]))
        self.assertIn("格式", row["_planError"])
        self.assertIn("Gemini", row["_planError"])
        for event in self.engine.history:
            if event["kind"] != "turn" or not event["turn"]["blocks"]:
                continue
            public = event["turn"]
            notices = [b.get("scopeWarning", "") for b in public["blocks"]
                       if "自动分工失败" in b.get("scopeWarning", "")]
            self.assertEqual(len(notices), 1)
            self.assertIn("只读评审", notices[0])
            self.assertIn("「协作」", notices[0])
            self.assertNotIn("_planError", public)
        self.assertNotIn("自动分工失败", text(self.runner.jobs[cards[0]["id"]]["message"]))
        self.assertEqual(row["written"], ["a.txt"])

    def test_invalid_plan_explains_cycle_without_losing_manual_scopes(self):
        self.runner.plan = json.dumps([
            dict(index=0, assignment="处理甲", dependencies=[1]),
            dict(index=1, assignment="处理乙", dependencies=[0]),
        ])
        row = self.send("你来分工", members=[
            dict(provider="codex", assignment="只读：核对样例", writeScopes=["src"]),
            dict(provider="agy", writeScopes=["src/example"]),
        ])
        cards = self.finish(row)
        self.assertEqual(cards[0]["body"], "只读：核对样例")
        self.assertEqual(cards[1]["body"], "你来分工")
        self.assertEqual(cards[0]["dependencies"], [])
        for _ in range(2):
            self.engine.push(row)
            public = self.engine.history[-1]["turn"]
            notice = public["blocks"][0]["scopeWarning"]
            self.assertEqual(notice.count("循环依赖"), 1)
            self.assertIn("工作范围重叠", notice)
            self.assertIn("原需求", notice)
            self.assertNotIn("只读评审", notice)

    def test_one_sentence_names_the_lead_and_the_team_and_solo_overrides_it(self):
        prompt = "全面优化这个样例，由 Claude 作为主力人，自动协作GPT Gemini做分工，要求好用"
        row = self.send(prompt, host="claude", mode="edit")
        cards = self.finish(row)
        self.assertEqual([b["provider"] for b in cards], ["codex", "agy"])
        self.assertEqual([b["body"] for b in cards], ["检查样例甲", "检查样例乙"])
        self.assertEqual(self.runner.completed[0], "planner")
        self.assertEqual(self.runner.completed[-1], "host")
        self.assertIn("主力", text(self.runner.jobs[row["jid"]]["message"]))
        before = len(self.runner.attempts)
        alone = self.send(prompt, host="claude", mode="edit", solo=True, members=[])
        self.assertFalse(self.finish(alone))
        self.assertEqual(len(self.runner.attempts), before + 1)
        with self.assertRaises(ValueError):
            self.send(prompt, host="claude", solo="yes", members=[])

    def test_another_named_lead_takes_the_core_work_as_a_member(self):
        row = self.send("由 GPT 主导，实现这个需求", host="claude", mode="edit")
        [card] = self.finish(row)
        self.assertEqual(card["provider"], "codex")
        self.assertEqual(card["body"], engine.subagents.agent_routing.LEAD_ASSIGNMENT)
        self.assertEqual(self.runner.jobs[card["id"]]["options"]["mode"], "edit")

    def test_route_preview_reports_the_same_roster_without_dispatching(self):
        presets = [dict(provider=p, model=p + "-main", effort="") for p in ALL]
        catalog = {p: [p + "-main"] for p in ALL}

        def ask(prompt, **kw):
            ticket = uid()
            self.engine.command(
                dict(
                    op="route",
                    ticket=ticket,
                    sid=self.sid,
                    provider="claude",
                    model="claude-main",
                    mode="edit",
                    prompt=prompt,
                    members=[],
                    agentPresets=presets,
                    modelCatalog=catalog,
                )
                | kw
            )
            [event] = [
                e for e in self.engine.history
                if e["kind"] == "routing" and e["ticket"] == ticket
            ]
            return event["routing"]

        self.engine.configure_agents(dict(enabled=["claude", "codex", "agy"]))
        team = ask("由 Claude 作为主力，自动协作 GPT Gemini DeepSeek 做分工")
        self.assertEqual(
            [(m["provider"], m["model"], m["enabled"]) for m in team["members"]],
            [("codex", "codex-main", True), ("agy", "agy-main", True), ("deepseek", "deepseek-main", False)],
        )
        self.assertTrue(team["planning"])
        self.assertIsNone(team["lead"])
        self.assertEqual(ask("你选两个子 Agent 来帮忙检查样例")["choose"], 0)
        self.engine.configure_agents(dict(enabled=ALL, deepseekKey="offline-fixture"))
        self.assertEqual(ask("你选两个子 Agent 来帮忙检查样例")["choose"], 2)
        other = ask("由 GPT 主导，实现这个需求")
        self.assertEqual(other["lead"]["provider"], "codex")
        self.assertEqual(other["lead"]["model"], "codex-main")
        self.assertFalse(other["planning"])
        quiet = dict(members=[], planning=False, choose=0, lead=None)
        self.assertEqual(ask("优化多模型协作的界面"), quiet)
        self.assertEqual(ask("大家一起上", solo=True), quiet)
        self.assertEqual(ask("大家一起上", groupID=uid(), assignment="做自己的部分"), quiet)
        self.assertEqual(ask("大家一起上", members="oops"), quiet)
        explicit = ask("实现需求", members=[dict(provider="codex"), dict(provider="agy")])
        self.assertTrue(explicit["planning"])
        self.assertFalse(ask("实现需求", mode="ask", members=[dict(provider="codex"), dict(provider="agy")])["planning"])
        self.assertEqual(self.runner.attempts, [])
        self.assertEqual(self.engine.turns, {})

    def test_same_model_followups_use_original_card_identity_across_restart(self):
        members = [
            dict(provider="codex", model="same", assignment="检查" + label)
            for label in ("甲", "乙")
        ]
        first = self.finish(self.send(host="codex", members=members, model="same"))
        self.assertNotEqual(first[0]["memberID"], first[1]["memberID"])
        self.engine.stop()
        self.start()
        self.engine.restore()
        both = self.finish(self.send("再问问它们", host="codex", model="same"))
        self.assertEqual([b["memberID"] for b in both], [b["memberID"] for b in first])
        self.assertEqual([b["followUpJID"] for b in both], [b["id"] for b in first])
        self.assertEqual(len({b["id"] for b in first + both}), 4)
        original = first[1]
        explicit = dict(
            provider="codex", memberID=original["memberID"], followUpJID=original["id"],
            model="other", assignment="继续看边界",
        )
        [card] = self.finish(self.send("针对原回复追问", members=[explicit]))
        self.assertEqual(card["memberID"], original["memberID"])
        self.assertEqual(card["followUpJID"], original["id"])
        self.assertNotEqual(card["id"], original["id"])
        job = self.runner.jobs[card["id"]]
        self.assertEqual(job["options"]["model"], "same")
        self.assertIn('"原分工": "检查乙"', text(job["message"]))
        self.assertIn("继续看边界", text(job["message"]))
        with self.assertRaisesRegex(ValueError, "不一致"):
            self.send(members=[dict(explicit, memberID=first[0]["memberID"])])
        self.sid = uid()
        with self.assertRaisesRegex(ValueError, "本对话"):
            self.send(members=[explicit])

    def test_dependency_chain_uses_incremental_snapshots_without_unrelated_barrier(self):
        writer, review, final = uid(), uid(), uid()
        self.runner.blocked = {"claude"}
        self.runner.answers = {
            "agy": {"one.txt": b"version one\n"},
            "grok": {"one.txt": b"version two\n"},
        }
        row = self.send(
            "修改样例", mode="edit", auto=False, members=[
                dict(provider="grok", memberID=final, dependencies=[review],
                     assignment="完善功能", writeScopes=["one.txt"]),
                dict(provider="codex", memberID=review, dependencies=[writer],
                     assignment="只读：复核前置代码"),
                dict(provider="agy", memberID=writer, assignment="实现功能",
                     writeScopes=["./one.txt"]),
                dict(provider="claude", assignment="只读：检查独立内容"),
            ],
        )
        self.assertTrue(self.runner.waiting.wait(4))
        self.engine.event(row["jid"], "run", lambda t: t["blocks"][0]["state"] == "ok")
        self.assertNotIn(row["jid"], self.runner.jobs)
        self.runner.blocked.clear()
        final_card, review_card, first, _ = self.finish(row)
        self.assertEqual([b["mergeState"] for b in (first, final_card)], ["merged", "merged"])
        self.assertEqual(review_card["mergeState"], "unchanged")
        self.assertEqual(final_card["dependencies"], [review])
        self.assertEqual(first["writeScopes"], ["one.txt"])
        self.assertIn("重叠", first["scopeWarning"])
        self.assertIn("重叠", final_card["scopeWarning"])
        for b in (review_card, final_card):
            self.assertEqual(self.runner.jobs[b["id"]]["files"]["one.txt"], b"version one\n")
        prompt = text(self.runner.jobs[final_card["id"]]["message"])
        self.assertIn("agy 的独立结论", prompt)
        self.assertIn("codex 的独立结论", prompt)
        self.assertEqual(self.runner.jobs[row["jid"]]["files"]["one.txt"], b"version two\n")
        self.assertEqual(self.file.read_bytes(), b"original\n")

    def test_conflicting_prerequisite_prevents_orphan_changes_in_host(self):
        first, second = uid(), uid()
        self.runner.answers = {
            "agy": {"one.txt": b"from A\n"},
            "grok": {"one.txt": b"from B\n"},
            "codex": {"requires-b.txt": b"only valid with B"},
        }
        row = self.send(
            "修改样例", mode="edit", auto=False, members=[
                dict(provider="agy", memberID=first, assignment="修改第一部分"),
                dict(provider="grok", memberID=second, assignment="修改第二部分"),
                dict(provider="codex", dependencies=[second], assignment="编写依赖文件"),
                dict(provider="claude", dependencies=[first, second], assignment="复核两份结果"),
            ],
        )
        cards = self.finish(row)
        self.assertEqual([c["state"] for c in cards], ["ok", "ok", "ok", "error"])
        self.assertEqual(
            [c["mergeState"] for c in cards], ["merged", "conflict", "blocked", "blocked"]
        )
        self.assertEqual(cards[2]["changedPaths"], ["requires-b.txt"])
        self.assertIn("请先", cards[2]["mergeDetail"])
        self.assertIn("one.txt", cards[3]["detail"])
        self.assertIn("请先", cards[3]["detail"])
        self.assertNotIn(cards[3]["id"], self.runner.jobs)
        self.assertEqual(self.runner.jobs[row["jid"]]["files"], {"one.txt": b"from A\n"})

    def test_planner_can_order_existing_members_and_assign_paths(self):
        self.runner.plan = json.dumps([
            dict(index=0, assignment="实现基础功能", writeScopes=["src"]),
            dict(index=1, assignment="编写测试", dependencies=[0], writeScopes=["Tests"]),
        ])
        self.runner.answers = {"agy": {"src/a.txt": b"A"}}
        row = self.send("实现需求", members=["agy", "grok"], mode="edit", auto=False)
        first, second = self.finish(row)
        self.assertEqual(second["dependencies"], [first["memberID"]])
        self.assertEqual(first["writeScopes"], ["src"])
        self.assertEqual(second["scopeWarning"], "")
        self.assertEqual(self.runner.jobs[second["id"]]["files"]["src/a.txt"], b"A")
        self.assertEqual(self.runner.completed, ["planner", "agy", "grok", "host"])

    def test_bad_dependency_graph_or_scope_is_rejected_before_dispatch(self):
        a, b = uid(), uid()
        first = dict(provider="agy", memberID=a)
        second = dict(provider="codex", memberID=b, dependencies=[a])
        for members in (
            [dict(first, dependencies=[b]), second],
            [dict(first, dependencies=[a])],
            [second],
            [first, dict(second, memberID=a)],
            [dict(first, writeScopes=["../outside"])],
            [dict(first, writeScopes=["/absolute"])],
            [dict(first, memberID="not-an-id")],
        ):
            with self.subTest(members=members), self.assertRaises(ValueError):
                self.send(members=members)
        self.assertFalse(self.runner.attempts)
        self.assertFalse(self.engine.turns)

    def test_stop_waiting_worker_immediately_fails_only_its_dependents_and_mail(self):
        a, b = uid(), uid()
        self.runner.blocked = {"codex"}
        row = self.send(members=[
            dict(provider="codex", memberID=a),
            dict(provider="agy", memberID=b, dependencies=[a]),
            dict(provider="grok", dependencies=[b]),
            dict(provider="claude"),
        ])
        self.assertTrue(self.runner.waiting.wait(4))
        self.engine.command(dict(
            op="crew", jid=row["jid"], action="message", memberID=b, requestID=uid(),
            text="这是等待中的补充要求",
        ))
        self.assertEqual(row["crewMessages"][0]["state"], "queued")
        waiting = row["_children"][1]["jid"]
        self.engine.command(dict(op="cancelMember", jid=row["jid"], member=waiting))
        self.engine.event(row["jid"], "run", lambda t: t["blocks"][2]["state"] == "error")
        self.assertEqual(row["crewMessages"][0]["state"], "error")
        self.assertNotIn(waiting, self.runner.attempts)
        self.runner.blocked.clear()
        cards = self.finish(row)
        self.assertEqual([b["state"] for b in cards], ["ok", "stopped", "error", "ok"])
        self.assertEqual(cards[2]["mergeState"], "blocked")
        self.assertIn("Gemini", cards[2]["detail"])
        self.assertIn("请先", cards[2]["detail"])
        self.assertNotIn(b, cards[2]["detail"])
        self.assertNotIn(cards[2]["id"], self.runner.attempts)

    def test_runtime_add_and_queued_instruction_are_idempotent_after_restore(self):
        a, b = uid(), uid()
        self.runner.blocked = {"codex"}
        row = self.send(members=[dict(provider="codex", memberID=a)])
        self.assertTrue(self.runner.waiting.wait(4))
        add = dict(
            op="crew", jid=row["jid"], action="add", requestID=uid(),
            member=dict(provider="agy", memberID=b, assignment="只读：复核", dependencies=[a]),
        )
        note = dict(
            op="crew", jid=row["jid"], action="message", memberID=b, requestID=uid(),
            text="另外检查临时目录",
        )
        for request in (add, add, note, note):
            self.engine.command(request)
        self.assertEqual(len(row["_children"]), 2)
        self.assertEqual(len(row["crewMessages"]), 1)
        self.assertEqual(row["crewMessages"][0]["state"], "queued")
        with self.assertRaisesRegex(ValueError, "标识"):
            self.engine.command(dict(note, text="不能复用标识"))
        with self.assertRaisesRegex(ValueError, "目标成员"):
            self.engine.command(dict(note, memberID=uid(), requestID=uid()))
        jids = [r["jid"] for r in row["_children"]]
        self.assertNotIn(jids[1], self.runner.jobs)
        self.engine.stop()
        self.start()
        self.engine.restore()
        self.engine.command(add)
        self.engine.command(note)
        self.runner.blocked.clear()
        restored = self.engine.turns[row["jid"]]
        cards = self.finish(restored)
        self.assertEqual([c["id"] for c in cards], jids)
        self.assertEqual([c["memberID"] for c in cards], [a, b])
        self.assertEqual(restored["crewMessages"][0]["state"], "sent")
        self.assertEqual(text(self.runner.jobs[jids[1]]["message"]).count(note["text"]), 1)
        self.assertCountEqual(self.runner.attempts, [*jids, row["jid"]])
        self.engine.command(note)
        self.assertEqual(len(restored["crewMessages"]), 1)
        with self.assertRaisesRegex(ValueError, "执行阶段"):
            self.engine.command(dict(note, requestID=uid()))

    def test_running_instruction_uses_same_receipt_after_disconnect(self):
        self.runner.blocked = {"agy"}
        mid, member = uid(), uid()
        calls = []

        def steer(jid, rid, message):
            calls.append((jid, rid, text(message)))
            if len(calls) == 1:
                raise self.runner.Offline("模拟离线")
            self.runner.frames[jid].append((
                "running", 123, [dict(type="steer_ack", id=rid, accepted=True)]
            ))
            return True

        with patch.object(self.runner, "steer", side_effect=steer, create=True):
            row = self.send(members=[dict(provider="agy", memberID=member)])
            self.assertTrue(self.runner.waiting.wait(4))
            msg = dict(
                op="crew", jid=row["jid"], requestID=mid,
                action="message", memberID=member, text="改为优先排查空目录",
            )
            self.engine.command(msg)
            self.engine.command(msg)
            self.engine.event(
                row["jid"], "run",
                lambda t: "离线" in (t.get("crewMessages") or [{}])[0].get("detail", ""),
            )
            self.engine.event(
                row["jid"], "run",
                lambda t: (t.get("crewMessages") or [{}])[0].get("state") == "sent",
            )
            self.runner.blocked.clear()
            [card] = self.finish(row)
        self.assertEqual([call[:2] for call in calls], [(card["id"], mid)] * 2)
        self.assertIn(msg["text"], calls[0][2])
        self.assertEqual(row["crewMessages"][0]["senderID"], "host")
        self.assertEqual(len(self.runner.attempts), 2)

    def test_peer_messages_are_one_hop_and_dispatched_only_from_text(self):
        sender, recipient = uid(), uid()
        self.runner.blocked = {"agy", "grok"}
        delivered = []

        def steer(jid, rid, message):
            delivered.append((jid, rid, text(message)))
            self.runner.frames[jid].append((
                "running", 14, [dict(type="steer_ack", id=rid, accepted=True)]
            ))
            return True

        with patch.object(self.runner, "steer", side_effect=steer, create=True):
            row = self.send(members=[
                dict(provider="agy", memberID=sender),
                dict(provider="grok", memberID=recipient),
            ])
            self.engine.event(
                row["jid"], "run",
                lambda t: len(t["blocks"]) == 2 and all(
                    b.get("crewStatus") == "执行中" for b in t["blocks"]
                ),
            )
            source, target = [r["jid"] for r in row["_children"]]
            self.assertIn(recipient, text(self.runner.jobs[source]["message"]))
            instruction = "LINY_MESSAGE " + json.dumps(dict(to=recipient, text="复核第 9 条"))
            quote = "LINY_MESSAGE " + json.dumps(dict(to=recipient, text="示例勿发"))
            body = f"```text\n{quote}\n```\n> {quote}\n{instruction}\n"
            frame = dict(
                type="assistant", message=dict(id="abc", content=[dict(type="text", text=body)])
            )
            self.runner.frames[source].append(("running", 10, [frame, frame]))
            self.engine.event(
                row["jid"], "run",
                lambda t: (t.get("crewMessages") or [{}])[0].get("state") == "sent",
            )
            self.runner.blocked.clear()
            self.finish(row)
        [receipt] = row["crewMessages"]
        self.assertEqual(receipt["senderID"], sender)
        self.assertEqual(receipt["memberID"], recipient)
        self.assertEqual(receipt["text"], "复核第 9 条")
        self.assertEqual(len(delivered), 1)
        self.assertEqual(delivered[0][:2], (target, receipt["requestID"]))
        self.assertIn(sender, delivered[0][2])
        self.assertEqual(len(self.runner.attempts), 3)

    def test_declined_steer_is_an_error_not_a_new_turn_or_a_false_receipt(self):
        member = uid()
        self.runner.blocked = {"agy"}
        with patch.object(self.runner, "steer", return_value=False, create=True) as steer:
            row = self.send(members=[dict(provider="agy", memberID=member)])
            self.assertTrue(self.runner.waiting.wait(4))
            self.engine.command(dict(
                op="crew", action="message", memberID=member, requestID=uid(),
                jid=row["jid"], text="调整交付范围",
            ))
            self.engine.event(
                row["jid"], "run",
                lambda t: (t.get("crewMessages") or [{}])[0].get("state") == "error",
            )
            self.runner.blocked.clear()
            [card] = self.finish(row)
            self.assertEqual(steer.call_count, 1)
        self.assertEqual(card["state"], "ok")
        self.assertEqual(len(self.engine.turns), 1)
        self.assertEqual(len(self.runner.attempts), 2)

    def test_member_history_uses_recipient_budget_and_keeps_host_identity(self):
        parent = dict(sid=self.sid, started=3, provider="grok", model="lead")
        member = dict(provider="codex", model="small")
        self.engine.turns = {
            uid(): dict(sid=self.sid, started=1, phase="cancelled"),
            uid(): dict(sid=self.sid, started=2, phase="error"),
            uid(): dict(sid=uid(), started=1, phase="done"),
        }
        with patch.object(
            engine.subagents.history_store, "conversation_context", return_value="引用"
        ) as context:
            self.assertEqual(engine.subagents._history(self.engine, parent, member), "引用")
        reader, prior = context.call_args.args
        self.assertEqual((reader["provider"], reader["model"]), ("codex", "small"))
        self.assertEqual([r["phase"] for r in prior], ["cancelled", "error"])
        self.assertEqual(context.call_args.kwargs, {"include_own": True})
        self.assertEqual(parent["model"], "lead")
        self.engine.turns.clear()
