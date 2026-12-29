"""Route explicit requests in the current user message, without consulting a model."""

from __future__ import annotations

import re
import uuid
from functools import lru_cache

import provider_registry

_FAMILIES = ("opus", "sonnet", "fable", "haiku")
_QUOTED = re.compile(
    r"(?ms)^[ \t]*>[^\n]*|```.*?(?:```|\Z)|~~~.*?(?:~~~|\Z)|`[^`]*`|"
    r"""“[^”]*”|‘[^’]*’|「[^」]*」|『[^』]*』|"[^"]*"|'[^']*'"""
)
_CLAUSE = re.compile(r"[^，,。！？!?；;\n]+")
_ALL = (
    r"(?:(?:其[他它]|剩下|其余|另外|别)(?:的)?(?:所有|几|全部)?|所有|全部|每|各)"
    r"(?:个|位|家|种|的)?(?:已?(?:启用|开启|打开|可用|在线)的?)?(?:大?模型|智能体|助手|AI|平台)"
)
_PREVIOUS = r"(?<!其)[它他她]们?(?!\s*(?:去)?问)"
_JOIN = ("", "以及", "还有", "和", "与", "跟", "及", "、", "+", "&", "/")
_ASK = r"问问|问一问|问一下|问下|问一声|请教一下|请教|咨询一下|咨询|追问|询问|问|听听|征求|ask|consult"
_INVITE = r"安排|分配给|交给|指派|调用|使用|让|请|找|叫|用|派|麻烦|由"
# "协作 GPT"、"带上 Gemini" name teammates. A bare roster after one of these is an invitation.
_TEAM = r"协作|协同|联合|联手|会同|携手|配合|带上|带着|带领|拉着|加上|组织|召集|调动|协调|指挥|拉上|邀请|叫上|分配任务给"
_WITH = r"和|跟|与|同"
_LEAD = re.compile(
    r"^(?:(?>请你|请|麻烦你|麻烦|可以|能不能|帮我|替我|顺便|再|继续|也|先|那|你|去|向|我想|让你|让它|试着|但|只|"
    r"自动|主动|同时|并且|并|然后|这次|这轮|这一轮|本轮|please)\s*)*"
    rf"(?:(?P<ask>{_ASK})|(?P<team>{_TEAM})|(?P<invite>{_INVITE})|(?P<with>{_WITH}))\s*$",
    re.I,
)
_TOGETHER = re.compile(r"一起|一块|一同|共同|协作|合作|配合|联手|分工|并行|组队|搭档|协同|携手")
# An assignment made only of these words says "join in" without naming a task.
_META = re.compile(
    r"(?:(?:也|都|来|去|一起|一块|一同|共同|同时|并行|自动|自行|参与|参加|加入|帮忙|帮我|协助|辅助|配合|协作|合作|"
    r"协同|打下手|支援|上|做|进行|干活|干|工作|处理|完成|搞定|吧|啊|呀)\s*)+"
)
_DIVIDE = re.compile(
    r"(?:(?:来|去|一起|共同|自动|自行|做|进行|帮忙|参与|各自|分别|并行|合理|好)\s*)*(?:分工|分头)"
    r"(?:(?:协作|合作|配合|完成|处理|执行|去做|来做|做|干|吧|一下)\s*)*"
)
# "由 Fable 作为主力" names who leads. It is not an assignment for a guest.
_LEADPREFIX = re.compile(
    r"(?:(?>请|这次|这轮|本轮|就|还是|仍然|仍|继续)\s*)*(?:由|让|请|以|叫)?\s*"
)
_ROLE = (
    r"(?:主力(?:人|军|模型|开发)?|主导者?|牵头人?|主持人?|负责人|总负责人?|主负责人?|主控|主程|主笔|"
    r"队长|组长|领队|总指挥|总协调|主|lead(?:er)?|host|owner)"
)
_HAS_ROLE = re.compile(_ROLE, re.I)
_LEADROLE = re.compile(
    r"(?:来|去)?\s*(?:作为|做|当|担任|充当|为|是)?\s*(?:本轮|这次|这轮)?的?\s*"
    rf"{_ROLE}"
    r"(?:来?(?:做|干|带队?|统筹|主持|负责))?",
    re.I,
)
LEAD_ASSIGNMENT = "担任本轮主力，完成需求中最核心的部分。"
_ACTION = re.compile(
    r"\s*(?:这?[几两三四五](?:个模型|个智能体|位|个)\s*)?"
    r"(?:(?:也|都|分别|各自|先|去|来|再|继续|同时|一块|一起|并行|帮我|给我|独立|协同|共同|简单|请)\s*)*"
    r"(?:负责|分工|分头|帮忙|处理|干活|工作|参与|参加|讨论|协作|合作|执行|完成|实现|开发|设计|比较|"
    r"写|编写|改|修改|优化|修复|解决|补|做|测试|看|读|检查|查|验|分析|复核|核对|评|审|"
    r"回答|答|解释|说|讲|提|给|出|找|想|提供|判断|确认|总结|汇总|对比|分享|研究|调查|把|针对|"
    r"配合|协助|辅助|支援|打下手|把关|兜底|加入|排查|只读(?:[：:]|评审|审查|检查|复核)|"
    r"review\b|check\b|write\b|test\b)",
    re.I,
)
_NEGATIVE = re.compile(
    r"不要|不用|不需要|无需|不必|(?<!分)别|不想|禁止|先不|不让|跳过|除了?|排除|do not|don't|never",
    re.I,
)
_EXCLUDE_TAIL = re.compile(r"(?:(?:都|也|先|暂时)\s*)*(?:除外|不参与|不参加|别|不要|不用)")
# Descriptions of collaboration controls and questions about the roster are
# not work orders. Keep the match anchored so an assigned task can ask why.
_DESCRIPTION = re.compile(
    r"^(?:(?:一起|共同|分别|各自|都)\s*)*(?:说过|看起来|"
    r"(?:编?写|做|补|修改|开发|设计|修复|提出?|出|参与|参加)(?:了|的)|"
    r"(?:分工(?:协作|合作)?|协作|合作|负责|工作)(?:的|是否|什么|有什么|哪些|怎么|为什么|会不会|会.{0,20}吗$))"
    r"|(?:怎么样|如何|谁强|谁好)$"
)
_PLAN = re.compile(
    r"^(?:(?>请|麻烦|能不能|帮我|给我|这次|这轮|这件事|这[项个](?:任务|需求)|现在|先|再|直接|由|让)\s*)*"
    r"(?:你(?:们)?(?:来|负责|自己来?|自行)?\s*)?"
    r"(?:(?:自行|自由|自己|自动|安排|主持)?分工(?:(?:协作|合作|安排)(?!的|是否|怎么|为什么)|吧|一下|完成|处理|执行|去做|[：:]|$)"
    r"|分头(?:做|干|工作)|自动分配任务(?:吧|一下|[：:]|$)|自动派[发给].{0,8}(?:模型|智能体)"
    r"|(?:自行|自己|自动)?(?:找|挑选?|选择?|派|叫|开)(?P<count>[几一二两三四五1-5])?[个位]?"
    r"(?:最?合适的?|其他的?|其余的?)?(?:模型|子?智能体|子\s*Agent|sub-?agent)\s*(?:来|去|帮忙|做|分工|参|协|工作|干活|并行|$)"
    r"|决定.{0,10}(?:哪些模型|哪几个模型|如何分工|谁来做)|auto[- ]delegate\b)",
    re.I,
)
_OBJECT = r"(?:(?:这[个项件次]?|本|此|整个)?(?:任务|需求|工作|问题|事情?|活|项目|功能))?"
_DO = r"(?:完成|处理|解决|搞定|实现|开发|优化|来做|去做|做|干)"
# Calls for the whole team without naming anyone. The clause may contain
# nothing else, so "优化多模型协作的界面" stays an ordinary request.
_TEAMCALL = re.compile(
    r"(?:(?>请|麻烦|帮我|给我|这次|这轮|本轮|现在|先|再|直接|就|那就?|然后|并且|并|同时)\s*)*(?:"
    r"(?:开启|启动|启用|使用|采用|用|走|进入)\s*(?:多模型|多智能体|多\s*agents?|全员|团队|自动)\s*"
    rf"(?:协作|合作|协同|分工|组队)(?:模式)?{_DO}?{_OBJECT}"
    r"|(?:多模型|多智能体|多\s*agents?|团队|全员|全体|大家|你们|所有人)\s*(?:(?:一起|共同|并行|分头|自动)\s*)*"
    rf"(?:协作|合作|协同|配合|分工)\s*{_DO}{_OBJECT}"
    r"|(?:全员|全体|大家|你们|所有人)\s*(?:一起|都|全部)?\s*"
    r"(?:上|出动|开工|开干|一起做|一起干|一起上|分工|分头做|协作|合作)"
    rf"|自动\s*(?:协作|组队|协同|合作){_DO}?{_OBJECT}"
    rf"|组队\s*{_DO}{_OBJECT}|组个?队"
    r")\s*(?:吧|一下)?",
    re.I,
)
_SEPARATORS = re.compile(r"[ ._-]+")
_BOUNDARY = r"(?![a-z0-9_/-]|\.[a-z0-9])"

# Only an explicit launch asks for repeated seats. "选几个模型" still means
# selecting from distinct providers. Never multiply a quoted example or question.
_LAUNCH = re.compile(
    r"(?:(?>请|麻烦|帮我|给我|这次|这轮|本轮|现在|先|再|直接|要求|你|同时|并行)\s*)*"
    r"(?:开启|开|启动|派出|召集)\s*([1-9][0-9]{0,2})\s*[个位名]?\s*"
    r"(?:子\s*agents?|sub[- ]?agents?|子智能体)\s*"
    r"(?:(?:来|去|一起|全面|同时|并行|分头|协同|共同|帮我)\s*)*"
    r"(?:(?:执行|开工|工作|分工|协作|审查|审核|检查|复核|开发|优化|修复|测试|排查|处理|完成|干活)"
    r"(?:这个|本次|全部)?(?:任务|项目|代码|问题|需求)?)?(?:吧|一下)?", re.I,
)
_REVIEW = re.compile(
    r"(?:最后|(?:每一?轮|本轮|这一轮|任务|全部)?(?:结束|完成)(?:以|之)?后)\s*"
    r"(?:由|请|让)\s*@?(.+?)\s*(?:来|负责)?((?:复核|评审|复盘).*|(?:调整|确定|规划|制定).+方向)"
)


def _launch_count(stripped):
    for clause in _CLAUSE.finditer(stripped):
        match = _LAUNCH.fullmatch(clause[0].strip())
        if match and stripped[clause.end():clause.end() + 1] not in ("?", "？"):
            count = int(match[1])
            if count <= 128:
                return count
    return None


def _numbered_team(pool, count, stripped, resolve):
    """Fill a requested headcount from eligible presets, keeping each role independent."""
    review = None
    for clause in _CLAUSE.finditer(stripped):
        match = _REVIEW.fullmatch(clause[0].strip())
        if not match or _NEGATIVE.search(clause[0]):
            continue
        target = resolve(match[1].strip())
        preset = next((row for row in pool if target and row["provider"] == target[0]), None)
        if preset and count > 1:
            review = dict(preset, model=target[1] or preset["model"], assignment="只读：" + match[2])
            break
    if not review and count <= len(pool):
        return pool  # The planner selects the requested number from the candidates.
    if review:
        pool = [row for row in pool if row["provider"] != review["provider"]] or pool
    rows = [dict(pool[i % len(pool)]) for i in range(count - int(review is not None))]
    if review:
        for row in rows:
            row["memberID"] = uuid.uuid4().hex
        review["dependencies"] = [row["memberID"] for row in rows]
        rows.append(review)
    return rows


def _key(name):
    return _SEPARATORS.sub("", name.casefold())


def _targets(presets, catalog, text):
    """Use exact provider-owned IDs. A spoken model name is never passed to a CLI."""
    # Snapshot only names and defaults. A catalog may be edited in place
    # between turns, so object identity is not a valid cache key.
    groups = []
    for provider, names in provider_registry.aliases().items():
        preferred = presets.get(provider, {}).get("model")
        models = tuple(m for m in catalog.get(provider, ()) if isinstance(m, str) and m)
        groups.append((provider, tuple(names), preferred if isinstance(preferred, str) else "", models))
    ordered, resolve = _catalog_matcher(tuple(groups))
    # Thousands of model IDs otherwise create a very large regexp before the
    # first mention can be resolved. Only discard literals that cannot occur.
    # Keep the complete indexes for ambiguity checks and never cache messages.
    if len(ordered) >= 128 and len(text) < 4096:
        # re.I treats dotless and dotted I as i. casefold handles ſ and K.
        key = _key(text.replace("İ", "i").replace("ı", "i"))
        names = tuple(name for name, literal in ordered if not literal or literal in key)
    else:
        names = tuple(name for name, _ in ordered)
    return _alias_pattern(names), resolve


@lru_cache(2)
def _catalog_matcher(groups):
    aliases = {}
    defaults = {}
    for provider, names, preferred, models in groups:
        defaults[provider] = preferred
        for name in names:
            aliases.setdefault(name, (provider, ""))
        for model in (preferred, *models):
            if not model:
                continue
            aliases.setdefault(model, (provider, model))
            if provider == "claude":
                short = model.casefold().removeprefix("claude-")
                family = short.split("-")[0]
                if family in _FAMILIES:
                    for alias in (short, family, "claude-" + family):
                        aliases.setdefault(alias, (provider, model))

    def effective(target):
        # A provider alias and its preset can denote the same model (Grok Build).
        provider, model = target
        return provider, model or defaults[provider]

    # Two IDs can differ only by case or punctuation. Only use a looser
    # spelling when it identifies a single target, regardless of catalog order.
    folded = {}
    spoken = {}
    ordered = []
    for name in sorted(aliases, key=len, reverse=True):
        target = aliases[name]
        literal = _key(name)
        for index, key in ((folded, name.casefold()), (spoken, literal)):
            prior = index.setdefault(key, target)
            if prior and prior != target and effective(prior) != effective(target):
                index[key] = None
        ordered.append((name, literal if target[1] and name.isascii() and name.isprintable() else ""))

    def resolve(name):
        return aliases.get(name) or folded.get(name.casefold()) or spoken.get(_key(name))

    return tuple(ordered), resolve


@lru_cache(8)
def _alias_pattern(aliases):
    # gpt-5.4, GPT 5.4 and GPT5.4 refer to the same catalog entry.
    names = "|".join(r"[ ._-]?".join(map(re.escape, _SEPARATORS.split(name))) for name in aliases)
    # Most prose cannot start a model ID. Reject those positions once, not
    # once per alias. Preserve names starting with an optional separator.
    if aliases and all(name and not _SEPARATORS.match(name) for name in aliases):
        initial = re.escape("".join(sorted({name[0] for name in aliases})))
        names = rf"(?=[{initial}])(?:{names})"
    return _matcher(names)


def _matcher(names):
    return re.compile(
        rf"(?<![a-z0-9_./@-])(?P<at>@)?(?:(?P<all>{_ALL})|(?P<prev>{_PREVIOUS})|(?P<name>{names})){_BOUNDARY}",
        re.I,
    )


# A running turn need not know the new model catalog to recognize a possible
# delegation. Unknown IDs can be queued here but are never dispatched by plan.
@lru_cache(8)
def _patterns(aliases):
    names = "|".join(sorted({re.escape(name) for names in aliases for name in names}, key=len, reverse=True))
    known = re.compile(names + "|" + "|".join(_FAMILIES), re.I)
    loose = _matcher(names + r"|(?!please\b|ask\b|consult\b)[a-z0-9_]+(?:[._+:/@~-][a-z0-9_]+)*(?:\[1m\])?")
    return known, loose


def _loose():
    return _patterns(tuple(provider_registry.aliases().values()))[1]


def _jobs(group, assignment):
    # "让 Claude、GPT、Gemini 分别负责开发、测试、设计"
    if len(group) > 1 and assignment.startswith("分别"):
        jobs = re.split(r"、|和|与|以及", assignment[2:].lstrip().removeprefix("负责"))
        if len(jobs) == len(group) and all(job.strip() for job in jobs):
            return [([name], job.strip()) for name, job in zip(group, jobs)]
    return [(group, assignment)]


def _requests(text, matcher, planning=False):
    """Yield (names, task, kind). A task of None excludes the names.

    kind is "divide" when the host is asked to split the work between the
    names, "lead" when the clause appoints a leader, and "" otherwise.
    """
    # Mask quotes while retaining offsets so a legitimate assignment can still
    # contain a file name or quoted wording verbatim.
    masked = _QUOTED.sub(lambda m: " " * len(m[0]), text)
    if planning:
        masked = re.sub(r"(?<=分工)[：:]", "，", masked)
    # Treat commas inside participant lists as conjunctions, without joining
    # separate instructions like "Claude 写代码，GPT 补测试".
    names = list(matcher.finditer(masked))
    if not names:
        return
    chars = list(masked)
    for a, b in zip(names, names[1:]):
        gap = masked[a.end() : b.start()]
        if gap.strip() in (",", "，") and not (a["prev"] or b["prev"] or b["at"]):
            chars[a.end() + len(gap) - len(gap.lstrip())] = "、"
    masked = "".join(chars)
    dispatched = False
    for clause in _CLAUSE.finditer(masked):
        raw = text[clause.start() : clause.end()]
        chunk = clause[0]
        matches = list(matcher.finditer(chunk))
        if (
            matches
            # Before the catalog is known, "GPT 5.4 mini" reads as three adjacent words.
            and all(m["name"] and not m["at"] for m in matches)
            and not any(
                chunk[a.end() : b.start()].strip() for a, b in zip(matches, matches[1:])
            )
            and (len(matches) == 1 or matcher is _loose())
            and _LEADPREFIX.fullmatch(chunk[: matches[0].start()].strip())
            and _LEADROLE.fullmatch(chunk[matches[-1].end() :].strip())
        ):
            yield matches, LEAD_ASSIGNMENT, "lead"
            continue
        i = 0
        start = 0
        while i < len(matches):
            first = matches[i]
            prefix = chunk[start : first.start()].strip()
            group = [first]
            i += 1
            while (
                i < len(matches)
                and not matches[i]["prev"]
                and chunk[group[-1].end() : matches[i].start()].strip() in _JOIN
            ):
                group.append(matches[i])
                i += 1
            # A model name in an assignment normally describes the subject.
            # An explicit @ starts another assignment in the same sentence.
            while i < len(matches) and not matches[i]["at"]:
                if chunk[matches[i].start() - 1] in "、 " and _ACTION.match(
                    chunk, matches[i].end()
                ):
                    break
                i += 1
            end = matches[i].start() if i < len(matches) else len(chunk)
            start = end
            tail = chunk[group[-1].end() : end].strip()
            if _NEGATIVE.search(prefix) or _EXCLUDE_TAIL.match(tail):
                yield group, None, ""
                break
            lead = _LEAD.fullmatch(prefix)
            if prefix == "请问" or (prefix and not lead):
                break
            if first["prev"] and not lead:
                break
            action = tail.lstrip("：: ")
            if not first["at"] and (
                action.startswith(("的按钮", "的入口", "的菜单", "的开关"))
                or (not (lead and lead["ask"]) and _DESCRIPTION.search(action))
            ):
                break
            roster = planning and not tail
            divide = bool(_DIVIDE.fullmatch(action) or (lead and lead["team"] == "分配任务给" and not action))
            shared = divide or bool(_META.fullmatch(action))
            team = bool(lead and lead["team"])
            if lead and lead["with"] and not _TOGETHER.match(action):
                break
            if not (
                roster
                or first["at"]
                or (lead and lead["ask"])
                or _ACTION.match(action)
                or (team and (not action or shared))
                or (shared and (lead or first["all"] or len(group) > 1))
            ):
                break
            if not roster and not first["at"] and not lead and not dispatched:
                # A bare model at the beginning is often the subject of a
                # description ("GPT 写的代码", "Gemini 看起来不错").
                if not (
                    first["all"]
                    or len(group) > 1
                    or tail.startswith(("负责", "帮我", "请", "：", ":", "分别"))
                ):
                    break
            assignment = raw[group[-1].end() : end].strip(" ：:\t、")
            if assignment in ("的看法", "的意见", "的建议"):
                assignment = ""
            dispatched = True
            if divide:
                # The split itself is the host's job.
                yield group, "", "divide"
            elif shared:
                # "带上 GPT 一起" shares the user's request, with no separate task.
                yield group, "", ""
            else:
                for names_, job in _jobs(group, assignment):
                    yield names_, job, ""


def _team_call(request):
    return bool(_TEAMCALL.fullmatch(request))


def wants_plan(text: str) -> bool:
    """Only an explicit request to choose participants or divide the work."""
    stripped = _QUOTED.sub(" ", text)
    if _launch_count(stripped):
        return True
    for clause in _CLAUSE.finditer(stripped):
        request = clause[0].strip()
        if (
            (_PLAN.match(request) or _team_call(request))
            and not _NEGATIVE.search(request)
            and not re.search(
                r"什么(?:意思|用)|是什么|怎么(?:用|做|工作)|如何使用", request
            )
        ):
            return True
    # "GPT、Gemini 做分工" names the team and leaves the split to the host.
    known, loose = _patterns(tuple(provider_registry.aliases().values()))
    return any(
        kind == "divide"
        and any(n["all"] or (n["name"] and known.match(n["name"])) for n in group)
        for group, _, kind in _requests(text, loose)
    )


def requested_count(text: str) -> int | None:
    """A number in an invitation applies only to that invitation."""
    stripped = _QUOTED.sub(" ", text)
    if count := _launch_count(stripped):
        return count
    for clause in _CLAUSE.finditer(stripped):
        request = clause[0].strip()
        match = _PLAN.match(request)
        if match and match["count"] and not _NEGATIVE.search(request):
            value = match["count"]
            if value != "几":
                return (
                    int(value)
                    if value.isdigit()
                    else "一二三四五".index(value.replace("两", "二")) + 1
                )
    return None


def _named_request(text):
    return any(task is not None for _, task, _ in _requests(text, _loose()))


def has_intent(text: str) -> bool:
    """Fast local hint for deciding whether a live input needs a fresh turn."""
    return wants_plan(text) or _named_request(text)


def codex_speed(provider, source):
    """Preserve an explicit standard speed separately from pre-speed snapshots."""
    if provider != "codex":
        return {}
    result = {}
    account = source.get("codexAccount", "default")
    if account != "default":
        if not isinstance(account, str) or not re.fullmatch("[0-9a-f]{32}", account):
            raise ValueError("请选择有效的 Codex 账号。")
        result["codexAccount"] = account
    if "codexFast" not in source:
        return result
    if not isinstance(source["codexFast"], bool):
        raise ValueError("请检查 ChatGPT 快速模式设置。")
    return {**result, "codexFast": source["codexFast"]}


def _member(provider, preset, model="", assignment=""):
    member = dict(
        provider=provider,
        model=model or preset.get("model", ""),
        effort=preset.get("effort", ""),
        assignment=assignment,
        **codex_speed(provider, preset),
    )
    if provider == "codex" and preset.get("codexAccess"):
        member["codexAccess"] = preset["codexAccess"]
    return member


def plan(
    text: str,
    host: str,
    model: str,
    enabled: set[str],
    presets: list[dict],
    catalog: dict[str, list[str]],
    previous: list[dict],
) -> list[dict]:
    """Resolve each named participant once. A disabled explicit target can report its status."""
    planning = wants_plan(text)
    if not planning and not any(
        task is not None for _, task, _ in _requests(text, _loose())
    ):
        return []
    defaults = {p["provider"]: p for p in presets if p.get("provider") in provider_registry.ids()}
    matcher, resolve = _targets(defaults, catalog, text)
    order = list(dict.fromkeys([*defaults, *provider_registry.ids()]))
    current = model or defaults.get(host, {}).get("model", "")
    members = {}
    excluded = set()
    excluded_mentions = 0
    requested = False
    for group, task, kind in _requests(text, matcher, planning):
        for name in group:
            # Naming the leader alone still lets "你来分工" invite everyone else.
            if (task is not None or name["all"]) and kind != "lead":
                requested = True
            if name["all"]:
                targets = [(p, "", defaults.get(p, {})) for p in order if p in enabled]
            elif name["prev"]:
                if not name[0].endswith("们") and len(previous) != 1:
                    continue
                targets = [(p.get("provider"), p.get("model", ""), p) for p in previous]
            else:
                resolved = resolve(name["name"])
                if not resolved:
                    continue
                provider, selected = resolved
                targets = [(provider, selected, defaults.get(provider, {}))]
            if task is None and name["at"]:
                excluded_mentions += 1
            for ordinal, (provider, selected, preset) in enumerate(targets):
                if provider not in provider_registry.ids():
                    continue
                if task is None:
                    if not name["all"]:
                        excluded.add((provider, selected))
                    continue
                if not name["prev"] and provider == host and (not selected or selected == current):
                    continue
                target = selected or preset.get("model", "")
                # A participant can share both provider and model with another
                # member (or with the current host). Preserve the original card.
                member_id = ""
                if name["prev"]:
                    member_id = preset.get("memberID") or preset.get("followUpJID") or ordinal
                identity = provider, target, member_id
                if identity in members:
                    if task and task != members[identity]["assignment"]:
                        members[identity]["assignment"] = task
                    continue
                member = _member(provider, preset, target, task)
                if name["prev"]:
                    for key in ("memberID", "followUpJID"):
                        if preset.get(key):
                            member[key] = preset[key]
                members[identity] = member
    # An explicit exclusion like "不用 @GPT" still asks for the rest of the team.
    # An unrecognized @mention must not silently invite everybody.
    if planning and not requested and len(re.findall(r"@\w", _QUOTED.sub(" ", text))) == excluded_mentions:
        for p in order:
            if p in enabled and p != host:
                target = _member(p, defaults.get(p, {}))
                members[p, target["model"], ""] = target
    roster = [
        m
        for (p, key, _), m in members.items()
        if (p, "") not in excluded and (p, key) not in excluded
    ]
    if planning and roster and not requested:
        stripped = _QUOTED.sub(" ", text)
        if count := _launch_count(stripped):
            return _numbered_team(roster, count, stripped, resolve)
    return roster


def lead(
    text: str, host: str, model: str, presets: list[dict], catalog: dict[str, list[str]]
) -> dict | None:
    """The leader the message appoints, when it is not already the host."""
    if not _HAS_ROLE.search(text):
        return None
    defaults = {p["provider"]: p for p in presets if p.get("provider") in provider_registry.ids()}
    matcher, resolve = _targets(defaults, catalog, text)
    current = model or defaults.get(host, {}).get("model", "")
    for group, _, kind in _requests(text, matcher):
        if kind != "lead":
            continue
        target = resolve(group[0]["name"])
        if not target:
            continue
        provider, selected = target
        if provider == host and (not selected or selected == current):
            return None
        return _member(provider, defaults.get(provider, {}), selected)
    return None
