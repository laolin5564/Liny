"""A member's live steps reach its card without entering the host's context."""

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_subagents as fixture
from test_engine import uid

import crew_feed
import frames
import subagents


def say(key, body):
    return frames.block(key, "text", body)


class FeedTests(unittest.TestCase):
    def test_bounded_to_recent_visible_steps_in_order(self):
        blocks = [say(i, f"第 {i} 条") for i in range(20)]
        blocks += [say("blank", "  "), frames.block("s", "steer", "引导")]
        blocks.append(frames.block("t", "tool", "ls", "Bash", "ok", "x" * 5000) | {"outputID": "a" * 32})
        card = {}
        self.assertTrue(crew_feed.attach(card, dict(blocks=blocks)))
        self.assertEqual([b["id"] for b in card["updates"]], [str(i) for i in range(9, 20)] + ["t"])
        self.assertEqual(card["earlierUpdates"], 9)
        self.assertLess(len(card["updates"][-1]["detail"]), 900)
        self.assertEqual(card["updates"][-1]["outputID"], "a" * 32)
        stamp = card["updatedAt"]
        self.assertFalse(crew_feed.attach(card, dict(blocks=blocks)))
        self.assertEqual(card["updatedAt"], stamp)
        crew_feed.clear(card)
        self.assertEqual(card, {})

    def test_retry_retracts_last_visible_step_and_pushes_only_once(self):
        card = frames.block("child", "subagent", state="busy")
        original = card.copy()
        parent = dict(blocks=[card])
        child = dict(provider="deepseek", blocks=[
            say("deepseek-1/0", "未完成"), frames.block("s", "steer", "引导"),
        ])
        jobs = {"child": child}
        self.assertTrue(crew_feed.refresh(parent, jobs))
        frames.reduce_frame(child, dict(type="system", subtype="deepseek_retry", session_id="deepseek-1"))
        self.assertTrue(crew_feed.refresh(parent, jobs))
        self.assertEqual(card, original)
        self.assertFalse(crew_feed.refresh(parent, jobs))

    def test_retracted_earlier_step_changes_count_without_reordering_recent_steps(self):
        recent = [say(i, "相同内容") for i in range(crew_feed.LIMIT)]
        child = dict(provider="deepseek", blocks=[say("deepseek-1/0", "旧内容"), *recent])
        card = {}
        self.assertTrue(crew_feed.attach(card, child))
        self.assertEqual(card["earlierUpdates"], 1)
        frames.reduce_frame(child, dict(type="system", subtype="deepseek_retry", session_id="deepseek-1"))
        self.assertTrue(crew_feed.attach(card, child))
        self.assertEqual(card["earlierUpdates"], 0)
        self.assertEqual(card["updates"], recent)
        self.assertFalse(crew_feed.attach(card, child))

    def test_long_message_keeps_its_end_and_reopens_a_cut_fence(self):
        body = "开头\n```text\n" + "一行内容\n" * 3000 + "```\n结尾"
        shown = crew_feed._tail(body, 1600)
        self.assertTrue(shown.endswith("结尾"))
        self.assertNotIn("开头", shown)
        self.assertEqual(shown.count("```"), 2)
        self.assertLess(len(shown), 1700)


class LiveFeedTests(unittest.TestCase):
    # Borrow the engine fixture without inheriting and rerunning its cases.
    setUp = fixture.DelegationTests.setUp
    start = fixture.DelegationTests.start
    send = fixture.DelegationTests.send
    finish = fixture.DelegationTests.finish

    def test_card_follows_the_member_and_clears_after_its_reply(self):
        self.runner.blocked = {"agy", "grok"}
        row = self.send(members=[dict(provider="agy", memberID=uid()), "grok"])
        self.engine.event(
            row["jid"], "run",
            lambda t: len(t["blocks"]) == 2 and all(b.get("crewStatus") == "执行中" for b in t["blocks"]),
        )
        first, second = [r["jid"] for r in row["_children"]]

        def message(key, *content):
            return dict(type="assistant", message=dict(id=key, content=list(content)))

        self.runner.frames[first].append(("running", 10, [
            message("m1", dict(type="text", text="正在读取样例。")),
            message("m2", dict(type="tool_use", id="t1", name="Read", input=dict(file_path="one.txt"))),
        ]))
        self.engine.event(
            row["jid"], "run",
            lambda t: [b["body"] for b in t["blocks"][0].get("updates", [])] == ["正在读取样例。", "one.txt"],
        )
        cards = [b for b in row["blocks"] if b["kind"] == "subagent"]
        self.assertEqual(cards[0]["updates"][1]["state"], "busy")
        self.assertNotIn("updates", cards[1])
        self.assertNotIn("正在读取样例", subagents.summary(row))

        self.engine.command(dict(op="cancelMember", jid=row["jid"], member=first))
        self.engine.event(row["jid"], "run", lambda t: t["blocks"][0]["state"] == "stopped")
        self.assertEqual(cards[0]["updates"][0]["body"], "正在读取样例。")
        self.assertNotEqual(cards[0]["updates"][1]["state"], "busy")

        self.runner.frames[second].append(("running", 10, [
            message("m3", dict(type="text", text="快好了。")),
        ]))
        self.engine.event(row["jid"], "run", lambda t: t["blocks"][1].get("updates"))
        self.runner.blocked.clear()
        self.finish(row)
        self.assertEqual(cards[1]["state"], "ok")
        self.assertNotIn("updates", cards[1])
