"""Offline engine peer for the Swift project-extension round trip."""

import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_engine import FakeMini, Probe, init, result


SOURCE_REPLY = "来源结论 · 第一版"


def dispatch(probe, runner, submission, reply):
    jid, sid = submission["jid"], submission["sid"]
    assert submission["op"] == "send" and submission["provider"] == "claude"
    runner.frames[jid].append(("ok", 100, [init(sid), result(sid, reply)]))
    probe.command(submission)
    probe.idle()
    # Decode the same public event as the app, never the private checkpoint.
    turn = next(
        event["turn"] for event in reversed(probe.history)
        if event["kind"] == "turn" and event["turn"]["jid"] == jid
    )
    assert turn["phase"] == "done", turn.get("error")
    assert any(b["kind"] == "text" and b["body"] == reply for b in turn["blocks"])
    return turn


def main(root):
    inputs = json.loads((root / "input.json").read_text(encoding="utf-8"))
    source, branch = inputs["source"], inputs["branch"]
    project = root / "Sample"
    note = project / "note.txt"
    assert Path(source["project"]).resolve() == Path(branch["project"]).resolve() == project
    assert note.read_bytes() == b"before\n"
    assert source["sid"] != branch["sid"]
    [ref] = branch["sessionRefs"]
    assert (ref["kind"], ref["sid"], ref["jid"]) == ("session", source["sid"], source["jid"])
    assert not ref.get("excerpt")

    runner = FakeMini()
    probe = Probe(root / "Engine", runner)
    try:
        probe.restore()
        original = dispatch(probe, runner, source, SOURCE_REPLY)
        assert not original["files"] and not original.get("verifications")
        runner.edits[branch["jid"]] = {"note.txt": b"after\n"}
        candidate = dispatch(probe, runner, branch, "分支已修改 note.txt")
        assert runner.attempts == [source["jid"], branch["jid"]]
        request = runner.jobs[branch["jid"]]["options"]["request"]
        assert not request["runtime"]["resume"]
        assert request["user"]["text"] == candidate["prompt"] == branch["prompt"]
        assert "LINY_MOBILE_SKILL" in request["user"]["text"]

        [frozen] = candidate["sessionRefs"]
        [snapshot] = [item["data"] for item in request["context"] if item["source"] == "session_ref"]
        assert snapshot["origin"] == {"sid": source["sid"], "jid": source["jid"]}
        assert snapshot["excerpt"] == frozen["excerpt"]
        assert SOURCE_REPLY in frozen["excerpt"]
        assert not candidate["auto"] and candidate["merge"] == "preview"
        assert [item["path"] for item in candidate["files"]] == ["note.txt"]
        assert not candidate["written"] and note.read_bytes() == b"before\n"

        plan = branch["projectWorkflows"]
        assert plan and "projectWorkflows" not in candidate
        for step, check in zip(plan, candidate["verifications"], strict=True):
            assert step["trigger"] == "afterChanges"
            assert (check["workflowID"], check["workflowName"]) == (step["id"], step["name"])
            assert check["command"] == step["command"] and check["command"] not in str(request)
            assert check["source"] and check["state"] == "passed" and check["exitCode"] == 0, check["output"]
            assert "verified" in check["output"], check["output"]
    finally:
        probe.stop()

    payload = json.dumps({"source": original, "branch": candidate}, ensure_ascii=False)
    (root / "output.json").write_text(payload, encoding="utf-8")


if __name__ == "__main__":
    main(Path(sys.argv[1]).resolve())
