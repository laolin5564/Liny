"""Offline requests only. Provider IDs and preferences are synthetic fixtures."""

from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
from agent_routing import has_intent, lead, plan, requested_count, wants_plan


CATALOG = {
    "claude": ["claude-opus-5-6", "claude-sonnet-5-6"],
    "codex": ["gpt-5.4", "gpt-5.4-mini"],
    "agy": ["gemini-4-neon-high"],
    "grok": ["grok-build"],
    "deepseek": ["deepseek-v4-pro", "deepseek-flash"],
}
PRESETS = [
    dict(provider=p, model=ids[0], effort="high", assignment="")
    for p, ids in CATALOG.items()
]
PRESETS[1]["codexAccess"] = "ask"


class RoutingTests(unittest.TestCase):
    def route(self, text, host="deepseek", enabled=None, previous=()):
        active = set(CATALOG) if enabled is None else enabled
        rows = plan(
            text,
            host,
            CATALOG[host][0],
            active,
            [p.copy() for p in PRESETS if p["provider"] in active],
            {p: ids for p, ids in CATALOG.items() if p in active},
            list(previous),
        )
        if rows:
            self.assertTrue(has_intent(text), text)
        return rows

    def test_counted_launch_uses_enabled_presets_and_keeps_a_final_reviewer(self):
        prompt = "请优化样例，要求你开128个子agent全面执行。每一轮结束以后让Claude来调整接下来的方向"
        team = self.route(prompt, host="codex", enabled={"codex", "claude", "agy", "deepseek"})
        self.assertEqual(requested_count(prompt), 128)
        self.assertEqual(len(team), 128)
        self.assertEqual([m["provider"] for m in team[:-1]], ["agy", "deepseek"] * 63 + ["agy"])
        self.assertEqual(team[0]["model"], CATALOG["agy"][0])
        self.assertEqual(team[-1]["provider"], "claude")
        self.assertEqual(team[-1]["assignment"], "只读：调整接下来的方向")
        self.assertEqual(team[-1]["dependencies"], [m["memberID"] for m in team[:-1]])
        self.assertEqual(len(set(team[-1]["dependencies"])), 127)
        team[0]["assignment"] = "仅修改第一位"
        self.assertEqual(team[2]["assignment"], "")

    def test_counted_launch_distinguishes_explicit_invites_and_descriptions(self):
        for text in ("开 12 个子智能体审核代码", "启动12个 sub-agents 并行", "开12个子 Agent"):
            with self.subTest(text=text):
                team = self.route(text + "，排除 Gemini", enabled={"codex", "agy", "deepseek"})
                self.assertEqual([m["provider"] for m in team], ["codex"] * 12)
                self.assertTrue(all(m["codexAccess"] == "ask" for m in team))
        self.assertEqual(self.route("开128个子agent", enabled={"deepseek"}), [])
        self.assertEqual(self.route("开12个子agent，请 GPT 补测试")[0]["assignment"], "补测试")
        self.assertEqual(len(self.route("开12个子agent，请 GPT 补测试")), 1)
        for text in ("开128个子agent？", "不要开128个子agent", "开128个子agent的按钮在哪",
                     "解释一下「开128个子agent」", "开128个子agent会卡吗", "支持同时开128个子agent",
                     "开128个子agent的功能需要优化", "这 128 个子agent 做了什么", "开0个子agent"):
            with self.subTest(text=text):
                self.assertEqual(self.route(text), [])
                self.assertIsNone(requested_count(text))

    def test_direct_questions_and_aliases(self):
        for question in (
            "问问GPT",
            "问问 gpt，这个项目是干啥的",
            "让它去问一下GPT",
            "你能不能帮我问问 ChatGPT",
            "我想听听 ChatGPT 的看法。",
            "再问问 GPT",
            "去问一下 GPT",
            "请教 Codex",
            "问问 Chat GPT",
            "@gPt",
            "ask GPT",
        ):
            with self.subTest(question=question):
                self.assertEqual(self.route(question), [PRESETS[1]])
        for name, provider in (
            ("Claude Code", "claude"),
            ("Gemini", "agy"),
            ("反重力", "agy"),
            ("Antigravity", "agy"),
            ("Grok", "grok"),
            ("GrokBuild", "grok"),
            ("深度求索", "deepseek"),
            ("DeepSeek", "deepseek"),
        ):
            with self.subTest(name=name):
                [target] = self.route("@" + name + " 看一下", host="codex")
                self.assertEqual(target["provider"], provider)

    def test_assignments_and_shared_tasks(self):
        for question in (
            "让Claude写代码，GPT补测试，Gemini看界面，你来汇总",
            "@Claude 写代码 @GPT 补测试 @Gemini 看界面",
            "让 Claude、GPT、Gemini 分别负责写代码、补测试、看界面",
            "请让 Claude 写代码 GPT 补测试 Gemini 看界面",
        ):
            with self.subTest(question=question):
                self.assertEqual(
                    [(m["provider"], m["assignment"]) for m in self.route(question)],
                    [("claude", "写代码"), ("codex", "补测试"), ("agy", "看界面")],
                )
        for question, expected in (
            ("GPT 和 Gemini 一起看看", ["codex", "agy"]),
            ("让 Claude 和 GPT 分别审查，你来总结", ["claude", "codex"]),
            ("让Claude，GPT，Gemini一起检查", ["claude", "codex", "agy"]),
            ("让 GPT 比较 Claude 和 Gemini", ["codex"]),
            ("问问 GPT 和 Codex", ["codex"]),
            ("不用问 GPT，只请 Claude 审查", ["claude"]),
        ):
            self.assertEqual([m["provider"] for m in self.route(question)], expected)

    def test_wildcards_and_disabled_names(self):
        active = {"deepseek", "claude", "agy"}
        for question in (
            "让其他几个模型同时去干活",
            "请所有模型评审",
            "你来分工，让其他几个模型同时去干活",
            "请所有启用的模型一起干活",
            "请所有已启用的智能体一起看看",
        ):
            with self.subTest(question=question):
                rows = self.route(question, enabled=active)
                self.assertEqual([m["provider"] for m in rows], ["claude", "agy"])
        [target] = self.route("请所有模型评审，Gemini 除外", enabled=active)
        self.assertEqual(target["provider"], "claude")
        [disabled] = self.route("问问 GPT", enabled=active)
        self.assertEqual(
            disabled, dict(provider="codex", model="", effort="", assignment="")
        )

    def test_specific_models_and_self_exclusion(self):
        for host, question, model in (
            ("codex", "请 GPT 5.4 mini 补测试", "gpt-5.4-mini"),
            ("codex", "问问 gpt-5.4 和 gpt-5.4-mini", "gpt-5.4-mini"),
            ("claude", "让 Claude Sonnet 5.6 看看", "claude-sonnet-5-6"),
            ("claude", "请 Sonnet 审查", "claude-sonnet-5-6"),
            ("deepseek", "@DeepSeek-Flash", "deepseek-flash"),
        ):
            with self.subTest(question=question):
                [target] = self.route(question, host=host)
                self.assertEqual((target["provider"], target["model"]), (host, model))
        self.assertEqual(self.route("问问 Claude 和 Opus", host="claude"), [])
        self.assertEqual(self.route("@gpt-unknown"), [])
        both = self.route("问问 GPT-5.4 和 GPT-5.4-mini")
        self.assertEqual([m["model"] for m in both], CATALOG["codex"])
        [mini] = self.route("排除 GPT-5.4，请 GPT-5.4-mini 评审")
        self.assertEqual(mini["model"], "gpt-5.4-mini")

    def test_distinct_model_ids_with_the_same_spoken_alias(self):
        models = ["org/demo-1", "org/demo1", "org/Demo1"]
        catalog = {"codex": models}
        presets = [dict(provider="codex", model=models[0])]

        def route(text, host="deepseek", current=""):
            rows = plan(text, host, current, set(catalog), presets, catalog, [])
            return [m["model"] for m in rows]

        self.assertEqual(route("请 @org/demo1 检查覆盖率"), [models[1]])
        self.assertEqual(route("请 @ORG/DEMO-1 检查"), [models[0]])
        self.assertEqual(route("问问 org/demo-1 和 org/demo1 和 org/Demo1 和 org/demo1"), models)
        self.assertEqual(route("排除 org/demo1，请 org/demo-1 评审"), [models[0]])
        self.assertEqual(route("请 @org/demo1 检查", "codex", models[0]), [models[1]])
        self.assertEqual(route("请 @org/demo1 检查", "codex", models[1]), [])
        self.assertEqual(route("@org/demo_1 检查"), [])
        self.assertEqual(route("你来分工，不用 @org/demo_1"), [])
        text = "由 org/demo1 牵头"
        self.assertEqual(lead(text, "codex", models[0], presets, catalog)["model"], models[1])
        self.assertIsNone(lead(text, "codex", models[1], presets, catalog))

    def test_routing_cache_tracks_in_place_changes_to_catalog_and_defaults(self):
        catalog = {"codex": ["org/alpha-5"]}
        presets = [dict(provider="codex", model="org/base")]

        def leader(name):
            row = lead(f"由 {name} 牵头", "deepseek", "", presets, catalog)
            return row and row["model"]

        self.assertEqual(leader("ORG/alpha5"), "org/alpha-5")
        catalog["codex"][0] = "org/alpha5"
        self.assertEqual(leader("org/alpha5"), "org/alpha5")
        self.assertEqual(leader("codex"), "org/base")
        presets[0]["model"] = "org/next"
        self.assertEqual(leader("codex"), "org/next")
        self.assertIsNone(leader("org/base"))
        catalog["codex"].clear()
        self.assertIsNone(leader("org/alpha5"))

    def test_large_catalog_prefilter_preserves_exact_ids_and_ambiguous_aliases(self):
        names = ["org/Atlas-1", "org/Atlas1", "mix-5.4-mini", "私有-模型", "task-K"]
        catalog = {"codex": names + [f"vendor/m-{i:04d}" for i in range(180)]}
        presets = [dict(provider="codex", model=names[0])]

        def pick(text):
            row = lead(f"由 {text} 牵头", "deepseek", "", presets, catalog)
            return row and row["model"]

        self.assertEqual(pick("vendor/m-0179"), "vendor/m-0179")
        self.assertEqual(pick("MIX 5.4 mini"), "mix-5.4-mini")
        self.assertEqual(pick("私有模型"), "私有-模型")
        self.assertEqual(pick("taſk-K"), "task-K")
        self.assertEqual(pick("org/Atlas1"), "org/Atlas1")
        self.assertIsNone(pick("org/Atlas_1"))
        self.assertEqual(pick("codex"), "org/Atlas-1")
        for length in (1, 4100):
            text = "请 @vendor/m-0179 看看，@mix54mini 检查 " + "文" * length
            rows = plan(text, "deepseek", "", set(catalog), presets, catalog, [])
            self.assertEqual([m["model"] for m in rows], ["vendor/m-0179", "mix-5.4-mini"])
        catalog["codex"][-1] = "vendor/fresh"
        self.assertIsNone(pick("vendor/m-0179"))
        self.assertEqual(pick("vendor/fresh"), "vendor/fresh")

    def test_automatic_planning_honors_exclusions_and_named_rosters(self):
        enabled = {"deepseek", "codex", "agy", "claude"}
        for text, providers in (
            ("你来分工", ["claude", "codex", "agy"]),
            ("找合适的模型来帮忙", ["claude", "codex", "agy"]),
            ("请你自动分配任务", ["claude", "codex", "agy"]),
            ("除了 Claude，你来分工", ["codex", "agy"]),
            ("你来分工，排除 ChatGPT", ["claude", "agy"]),
            ("你来分工，不要让 Gemini 和 GPT 参加", ["claude"]),
            ("你来分工，Claude 和 GPT", ["claude", "codex"]),
            ("你来分工，请 GPT 补测试", ["codex"]),
            ("你来分工：Claude 和 GPT", ["claude", "codex"]),
            ("你来分工，不用其他模型", []),
            ("你来分工，@unknown", []),
            ("你来分工，只请 DeepSeek 看看", []),
            ("你来分工，@Grok", ["grok"]),
        ):
            with self.subTest(text=text):
                self.assertTrue(wants_plan(text))
                rows = self.route(text, enabled=enabled)
                self.assertEqual([m["provider"] for m in rows], providers)

    def test_only_explicit_work_distribution_starts_a_planner(self):
        for text in (
            "我不想自动分配任务",
            "> 你来分工\n这句话是什么意思？",
            "你安排",
            "自动分配任务是怎么工作的？",
            "自行选择",
            "这段代码怎么自动分配任务？",
            "你安排下周的会议",
            "不要让你来分工",
            "解释一下「找合适的模型来帮忙」",
            "你来分工是什么意思",
        ):
            with self.subTest(text=text):
                self.assertFalse(wants_plan(text))
                self.assertFalse(has_intent(text))
                self.assertFalse(self.route(text))
        self.assertFalse(wants_plan("让 Claude 和 GPT 分别审查，你来总结"))

    def test_follow_up_requires_clear_current_request_and_target(self):
        earlier = dict(PRESETS[1], assignment="旧的问题", model="gpt-5.4-mini")
        rows = self.route("再问问它，依据呢？", previous=[earlier])
        self.assertEqual(rows, [dict(earlier, assignment="")])
        self.assertFalse(self.route("再问问它"))
        self.assertFalse(self.route("再问问它", previous=PRESETS[:2]))
        self.assertEqual(self.route("再问问它们", previous=PRESETS[:2]), PRESETS[:2])
        self.assertFalse(self.route("继续", previous=[earlier]))
        self.assertFalse(self.route("它刚才说了什么？", previous=[earlier]))

    def test_pronoun_resolves_distinct_participants_even_on_the_host_model(self):
        previous = [
            dict(PRESETS[1], memberID=c * 32, followUpJID=j * 32, assignment="旧分工 " + c)
            for c, j in [("1", "a"), ("2", "b")]
        ]
        rows = self.route("再问问它们", host="codex", previous=previous)
        self.assertEqual(rows, [dict(m, assignment="") for m in previous])
        self.assertFalse(self.route("再问问它", host="codex", previous=previous))
        self.assertFalse(self.route("不要再问问它们", previous=previous))

    def test_ordinary_mentions_negation_and_quotations_are_not_requests(self):
        for text in (
            "别问 GPT，你自己看看",
            "不要去问问 ChatGPT",
            "请问 GPT 是什么？",
            "这个项目用了 ChatGPT 吗？",
            "检查 mygpt-server 的配置",
            "GPT 和 Gemini 谁强？",
            "GPT 写的代码有问题",
            "Gemini 看起来不错",
            "前面你已经问过 Claude",
            "我想知道怎么让GPT帮我干活",
            "请比较 Claude 和 Gemini",
            "所有模型都有哪些？",
            "解释一下“问问 GPT，这个项目是干啥的”",
            "把 `问问 gpt` 翻译成英语",
            "这是个示例：『请所有模型评审』",
            "> 问问GPT\n继续上面的工作",
            "```plain\n@Claude 请补测试\n```",
            "someone@gpt.example",
            "不要 @GPT",
        ):
            with self.subTest(text=text):
                self.assertFalse(self.route(text, previous=PRESETS[:1]))
                self.assertFalse(has_intent(text))

    def test_team_words_invite_named_members_and_leave_the_split_to_the_host(self):
        every = ["claude", "codex", "agy", "grok"]
        for text, providers, planning in (
            ("自动协作GPT Gemini DeepSeek做分工", ["codex", "agy"], True),
            ("协作 GPT、Gemini 分工", ["codex", "agy"], True),
            ("GPT Gemini 做分工", ["codex", "agy"], True),
            ("让 GPT 和 Gemini 分工完成", ["codex", "agy"], True),
            ("联合 GPT 和 Claude 完成", ["codex", "claude"], False),
            ("带上 GPT 一起", ["codex"], False),
            ("再加上 Gemini", ["agy"], False),
            ("和 GPT、Gemini 一起做这个需求", ["codex", "agy"], False),
            ("我想跟 GPT 一起讨论这个设计", ["codex"], False),
            ("自动协作其他模型", every, False),
            ("你牵头，其他模型打下手", every, False),
            ("你主导，GPT 和 Gemini 配合", ["codex", "agy"], False),
            ("多模型协作完成这个任务", every, True),
            ("请开启多模型协作", every, True),
            ("大家一起上", every, True),
            ("你们分工吧", every, True),
            ("自动协作，全面优化这个项目", every, True),
            ("组队做这件事", every, True),
        ):
            with self.subTest(text=text):
                rows = self.route(text)
                self.assertEqual([m["provider"] for m in rows], providers)
                self.assertEqual(wants_plan(text), planning)
        shared = self.route("带上 GPT 一起，Gemini 看界面")
        self.assertEqual(
            [(m["provider"], m["assignment"]) for m in shared],
            [("codex", ""), ("agy", "看界面")],
        )
        self.assertEqual(
            [m["assignment"] for m in self.route("和 GPT 一起做这个需求")],
            ["一起做这个需求"],
        )

    def test_appointing_the_lead_is_not_an_assignment_for_the_host(self):
        catalog = {p: ids for p, ids in CATALOG.items()}
        text = "全面优化，由 Opus 作为主力人，自动协作GPT Gemini DeepSeek做分工，要求：好用"
        rows = self.route(text, host="claude")
        self.assertEqual([m["provider"] for m in rows], ["codex", "agy", "deepseek"])
        self.assertTrue(all(m["assignment"] == "" for m in rows))
        self.assertTrue(wants_plan(text))
        self.assertIsNone(lead(text, "claude", "claude-opus-5-6", PRESETS, catalog))
        for text in ("你来分工，由 Claude 牵头", "Claude 主导，你们分工吧"):
            with self.subTest(text=text):
                self.assertEqual(
                    [m["provider"] for m in self.route(text, host="claude")],
                    ["codex", "agy", "grok", "deepseek"],
                )
        for text, provider, model in (
            ("由 GPT 主导", "codex", "gpt-5.4"),
            ("让 Sonnet 牵头", "claude", "claude-sonnet-5-6"),
            ("这次以 Gemini 为主", "agy", "gemini-4-neon-high"),
            ("GPT 5.4 mini 当主力", "codex", "gpt-5.4-mini"),
        ):
            with self.subTest(text=text):
                target = lead(text, "claude", "claude-opus-5-6", PRESETS, catalog)
                self.assertEqual((target["provider"], target["model"]), (provider, model))
                [member] = self.route(text, host="claude")
                self.assertEqual((member["provider"], member["model"]), (provider, model))
                self.assertIn("主力", member["assignment"])
        for text in ("让 GPT 负责人物建模", "GPT 主导的方案怎么样", "由 GPT 主导的那版有问题"):
            with self.subTest(text=text):
                self.assertIsNone(lead(text, "claude", "claude-opus-5-6", PRESETS, catalog))

    def test_collaboration_as_a_topic_is_not_an_invitation(self):
        for text in (
            "优化多模型协作的界面",
            "多模型协作",
            "团队协作，全面优化",
            "检查三个模块：多模型协作，方案竞赛，项目记忆",
            "配合 GPT 的接口格式修改代码",
            "联合 Gemini 的搜索能力做个方案",
            "协作成员卡片里 GPT 显示不对",
            "和 GPT 比起来怎么样",
            "跟 Gemini 的结果对比一下",
            "多模型协作怎么用？",
            "不要多模型协作完成这个任务",
            "解释一下「大家一起上」",
            "大家好",
            "团队",
            "把 README 和 CHANGELOG 分工写清楚",
        ):
            with self.subTest(text=text):
                self.assertFalse(self.route(text, host="claude"))
                self.assertFalse(wants_plan(text))
                self.assertFalse(has_intent(text))
        # Unknown words are never treated as a team to divide the work between.
        self.assertFalse(self.route("frontend backend 分工", host="claude"))
        self.assertFalse(wants_plan("frontend backend 分工"))

    def test_questions_and_bug_reports_about_collaboration_do_not_dispatch(self):
        for text in (
            "自动分配任务的按钮在哪里？",
            "自动分配任务失败了，帮我排查",
            "自动分配任务为什么没触发？",
            "自动分配任务给谁？",
            "分工协作的按钮点不动",
            "问 GPT 的按钮点不动",
            "GPT 和 Gemini 一起工作会冲突吗？",
            "GPT 和 Gemini 分工是否合理？",
            "GPT、Gemini 分工协作的区别是什么？",
            "GPT 和 Gemini 分工有什么区别？",
            "GPT 和 Gemini 负责什么？",
            "GPT 和 Gemini 一起做了什么？",
            "由 GPT 设计的页面为什么变了？",
            "由 GPT 和 Gemini 一起开发的项目能迁移吗？",
            "请不要叫上 GPT、Gemini",
            "用 GPT 写的示例来测试",
            "说明一下「邀请 GPT 和 Gemini」和「你来分工」的区别",
            "请翻译下面的例子\n> 这轮让 GPT 负责后端，Gemini 负责界面",
            "只检查 `@GPT` 的展示，不要邀请其他模型",
        ):
            with self.subTest(text=text):
                self.assertFalse(has_intent(text))
                self.assertFalse(wants_plan(text))
                self.assertEqual(self.route(text), [])

    def test_explicit_rosters_do_not_expand_to_every_enabled_model(self):
        for text, expected, planning in (
            ("叫上 GPT", ["codex"], False),
            ("请拉上 GPT 和 Gemini", ["codex", "agy"], False),
            ("请邀请 GPT、Gemini、DeepSeek", ["codex", "agy", "deepseek"], False),
            ("这次叫上 GPT、Gemini 一起做", ["codex", "agy"], False),
            ("不用 GPT，叫上 Gemini", ["agy"], False),
            ("你和 GPT、Gemini 一起排查这个问题", ["codex", "agy"], False),
            ("由 GPT、Gemini 分工完成", ["codex", "agy"], True),
            ("请自动分配任务给 GPT 和 Gemini", ["codex", "agy"], True),
            ("你来分工，GPT、Gemini、DeepSeek 一起继续优化样例，你来汇总",
             ["codex", "agy", "deepseek"], True),
            ("你来分工，GPT 不参加", ["agy", "grok", "deepseek"], True),
            ("你来分工，GPT 和 Gemini 都不要参加", ["grok", "deepseek"], True),
            ("你来分工，不用 @GPT", ["agy", "grok", "deepseek"], True),
            ("你来分工，@GPT 不参加，@unknown", [], True),
        ):
            with self.subTest(text=text):
                rows = self.route(text, host="claude")
                self.assertEqual([r["provider"] for r in rows], expected)
                self.assertEqual(wants_plan(text), planning)

    def test_mixed_instructions_preserve_roles_and_quoted_subjects(self):
        for text, expected in (
            ("这一轮团队一起开发，让 GPT 负责后端、补测试，Gemini 负责界面，"
             "DeepSeek 负责手机端，你来汇总",
             [("codex", "负责后端、补测试"), ("agy", "负责界面"), ("deepseek", "负责手机端")]),
            ("这轮让 GPT 负责后端，Gemini 负责界面", [("codex", "负责后端"), ("agy", "负责界面")]),
            ("由 GPT 负责后端，Gemini 负责界面", [("codex", "负责后端"), ("agy", "负责界面")]),
            ("本轮请 GPT 补测试，Gemini 只读评审", [("codex", "补测试"), ("agy", "只读评审")]),
            ("让 GPT 检查 `@Gemini` 的样式，DeepSeek 复核",
             [("codex", "检查 `@Gemini` 的样式"), ("deepseek", "复核")]),
            ("问问 GPT 这个方案是否合理？", [("codex", "这个方案是否合理")]),
            ("让 GPT 和 Gemini 分析为什么会冲突", [("codex", "分析为什么会冲突"), ("agy", "分析为什么会冲突")]),
        ):
            with self.subTest(text=text):
                self.assertEqual(
                    [(m["provider"], m["assignment"]) for m in self.route(text, host="claude")],
                    expected,
                )
                self.assertFalse(wants_plan(text))
