"""Free seats claim the next ready task. One bad seat or slow task never idles the others."""

import json
import unittest

import test_subagents as base
from test_engine import engine, init, result, uid
from test_subagents import text

swarm = engine.subagents.swarm
DOCS = [dict(kind="file", name=name, path="", id=uid()) for name in ("Sample-PRD.md", "Sample-TODO.md")]


def tasks(*rows, host="整合并验证"):
    return json.dumps([*rows, dict(host=True, assignment=host)], ensure_ascii=False)


def task(key, scope, after=(), **kw):
    return dict(id=key, assignment=f"修改 {key}", scopes=[scope], after=list(after), **kw)


class RequestTests(unittest.TestCase):
    def ask(self, prompt="", docs=(), **kw):
        return swarm.requested(dict(prompt=prompt, attachments=list(docs), agentPresets=[], mode="edit") | kw)

    def test_documents_or_an_explicit_instruction_start_the_pool(self):
        for prompt in ("", "按这两份文档开始开发", "请继续推进第二批", "把剩下的做完"):
            self.assertTrue(self.ask(prompt, DOCS), prompt)
        for prompt in (
            "按照todo清单和PRD文档分派多个开发", "用蜂群模式推进第二批", "请启动蜂群，完成剩余条目",
            "根据 docs/Liny-PRD.md 和 docs/Liny-TODO.md 拆解任务并行开发",
        ):
            self.assertTrue(self.ask(prompt), prompt)
        self.assertTrue(self.ask("处理一下", swarm=True))

    def test_discussion_questions_and_other_choices_stay_ordinary(self):
        for prompt in (
            "这两份文档有什么矛盾？", "我觉得第二批的优先级需要讨论", "先不要开始开发",
        ):
            self.assertFalse(self.ask(prompt, DOCS), prompt)
        for prompt in (
            "我认为应该设计一种模式，上传 PRD 文档和 todo 清单后自己拆解任务，然后分派蜂群智能体自动领取",
            "把我的需求拆成 PRD 和 TODO", "帮我把这个需求整理成PRD和todo清单，然后分派", "先写一份 PRD 和任务清单",
            "蜂群是什么意思？", "不要用蜂群模式", "优化蜂群的界面", "更新 PRD 和 TODO 文档", "按照 PRD 改一下标题",
        ):
            self.assertFalse(self.ask(prompt), prompt)
        self.assertFalse(self.ask("开始开发", DOCS[:1]))
        for extra in (dict(solo=True), dict(mode="ask"), dict(goalCommand="make"),
                      dict(members=[dict(provider="agy", assignment="只做测试")])):
            self.assertFalse(self.ask("开始开发", DOCS, **extra), extra)


class ParseTests(unittest.TestCase):
    roster = [dict(provider="agy", model="a", effort=""), dict(provider="codex", model="b", effort="")]

    def test_overlaps_are_ordered_and_cycles_fall_back_to_parallel(self):
        rows, own = swarm.parse("说明\n" + tasks(
            task("T1", "src"), task("T2", "docs"), task("T3", "src/app.py", agent="ChatGPT"),
            task("T4", "a", ["T5"]), task("T5", "b", ["T4"]), task("T6", "../outside", ["T9", "T1"]),
            dict(id="T7", assignment="只读：核对 src", scopes=["src"]),
        ), self.roster)
        members = [r["member"] for r in rows]
        one, two, three, four, five, six, seven = members
        self.assertEqual(own, "整合并验证")
        self.assertEqual(three["dependencies"], [one["memberID"]])
        self.assertEqual(rows[2]["soft"], [one["memberID"]])
        self.assertEqual(rows[2]["prefer"], "codex")
        for member in (one, two, four, five, seven):
            self.assertEqual(member["dependencies"], [])
        self.assertEqual((six["dependencies"], six["writeScopes"]), ([one["memberID"]], []))
        self.assertEqual({m["provider"] for m in members}, {"agy", "codex"})

    def test_serialized_writers_never_form_a_cycle(self):
        rows, _ = swarm.parse(tasks(
            task("A", "x", ["C"]), task("B", "x"), task("C", "y"), task("D", ".", ["B"]), task("E", "y", ["D"]),
        ), self.roster)
        engine.subagents.crew.ancestors([r["member"] for r in rows])

    def test_unusable_answers_are_explained_and_extra_tasks_are_deferred(self):
        for answer in ("", "没有任务", "[]", '[{"host":true,"assignment":"全部自己做"}]', "[1, 2]"):
            with self.assertRaises(ValueError):
                swarm.parse(answer, self.roster)
        rows, own = swarm.parse(tasks(*(task(f"T{i}", f"f{i}") for i in range(swarm.TASKS + 2))), self.roster)
        self.assertEqual(len(rows), swarm.TASKS)
        self.assertIn("下一批", own)
        self.assertIn(f"修改 T{swarm.TASKS + 1}", own)


class PoolTests(unittest.TestCase):
    setUp = base.DelegationTests.setUp
    start = base.DelegationTests.start
    send = base.DelegationTests.send
    finish = base.DelegationTests.finish

    def pool(self, *rows, seats=("codex", "agy"), **kw):
        self.runner.plan = tasks(*rows)
        return self.send("用蜂群模式推进第二批", mode="edit", members=list(seats), **kw)

    def release(self, rec, reply="完成"):
        self.runner.frames[rec["jid"]].append(("ok", 100, [init(rec["sid"]), result(rec["sid"], reply)]))

    def test_one_stuck_task_leaves_the_other_seat_working_through_the_pool(self):
        self.runner.blocked = {"agy"}
        self.runner.answers = {"codex": {"new.txt": b"new\n"}}
        row = self.pool(*(task(f"T{i}", f"f{i}") for i in range(6)))
        self.engine.event(row["jid"], "run", lambda t: sum(
            b.get("state") == "ok" for b in t["blocks"] if b["kind"] == "subagent") == 5)
        states = [(b["provider"], b["state"]) for b in row["blocks"] if b["kind"] == "subagent"]
        self.assertEqual(states.count(("codex", "ok")), 5)
        self.assertEqual(states.count(("agy", "busy")), 1)
        self.assertEqual(sum(j["tag"] == "agy" for j in self.runner.jobs.values()), 1)
        self.runner.blocked.clear()
        cards = self.finish(row)
        self.assertEqual({c["state"] for c in cards}, {"ok"})
        self.assertTrue(row["swarm"])
        host = text(self.runner.jobs[row["jid"]]["message"])
        self.assertIn("任务池", host)
        self.assertIn("整合并验证", host)

    def test_failed_task_goes_to_another_provider_and_a_failing_seat_is_benched(self):
        original = self.runner.poll

        def poll(jid, offset):
            if self.runner.jobs[jid].get("tag") == "agy":
                return "failed", offset, []
            return original(jid, offset)

        self.runner.poll = poll
        row = self.pool(*(task(f"T{i}", f"f{i}") for i in range(5)))
        cards = self.finish(row)
        self.assertEqual({(c["provider"], c["state"]) for c in cards}, {("codex", "ok")})
        self.assertEqual(sorted(c.get("attempts", 1) for c in cards), [1, 1, 1, 2, 2])
        self.assertEqual(row["_benched"], [1])
        self.assertEqual(len(row["_retired"]), 2)
        retried = next(c for c in cards if c.get("attempts") == 2)
        self.assertIn("此前由其他成员执行", text(self.runner.jobs[retried["id"]]["message"]))
        self.engine.command(dict(op="deleteSession", sid=self.sid))
        self.engine.idle()
        self.assertEqual([p for p in self.engine.runs.iterdir()], [])

    def test_no_seat_left_ends_the_round_with_reasons(self):
        original = self.runner.poll
        self.runner.poll = lambda jid, offset: ("failed", offset, []) if self.runner.jobs[jid]["tag"] in (
            "agy", "codex") else original(jid, offset)
        row = self.pool(*(task(f"T{i}", f"f{i}") for i in range(6)))
        cards = self.finish(row)
        self.assertEqual({c["state"] for c in cards}, {"error"})
        self.assertTrue(any("连续失败" in c["detail"] for c in cards))

    def test_withdrawn_task_is_stopped_and_claimed_by_someone_else(self):
        self.runner.blocked = {"agy"}
        row = self.pool(task("T1", "a", agent="反重力"), task("T2", "b"))
        self.assertTrue(self.runner.waiting.wait(6))
        old = next(r for r in row["_children"] if self.runner.jobs.get(r["jid"], {}).get("tag") == "agy")
        jid, member = old["jid"], old["member"]["memberID"]
        self.engine.command(dict(op="crew", action="reassign", jid=row["jid"], memberID=member, requestID=uid()))
        cards = self.finish(row)
        self.assertEqual(self.runner.cancelled, {jid})
        card = next(c for c in cards if c["memberID"] == member)
        self.assertEqual((card["provider"], card["state"], card["attempts"]), ("codex", "ok", 2))
        self.assertIn("用户要求换人", card["lastFailure"])

    def test_restart_keeps_claims_and_finished_tasks(self):
        self.runner.blocked = {"agy"}
        row = self.pool(*(task(f"T{i}", f"f{i}") for i in range(4)))
        self.engine.event(row["jid"], "run", lambda t: sum(
            b.get("state") == "ok" for b in t["blocks"] if b["kind"] == "subagent") == 3)
        before = [(r["jid"], r["seat"], r["member"]["provider"]) for r in row["_children"]]
        self.engine.stop()
        self.start()
        self.engine.restore()
        self.runner.blocked.clear()
        row = self.engine.turns[row["jid"]]
        self.assertEqual({c["state"] for c in self.finish(row)}, {"ok"})
        self.assertEqual([(r["jid"], r["seat"], r["member"]["provider"]) for r in row["_children"]], before)
        self.assertEqual(len(self.runner.attempts), len(set(self.runner.attempts)))

    def test_soft_order_is_dropped_when_the_neighbour_fails_but_real_needs_are_not(self):
        original = self.runner.poll

        def poll(jid, offset):
            message = text(self.runner.jobs[jid]["message"])
            if "你的分工\n修改 T1" in message:
                return "failed", offset, []
            return original(jid, offset)

        self.runner.poll = poll
        row = self.pool(task("T1", "a"), task("T2", "a/b"), task("T3", "c", ["T1"]), seats=("codex", "agy", "grok"))
        cards = self.finish(row)
        self.assertEqual([c["state"] for c in cards], ["error", "ok", "error"])
        self.assertEqual(cards[0]["attempts"], swarm.ATTEMPTS)
        self.assertIn("前置", cards[2]["detail"])

    def test_unreadable_plan_falls_back_to_one_writer(self):
        self.runner.plan = "我需要更多信息"
        row = self.send("用蜂群模式推进第二批", mode="edit", members=["codex", "agy", "agy"])
        cards = self.finish(row)
        self.assertEqual([c["provider"] for c in cards], ["codex", "agy"])
        self.assertNotIn("swarm", row)
        self.assertIn("任务清单", row["_planError"])

    def test_route_preview_and_default_seats(self):
        self.engine.command(dict(
            op="route", ticket="t", prompt="", sid=self.sid, provider="claude", mode="edit",
            attachments=DOCS, agentPresets=[dict(provider=p, model="") for p in ("claude", "codex", "agy")],
        ))
        routing = self.engine.history[-1]["routing"]
        self.assertTrue(routing["swarm"] and routing["planning"])
        self.assertEqual(len(routing["members"]), swarm.SEATS)
        self.assertNotIn("claude", {m["provider"] for m in routing["members"]})


def entry(key, **kw):
    row = dict(
        id=key, assignment=f"实现 {key}", scopes=[f"Backend/{key.lower()}.py"], after=[], read_only=False
    )
    row.update(kw)
    return row


class SubmitPlanTests(unittest.TestCase):
    """新回合只通过 submit_plan 提交计划，不再从回答数组或文字前缀推断。"""

    def turn(self, *providers):
        seats = providers or ("codex", "agy", "claude", "grok")
        roster = [dict(provider=name, model=f"{name}-m", effort="") for name in seats]
        parent = dict(
            jid=uid(), sid=uid(), prompt="按文档并行开发", mode="edit",
            provider="codex", model="host", _seats=roster, blocks=[],
        )
        swarm.register(parent)
        self.addCleanup(swarm.forget, parent)
        return parent

    def binding(self, parent, call="call-1", **kw):
        fields = dict(
            project_id="p", session_id=parent["sid"], task_id=parent["jid"],
            attempt_id="try-1", call_id=call, role="host",
        )
        fields.update(kw)
        return fields

    def submit(self, parent, rows, host="整合、验证和待确认事项", call="call-1", **kw):
        args = dict(kind="pool", host=host, tasks=list(rows))
        return swarm.handle("submit_plan", args, self.binding(parent, call, **kw))

    def blocks(self, parent):
        parent["blocks"].extend(engine.subagents.cards(parent, parent["_children"]))
        for block in parent["blocks"]:
            block["state"] = "idle"
        return parent["blocks"]

    def records(self, parent):
        return {rec["taskID"]: rec for rec in parent["_children"]}

    def card(self, parent, rec):
        return swarm._card(parent, rec)

    def ready(self, group, outcomes):
        ids = {rec["member"]["memberID"]: rec["jid"] for rec in group}
        return [
            rec
            for rec in group
            if rec.get("seat") is None
            and rec["jid"] not in outcomes
            and all(ids[dep] in outcomes for dep in rec["member"]["dependencies"])
        ]

    def claim_ready(self, parent, group, outcomes):
        claimed = []
        for rec in self.ready(group, outcomes):
            if swarm.claim(parent, group, rec, rec["member"].get("readOnly") is True) is True:
                self.card(parent, rec)["state"] = "busy"
                claimed.append(rec)
        return claimed

    def finish(self, parent, rec, outcomes, state="ok"):
        card = self.card(parent, rec)
        card["state"] = state
        if state != "ok":
            card["detail"] = card.get("detail") or "失败"
        outcomes[rec["jid"]] = dict(phase="done", state=state)
        return outcomes[rec["jid"]]

    def test_structured_plan_keeps_read_only_flag_and_host_share(self):
        parent = self.turn()
        rows = [
            entry("T1", assignment="复核现有实现", scopes=[], read_only=True),
            entry("T2", assignment="只读：其实要写入", scopes=["Backend/a.py"]),
            entry("T3", agent="Gemini"),
        ]
        receipt = self.submit(parent, rows, host="整合并验收")
        self.assertEqual(receipt["status"], "ok")
        self.assertIsNone(receipt["error"])
        self.assertEqual(receipt["call_id"], "call-1")
        self.assertEqual([rec["taskID"] for rec in parent["_children"]], ["T1", "T2", "T3"])
        records = self.records(parent)
        self.assertIs(records["T1"]["member"]["readOnly"], True)
        self.assertEqual(records["T1"]["member"]["writeScopes"], [])
        self.assertEqual(swarm._paths(records["T1"]["member"]), [])
        self.assertIs(records["T2"]["member"]["readOnly"], False)
        self.assertEqual(records["T2"]["member"]["writeScopes"], ["Backend/a.py"])
        self.assertTrue(swarm._paths(records["T2"]["member"]))
        self.assertEqual(records["T3"].get("prefer"), "agy")
        self.assertEqual(parent["_hostShare"], "整合并验收")
        self.assertIs(swarm.submitted(parent)[0], parent["_children"])
        self.assertEqual(swarm.submitted(parent)[1], "整合并验收")
        self.assertEqual(receipt["result"]["host"], "整合并验收")
        self.assertEqual([item["id"] for item in receipt["result"]["tasks"]], ["T1", "T2", "T3"])
        self.assertEqual(
            [item["jid"] for item in receipt["result"]["tasks"]], [rec["jid"] for rec in parent["_children"]]
        )

    def test_invalid_plans_are_rejected_whole_and_leave_no_partial_plan(self):
        cases = [
            ("未知依赖", [entry("T1", after=["T9"])]),
            ("最后一公里无效", [entry("T1"), entry("T2"), entry("T3", after=["T9"])]),
            ("依赖自己", [entry("T1", after=["T1"])]),
            ("循环依赖", [entry("T1", after=["T2"]), entry("T2", after=["T1"])]),
            ("重复 id", [entry("T1"), entry("T1", scopes=["Backend/other.py"])]),
            ("绝对路径", [entry("T1", scopes=["/etc/passwd"])]),
            ("上级路径", [entry("T1", scopes=["../outside.py"])]),
            ("只读带写入范围", [entry("T1", scopes=["Backend/a.py"], read_only=True)]),
            ("未知平台", [entry("T1", agent="不存在的平台")]),
            ("没有席位", [entry("T1", agent="Grok")]),
            ("旧数组 host 行", [dict(id="T1", host=True, assignment="全部自己做", scopes=[], after=[]) ]),
            ("任务不是对象", ["T1"]),
            ("缺少 assignment", [dict(id="T1", scopes=["Backend/a.py"])]),
            ("缺少 id", [dict(assignment="实现", scopes=["Backend/a.py"])]),
            ("read_only 非布尔", [entry("T1", read_only="yes")]),
            ("scopes 不是数组", [entry("T1", scopes="Backend/a.py")]),
            ("after 类型错误", [entry("T1", after=1.5)]),
            ("多出字段", [entry("T1", owner="codex")]),
            ("超出上限", [entry(f"T{i}") for i in range(swarm.TASKS + 1)]),
        ]
        for label, rows in cases:
            with self.subTest(label):
                parent = self.turn("codex", "agy")
                receipt = self.submit(parent, rows)
                self.assertEqual(receipt["status"], "error", label)
                self.assertTrue(receipt["error"])
                self.assertNotIn("_children", parent)
                self.assertNotIn("_hostShare", parent)
                self.assertNotIn("_plan", parent)
                self.assertEqual(receipt["call_id"], "call-1")
                self.assertTrue(parent.get("_planError"))
                self.assertIsNone(swarm.submitted(parent))

        parent = self.turn("codex", "agy")
        for label, args in (
            ("kind 不是 pool", dict(kind="fixed", host="h", tasks=[entry("T1")])),
            ("缺少 host", dict(kind="pool", tasks=[entry("T1")])),
            ("host 为空", dict(kind="pool", host="  ", tasks=[entry("T1")])),
            ("tasks 为空", dict(kind="pool", host="h", tasks=[])),
            ("tasks 不是数组", dict(kind="pool", host="h", tasks=entry("T1"))),
            ("多出字段", dict(kind="pool", host="h", tasks=[entry("T1")], mode="ask")),
        ):
            with self.subTest(label):
                receipt = swarm.handle("submit_plan", args, self.binding(parent))
                self.assertEqual(receipt["status"], "error", label)
                self.assertNotIn("_children", parent)

        good = self.submit(parent, [entry("T1"), entry("T2", after=["T1"])], call="call-2")
        self.assertEqual(good["status"], "ok")
        self.assertNotIn("_planError", parent)

    def test_duplicate_submission_never_adds_members_or_replaces_plan(self):
        parent = self.turn()
        rows = [entry("T1"), entry("T2", after=["T1"])]
        saved = []
        first = self.submit(parent, rows, call="call-1", save=lambda: saved.append("save"))
        self.assertEqual(first["status"], "ok")
        self.assertEqual(saved, ["save"])
        jids = [rec["jid"] for rec in parent["_children"]]

        replay = self.submit(parent, rows, call="call-1", save=lambda: saved.append("again"))
        self.assertEqual(replay["status"], "duplicate")
        self.assertEqual(replay["result"], first["result"])
        self.assertIsNone(replay["error"])
        self.assertEqual([rec["jid"] for rec in parent["_children"]], jids)
        self.assertEqual(saved, ["save"])

        clash = self.submit(parent, [entry("T1", assignment="换一份")], call="call-1")
        self.assertEqual(clash["status"], "error")
        self.assertIn("调用 ID", clash["error"])
        self.assertEqual([rec["jid"] for rec in parent["_children"]], jids)

        again = self.submit(parent, rows, call="call-2")
        self.assertEqual(again["status"], "duplicate")
        self.assertEqual(again["result"], first["result"])
        self.assertEqual([rec["jid"] for rec in parent["_children"]], jids)

        alter = self.submit(parent, rows + [entry("T3")], call="call-3")
        self.assertEqual(alter["status"], "error")
        self.assertIn("不能替换", alter["error"])
        self.assertEqual([rec["jid"] for rec in parent["_children"]], jids)

    def test_only_the_bound_host_can_submit(self):
        parent = self.turn()
        rows = [entry("T1")]
        args = dict(kind="pool", host="h", tasks=rows)
        for label, binding in (
            ("worker", self.binding(parent, role="worker")),
            ("other session", self.binding(parent, session_id="another-session")),
            ("unknown turn", self.binding(parent, task_id=uid())),
            ("no task", {k: v for k, v in self.binding(parent).items() if k != "task_id"}),
        ):
            with self.subTest(label):
                receipt = swarm.handle("submit_plan", args, binding)
                self.assertEqual(receipt["status"], "error", label)
                self.assertNotIn("_children", parent)

        action = swarm.handle("propose_team", args, self.binding(parent))
        self.assertEqual(action["status"], "error")
        self.assertIn("submit_plan", action["error"])

        literal = swarm.handle("submit_plan", rows, self.binding(parent))
        self.assertEqual(literal["status"], "error")
        self.assertNotIn("_children", parent)

        stopped = self.turn()
        stopped["_stopped"] = True
        receipt = self.submit(stopped, rows)
        self.assertEqual(receipt["status"], "cancelled")
        self.assertNotIn("_children", stopped)

        attached = self.turn()
        receipt = swarm.handle("submit_plan", args, dict(call_id="call-x", role="host", turn=attached))
        self.assertEqual(receipt["status"], "ok")
        self.assertTrue(attached["_children"])

    def test_independent_tasks_are_ready_together_and_overlaps_queue(self):
        parent = self.turn("codex", "agy")
        rows = [
            entry("T1", scopes=["Backend/shared.py"]),
            entry("T2"),
            entry("T3", scopes=["Backend/shared.py"]),
            entry("T4", after=["T2"]),
            entry("T5", assignment="复核现有实现", scopes=[], read_only=True),
        ]
        receipt = self.submit(parent, rows)
        self.assertEqual(receipt["status"], "ok")
        self.blocks(parent)
        records = self.records(parent)
        self.assertEqual(records["T1"]["member"]["dependencies"], [])
        self.assertEqual(records["T2"]["member"]["dependencies"], [])
        self.assertEqual(records["T5"]["member"]["dependencies"], [])
        self.assertIn(records["T1"]["member"]["memberID"], records["T3"]["member"]["dependencies"])
        self.assertIn(records["T1"]["member"]["memberID"], records["T3"].get("soft", []))
        self.assertEqual(records["T4"]["member"]["dependencies"], [records["T2"]["member"]["memberID"]])
        self.assertTrue(any("T3" in note and "T1" in note for note in receipt["result"]["warnings"]))
        self.assertEqual(receipt["result"]["warnings"][0].count("重叠"), 1)

        outcomes = {}
        ready = {rec["taskID"] for rec in self.ready(parent["_children"], outcomes)}
        self.assertEqual(ready, {"T1", "T2", "T5"})
        self.finish(parent, records["T1"], outcomes)
        ready = {rec["taskID"] for rec in self.ready(parent["_children"], outcomes)}
        self.assertEqual(ready, {"T2", "T3", "T5"})
        self.finish(parent, records["T2"], outcomes)
        ready = {rec["taskID"] for rec in self.ready(parent["_children"], outcomes)}
        self.assertEqual(ready, {"T3", "T4", "T5"})

    def test_four_seats_keep_claiming_back_to_back(self):
        parent = self.turn("codex", "agy", "claude", "grok")
        rows = [entry(f"T{i}") for i in range(1, 9)]
        self.assertEqual(self.submit(parent, rows)["status"], "ok")
        self.blocks(parent)
        group, outcomes = parent["_children"], {}
        first = self.claim_ready(parent, group, outcomes)
        self.assertEqual([rec["taskID"] for rec in first], ["T1", "T2", "T3", "T4"])
        self.assertEqual([rec["seat"] for rec in first], [0, 1, 2, 3])
        self.assertEqual(self.claim_ready(parent, group, outcomes), [])
        self.assertTrue(all(self.card(parent, rec)["crewStatus"] == swarm.UNCLAIMED for rec in group[4:]))
        for index, rec in enumerate(first):
            self.finish(parent, rec, outcomes)
            claimed = self.claim_ready(parent, group, outcomes)
            self.assertEqual([item["taskID"] for item in claimed], [f"T{index + 5}"])
            self.assertEqual([item["seat"] for item in claimed], [index])
        self.assertEqual([rec["seat"] for rec in group[4:]], [0, 1, 2, 3])

    def test_all_29_document_scopes_can_be_claimed_without_waiting_for_o01(self):
        import re
        from pathlib import Path
        todo = (Path(__file__).resolve().parents[1] / "docs/Orchestration-TODO.md").read_text()
        rows = [entry(key, scopes=re.findall(r"`([^`]+)`", scope)) for key, scope in
                re.findall(r"^\| \[[ x]\] (O\d\d[a-z]) \| [^|]+ \| (.+) \|$", todo, re.M)]
        self.assertEqual(len(rows), 29)
        self.assertTrue(all(row["scopes"] for row in rows))
        for count in (4, 11):
            parent = self.turn(*(["agy", "deepseek"] * 6)[:count])
            self.assertEqual(self.submit(parent, rows)["status"], "ok")
            self.blocks(parent)
            group, outcomes = parent["_children"], {}
            self.assertEqual(len(self.ready(group, outcomes)), 29)
            first = self.claim_ready(parent, group, outcomes)
            self.assertEqual(len(first), count)
            claimed = list(first)
            while len(outcomes) < len(rows):
                busy = [r for r in claimed if r["jid"] not in outcomes]
                self.assertTrue(busy)
                self.finish(parent, busy[-1], outcomes)
                claimed.extend(self.claim_ready(parent, group, outcomes))
            self.assertEqual(len(claimed), 29)
            self.assertEqual(len({r["taskID"] for r in claimed}), 29)

    def test_eleven_seats_share_one_pool(self):
        seats = ["codex"] * 3 + ["agy"] * 2 + ["claude"] * 2 + ["grok"] * 2 + ["deepseek"] * 2
        parent = self.turn(*seats)
        rows = [entry(f"T{i:02d}") for i in range(1, 12)] + [
            entry("T12"),
            entry("T13", after=["T01"]),
            entry("T14", after=["T03", "T05"]),
            entry("T15", after=["T13"]),
        ]
        self.assertEqual(self.submit(parent, rows, host="整合并验证")["status"], "ok")
        self.blocks(parent)
        group, outcomes, order, peak = parent["_children"], {}, [], 0
        claimed = self.claim_ready(parent, group, outcomes)
        self.assertEqual([rec["taskID"] for rec in claimed], [f"T{i:02d}" for i in range(1, 12)])
        self.assertEqual([rec["seat"] for rec in claimed], list(range(len(seats))))
        order.extend(rec["taskID"] for rec in claimed)
        self.assertEqual(self.claim_ready(parent, group, outcomes), [])
        while len(outcomes) < len(group):
            busy = [rec for rec in group if rec.get("seat") is not None and rec["jid"] not in outcomes]
            peak = max(peak, len(busy))
            self.assertTrue(busy)
            self.finish(parent, busy[0], outcomes)
            fresh = self.claim_ready(parent, group, outcomes)
            order.extend(rec["taskID"] for rec in fresh)
        self.assertEqual(peak, len(seats))
        self.assertEqual(len({rec["seat"] for rec in group}), len(seats))
        self.assertEqual(sorted(order), sorted(row["id"] for row in rows))
        self.assertEqual(len(order), len(set(order)))
        self.assertLess(order.index("T01"), order.index("T13"))
        self.assertLess(order.index("T13"), order.index("T15"))
        self.assertLess(order.index("T05"), order.index("T14"))

    def test_failed_task_is_recycled_and_dependants_wait(self):
        parent = self.turn("codex", "agy")
        rows = [entry("T1", agent="ChatGPT"), entry("T2"), entry("T3", after=["T1"])]
        self.assertEqual(self.submit(parent, rows)["status"], "ok")
        self.blocks(parent)
        group, outcomes, launched = parent["_children"], {}, set()
        records = self.records(parent)
        self.assertEqual([rec["taskID"] for rec in self.claim_ready(parent, group, outcomes)], ["T1", "T2"])
        self.assertEqual(parent["_seats"][records["T1"]["seat"]]["provider"], "codex")
        self.assertEqual(self.ready(group, outcomes), [])

        card = self.card(parent, records["T1"])
        card.update(state="error", detail="命令失败", attempts=1)
        outcomes[records["T1"]["jid"]] = dict(phase="done")
        launched.add(records["T1"]["jid"])
        old = records["T1"]["jid"]
        self.assertTrue(swarm.recycle(parent, group, launched, outcomes, False))
        rec = records["T1"]
        self.assertNotEqual(rec["jid"], old)
        self.assertIsNone(rec.get("seat"))
        self.assertEqual(rec.get("avoid"), ["codex"])
        self.assertIn("命令失败", rec.get("handover", ""))
        self.assertIn("命令失败", swarm.handover(rec))
        self.assertEqual(outcomes, {})
        self.assertEqual([retired["jid"] for retired in parent["_retired"]], [old])
        self.assertEqual(self.card(parent, rec)["id"], rec["jid"])
        self.assertEqual(self.ready(group, outcomes), [rec])
        self.assertEqual(self.claim_ready(parent, group, outcomes), [])

        self.finish(parent, records["T2"], outcomes)
        again = self.claim_ready(parent, group, outcomes)
        self.assertEqual([item["taskID"] for item in again], ["T1"])
        self.assertEqual(again[0]["seat"], 1)
        self.assertEqual(again[0]["member"]["provider"], "agy")
        self.assertEqual(self.ready(group, outcomes), [])

        self.finish(parent, rec, outcomes)
        last = self.claim_ready(parent, group, outcomes)
        self.assertEqual([item["taskID"] for item in last], ["T3"])
        self.assertEqual(last[0]["member"]["dependencies"], [records["T1"]["member"]["memberID"]])
        self.finish(parent, last[0], outcomes)
        self.assertEqual(len(outcomes), len(group))

    def test_structured_plan_survives_checkpoint_round_trip(self):
        parent = self.turn("codex", "agy")
        rows = [entry("T1"), entry("T2", after=["T1"]), entry("T3")]
        self.assertEqual(self.submit(parent, rows)["status"], "ok")
        saved = json.loads(json.dumps(parent, ensure_ascii=False))
        swarm.register(saved)
        self.addCleanup(swarm.forget, saved)
        children, host = swarm.submitted(saved)
        self.assertEqual([rec["taskID"] for rec in children], ["T1", "T2", "T3"])
        self.assertEqual(host, "整合、验证和待确认事项")
        self.assertEqual(saved["_plan"]["result"], parent["_plan"]["result"])
        self.blocks(saved)
        group, outcomes = saved["_children"], {}
        self.assertEqual([rec["taskID"] for rec in self.claim_ready(saved, group, outcomes)], ["T1", "T3"])
        self.finish(saved, group[0], outcomes)
        self.assertEqual([rec["taskID"] for rec in self.claim_ready(saved, group, outcomes)], ["T2"])
        replay = self.submit(saved, rows, call="call-1")
        self.assertEqual(replay["status"], "duplicate")
        self.assertEqual(replay["result"], saved["_plan"]["result"])

    def test_answer_text_never_becomes_a_plan(self):
        parent = self.turn()
        answer = json.dumps(
            [dict(id="T1", assignment="只读：检查现有实现", scopes=["Backend/a.py"])], ensure_ascii=False
        )
        self.assertIn("只读：", answer)
        self.assertIsNone(swarm.submitted(parent))
        self.assertNotIn("_children", parent)
        literal = swarm.handle("submit_plan", answer, self.binding(parent))
        self.assertEqual(literal["status"], "error")
        self.assertNotIn("_children", parent)
        unbound = swarm.handle("submit_plan", dict(kind="pool", host="h", tasks=[entry("T1")]))
        self.assertEqual(unbound["status"], "error")
        self.assertNotIn("_children", parent)
        self.assertEqual(self.submit(parent, [entry("T1")], call="call-2")["status"], "ok")
        self.assertIsNotNone(swarm.submitted(parent))
        self.assertEqual(self.submit(parent, [entry("T1")], call="call-1")["status"], "error")

    def test_old_queue_records_still_resume_without_text_inference(self):
        roster = [dict(provider="codex", model="a", effort=""), dict(provider="agy", model="b", effort="")]
        legacy = json.dumps(
            [
                dict(id="T1", assignment="只读：复核现有实现", scopes=["Backend/a.py"]),
                dict(id="T2", assignment="修改乙", scopes=["Backend/b.py"], after=["T1"]),
                dict(id="T3", assignment="修改丙", scopes=["Backend/c.py"]),
                dict(id="T4", assignment="修改丙的另一半", scopes=["Backend/c.py"]),
            ],
            ensure_ascii=False,
        )
        records, host = swarm.parse(legacy, roster)
        parent = dict(
            jid=uid(), sid=uid(), prompt="旧队列", mode="edit", provider="codex", model="host",
            _seats=roster, blocks=[], _children=records, _hostShare=host,
        )
        swarm.register(parent)
        self.addCleanup(swarm.forget, parent)
        restored = json.loads(json.dumps(parent, ensure_ascii=False))
        swarm.register(restored)
        self.addCleanup(swarm.forget, restored)
        self.assertIsNone(swarm.submitted(restored))
        self.blocks(restored)
        group = restored["_children"]
        self.assertNotIn("readOnly", group[0]["member"])
        self.assertEqual(swarm._paths(group[0]["member"]), [])
        self.assertTrue(swarm._paths(group[1]["member"]))
        self.assertIn(group[2]["member"]["memberID"], group[3].get("soft", []))

        receipt = self.submit(restored, [entry("T9")])
        self.assertEqual(receipt["status"], "error")
        self.assertIn("旧队列", receipt["error"])
        self.assertEqual(restored["_children"], group)

        outcomes = {}
        first = self.claim_ready(restored, group, outcomes)
        self.assertEqual(first, [group[0], group[2]])
        self.assertIn(group[0]["seat"], (0, 1))
        self.finish(restored, group[0], outcomes)
        following = self.claim_ready(restored, group, outcomes)
        self.assertEqual(following, [group[1]])
        self.assertTrue(swarm.relax(restored, group[3], {group[2]["member"]["memberID"]}))
        self.assertEqual(group[3]["member"]["dependencies"], [])
        self.assertEqual(self.card(restored, group[3])["dependencies"], [])
        self.assertEqual(swarm.handover(group[0]), "")
        self.assertIn("仅用于旧队列", swarm.parse.__doc__ or "")


if __name__ == "__main__":
    unittest.main()
