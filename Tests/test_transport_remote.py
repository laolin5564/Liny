"""Run real controller and worker scripts locally against an isolated fake CLI.

No SSH or real launchd bootstrap. Job labels and all filesystem paths refer
only to this run's fixtures. Only the read-only service lookup could run.
"""

from __future__ import annotations

import fcntl
import json
import os
import subprocess
import sys
import tempfile
import unittest
import uuid
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import mcp_tunnel
import transport as t


class LocalTunnel(mcp_tunnel.Tunnel):
    """The real tunnel, linked on this Mac because the fixture has no SSH host."""

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self._on_device = True


# Reach Liny's own tools exactly as the CLI does, through the configured server.
TOOL_CLIENT = r"""
use IPC::Open2;
my ($config)=map { $ARGV[$_+1] } grep { $ARGV[$_] eq '--mcp-config' } 0..$#ARGV;
my $server=decode_json($config)->{mcpServers}{liny};
my $child=open2(my $from,my $to,$server->{command},@{$server->{args}});
open my $seen,'>',"$ENV{HOME}/tools" or die;
my $n=0;
for my $row (['tools/list',{}],['tools/call',{name=>'get_context',arguments=>{}}]) {
    print {$to} encode_json({jsonrpc=>'2.0',id=>++$n,method=>$row->[0],params=>$row->[1]}),"\n";
    print {$seen} scalar(<$from>);
}
close $seen; close $to; waitpid($child,0);
"""

FAKE_CLI = r"""#!/usr/bin/perl
use strict;
use warnings;
use JSON::PP;
use Cwd qw(getcwd);
if ($ARGV[0] eq '--version') { print "2.1.123 test fixture\n"; exit 0; }
if ($ARGV[0] eq 'auth') {
    die if grep { exists $ENV{$_} } qw(ANTHROPIC_API_KEY ANTHROPIC_BASE_URL CLAUDE_CODE_OAUTH_TOKEN);
    if ($ENV{MOCK_LOGOUT}) { print '{"loggedIn":false}'; exit 1; }
    if ($ENV{MOCK_BROKEN}) { print 'FAKE_AUTH_MARKER'; exit 1; }
    print encode_json({loggedIn=>JSON::PP::true,authMethod=>($ENV{MOCK_METHOD}//'claude.ai'),
    apiProvider=>$ENV{MOCK_PROVIDER},subscriptionType=>($ENV{MOCK_PLAN}//'max'),
    secret=>'FAKE_AUTH_MARKER'});
    exit 0;
}
if (grep { $_ eq '--no-session-persistence' } @ARGV) {
    my $request=decode_json(scalar <STDIN>);
    open my $probe,'>',"$ENV{HOME}/initialize" or die;
    print {$probe} encode_json({argv=>\@ARGV,control=>$request});
    close $probe;
    my $mode=$ENV{MOCK_MENU}//'ok';
    print STDERR "FAKE_AUTH_MARKER\n";
    if ($mode eq 'timeout') {sleep(20); exit 1;}
    if ($mode eq 'unsupported') {exit 1;}
    if ($mode eq 'broken') {print "{\n";exit 1;}
    my @rows=(
        {value=>'default',displayName=>'Default',resolvedModel=>'claude-opus-5-6',
         supportedEffortLevels=>[qw(low high max low SECRET)]},
        {value=>'fable',resolvedModel=>'claude-fable-5-2',description=>'FAKE_AUTH_MARKER',
         supportedEffortLevels=>[qw(low medium high xhigh max)]},
        {value=>'claude-haiku-4-5-20251001',supportsEffort=>JSON::PP::false},
        {value=>'unresolved',displayName=>'Fable 5.2'},
        {value=>'bad input',resolvedModel=>'claude-sonnet-5-6'},
    );
    my $body={account=>'FAKE_AUTH_MARKER'};
    $body->{models}=\@rows if $mode ne 'legacy';
    print encode_json({type=>'control_response',response=>{
        request_id=>'other',subtype=>'success',response=>{models=>[]}}}),"\n";
    print encode_json({type=>'control_response',response=>{
        request_id=>$request->{request_id},subtype=>'success',response=>$body}}),"\n";
    if ($mode eq 'quota') {
        STDOUT->flush();
        my $q=decode_json(scalar <STDIN>);
        die unless $q->{type} eq 'control_request' && $q->{request}{subtype} eq 'get_usage'
            && $q->{request}{skip_behaviors} && !exists($q->{message});
        print encode_json({type=>'control_response', response=>{
            request_id=>$q->{request_id}, subtype=>'success', response=>{
                session=>{value=>'FAKE_AUTH_MARKER'},
                rate_limits=>{
                    five_hour=>{utilization=>5,utilization_precise=>4.7,resets_at=>'2026-12-26T08:00:00Z'},
                    seven_day=>{utilization=>0,resets_at=>undef},
                    seven_day_sonnet=>undef,
                    model_scoped=>[{display_name=>'Fable',utilization=>11}],
                    extra_usage=>{used_credits=>33}
                }}}}),"\n";
    }
    exit 0;
}
my $session='';
for(my $i=0;$i<@ARGV;$i++) {
    $session=$ARGV[$i+1] if $ARGV[$i] eq '--session-id' || $ARGV[$i] eq '--resume';
}
if ($ENV{MOCK_RESERVED} && grep { $_ eq '--session-id' } @ARGV) {
    my $claimed=$ENV{MOCK_RESERVED} eq 'other' ? 'a-different-session' : $session;
    if ($ENV{MOCK_RESERVED} eq 'started') {
        print encode_json({type=>'system',subtype=>'init',session_id=>$session}),"\n";
    }
    print STDERR "Session ID $claimed is already in use.\n";
    exit 1;
}
open my $fh,'>>',"$ENV{HOME}/calls" or die;
my $msg=<STDIN>;
my @argv=@ARGV;
utf8::decode($_) for @argv;
print {$fh} encode_json({cwd=>getcwd(),argv=>\@argv,message=>decode_json($msg)}),"\n";
close $fh;
if ($ENV{MOCK_CONFLICT} && grep { $_ eq '--session-id' } @ARGV) {
    my $case=$ENV{MOCK_CONFLICT};
    print STDERR "ECONNRESET\n" if $case eq 'network';
    print STDERR "ECONNRESET " if $case eq 'same_line';
    print '{"type":"system"' if $case eq 'partial';
    print encode_json({type=>'user',isReplay=>JSON::PP::true,uuid=>$session}),"\n"
        if $case eq 'replay';
    print STDERR "Session ID $session is already in use.\n";
    exit 1;
}
if ($ENV{MOCK_ERROR}) {
    print STDERR "FAKE_AUTH_MARKER $ENV{MOCK_ERROR}\n";
    exit 1;
}
print encode_json({type=>'system',subtype=>'init',session_id=>$session}),"\n";
open my $out,'>',"added.txt" or die;
print {$out} "made by test\n";
close $out;
$session='wrong' if $ENV{MOCK_MISMATCH};
print encode_json({type=>'result',subtype=>'success',session_id=>$session,
                   result=>'OK',is_error=>JSON::PP::false}),"\n";
"""


@unittest.skipUnless(
    sys.platform == "darwin" and os.path.exists("/usr/bin/perl"),
    "macOS desktop toolchain",
)
class WorkerTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="minicode-worker ")
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name).resolve()
        self.root = self.home / t._REMOTE
        self.env = {
            "HOME": str(self.home),
            "PATH": "/usr/bin:/bin",
            "MOCK_PROVIDER": "firstParty",
        }
        cli = self.home / ".local/bin/claude"
        cli.parent.mkdir(parents=True)
        cli.write_text(FAKE_CLI)
        cli.chmod(0o700)
        self.sid = uuid.uuid4().hex
        self.session = self.root / "sessions" / self.sid
        self.session.mkdir(parents=True)
        self.key = uuid.uuid4().hex
        self.cache = self.root / "bases" / self.key
        self.cache.mkdir(parents=True)
        self.jid = uuid.uuid4().hex
        self.job = self.root / "jobs" / self.jid
        self.options = {
            "mode": "edit",
            "model": "sonnet",
            "effort": "low",
            "resume": False,
        }
        self.message = {
            "type": "user",
            "message": {
                "role": "user",
                "content": [{"type": "text", "text": "私密测试指令一\n第二行"}],
            },
        }
        self.no_ssh = patch.object(
            t, "_ssh", side_effect=AssertionError("offline test")
        )
        self.no_ssh.start()
        self.addCleanup(self.no_ssh.stop)

    def make_job(self, **opts):
        (self.job / "base").mkdir(parents=True)
        (self.job / "base" / "input.txt").write_text("data\n")
        (self.job / "options").write_text(
            json.dumps(dict(self.options, sid=self.sid) | opts)
        )
        (self.job / "message").write_text(
            json.dumps(self.message, ensure_ascii=False) + "\n"
        )
        (self.job / "key").write_text(self.key + "\n")

    def work(self):
        return subprocess.run(
            ["/usr/bin/perl", str(t._LIB / "worker.pl"), str(self.job)],
            cwd=self.job,
            env=self.env,
            capture_output=True,
            timeout=10,
            check=False,
        )

    def control(self, action, jid, *args, payload=b""):
        return subprocess.run(
            ["/usr/bin/perl", str(t._LIB / "control.pl"), action, jid, *args],
            cwd=self.home,
            env=self.env,
            capture_output=True,
            timeout=10,
            input=payload,
            check=True,
        ).stdout

    def state(self):
        return (self.job / "status").read_text().strip()

    def calls(self):
        return [
            json.loads(line) for line in (self.home / "calls").read_text().splitlines()
        ]

    def test_quota_control_reads_only_windows_and_never_sends_a_message(self):
        self.env["MOCK_MENU"] = "quota"
        self.make_job(mode="quota")
        p = self.work()
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(self.state(), "ok")
        self.assertFalse((self.home / "calls").exists())
        self.assertFalse((self.job / "stream").exists())
        self.assertNotIn(b"FAKE_AUTH_MARKER", p.stdout + p.stderr)
        self.assertEqual(
            json.loads((self.job / "metadata").read_text()),
            {
                "windows": [
                    {
                        "window": "five_hour",
                        "used": 4.7,
                        "reset": "2026-12-26T08:00:00Z",
                    },
                    {"window": "seven_day", "used": 0},
                    {"window": "model:Fable", "used": 11},
                ]
            },
        )

    def test_account_probe_is_non_model_and_discards_auth(self):
        self.env.update(
            ANTHROPIC_API_KEY="fixture",
            ANTHROPIC_BASE_URL="fixture",
            CLAUDE_CODE_OAUTH_TOKEN="fixture",
        )
        self.make_job(mode="health")
        p = self.work()
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(self.state(), "ok")
        self.assertEqual((self.job / "version").read_text().strip(), "2.1.123")
        self.assertFalse((self.home / "calls").exists())
        self.assertFalse((self.job / "stream").exists())
        self.assertNotIn(b"FAKE_AUTH_MARKER", p.stdout + p.stderr)
        probe = json.loads((self.home / "initialize").read_bytes())
        control = probe["control"]
        self.assertEqual(control["type"], "control_request")
        self.assertEqual(control["request"], {"subtype": "initialize", "hooks": {}})
        self.assertNotIn("message", control)
        self.assertIn("--no-session-persistence", probe["argv"])
        self.assertNotIn("--session-id", probe["argv"])
        self.assertEqual(probe["argv"][probe["argv"].index("--tools") + 1], "")
        info = json.loads((self.job / "metadata").read_bytes())
        self.assertEqual(
            info,
            {
                "plan": "Max",
                "protocol": 1,
                "capabilities": dict(t._CURRENT_WORKER_CAPABILITIES),
                "models": [
                    {
                        "id": "claude-opus-5-6",
                        "alias": "default",
                        "title": "Opus 5.6",
                        "efforts": ["low", "high", "max"],
                    },
                    {
                        "id": "claude-fable-5-2",
                        "alias": "fable",
                        "title": "Fable 5.2",
                        "efforts": ["low", "medium", "high", "xhigh", "max"],
                    },
                    {
                        "id": "claude-haiku-4-5-20251001",
                        "alias": "claude-haiku-4-5-20251001",
                        "title": "Haiku 4.5",
                        "efforts": [],
                    },
                ],
            },
        )

    def test_desktop_cli_discovers_both_layouts_and_compares_versions_numerically(self):
        # Exercise just the lookup in the worker, stopping before any command
        # can execute even if there is a real system-wide CLI on the test Mac.
        script = (t._LIB / "worker.pl").read_text().split("my $cli=find_cli();")[0]
        self.assertIn("sub desktop_cli", script)
        script += '\nprint find_cli() // "";\n'

        def find_cli():
            return subprocess.run(
                ["/usr/bin/perl", "-"],
                input=script,
                text=True,
                cwd=self.home,
                env=self.env,
                capture_output=True,
                check=True,
                timeout=3,
            ).stdout

        desktop = self.home / "Library/Application Support/Claude/claude-code"
        older = desktop / "2.1.9/claude.app/Contents/MacOS/claude"
        newer = desktop / "2.1.100/fedcba987654/claude.app/Contents/MacOS/claude"
        for exe in (older, newer):
            exe.parent.mkdir(parents=True)
            exe.write_text("fixture")
            exe.chmod(0o700)
        standalone = self.home / ".local/bin/claude"
        self.assertEqual(find_cli(), str(standalone))
        standalone.unlink()
        self.assertEqual(find_cli(), str(newer))
        newer.chmod(0o600)
        self.assertEqual(find_cli(), str(older))

    def test_signed_out_and_malformed_auth_are_not_confused(self):
        for option, reason in (
            ("MOCK_LOGOUT", "no_login"),
            ("MOCK_BROKEN", "auth_unavailable"),
        ):
            with self.subTest(option=option), patch.dict(self.env, {option: "1"}):
                self.job = self.root / "jobs" / uuid.uuid4().hex
                self.make_job(mode="health")
                p = self.work()
                self.assertNotEqual(p.returncode, 0)
                self.assertEqual(self.state(), reason)
                self.assertFalse((self.home / "initialize").exists())
                self.assertNotIn(b"FAKE_AUTH_MARKER", p.stdout + p.stderr)

    def test_menu_failure_does_not_block_authenticated_desktop(self):
        for mode in ("unsupported", "broken", "legacy", "timeout"):
            with self.subTest(mode=mode):
                self.job = self.root / "jobs" / uuid.uuid4().hex
                self.make_job(mode="health")
                self.env.update(MOCK_MENU=mode, MOCK_PLAN="pro")
                p = self.work()
                self.assertEqual(p.returncode, 0, p.stderr)
                self.assertEqual(self.state(), "ok")
                self.assertNotIn(b"FAKE_AUTH_MARKER", p.stdout + p.stderr)
                self.assertEqual(
                    json.loads((self.job / "metadata").read_bytes()),
                    {
                        "plan": "Pro",
                        "models": [],
                        "protocol": 1,
                        "capabilities": dict(t._CURRENT_WORKER_CAPABILITIES),
                    },
                )
                self.assertFalse((self.home / "calls").exists())

    def test_official_subscription_tiers_apply_to_health_and_execution(self):
        for plan in ("Pro", "Team", "Enterprise"):
            with self.subTest(plan=plan):
                self.env["MOCK_PLAN"] = plan.lower()
                self.job = self.root / "jobs" / uuid.uuid4().hex
                self.make_job(mode="health")
                self.assertEqual(self.work().returncode, 0)
                metadata = json.loads((self.job / "metadata").read_bytes())
                self.assertEqual(metadata["plan"], plan)
                self.job = self.root / "jobs" / uuid.uuid4().hex
                self.make_job()
                self.assertEqual(self.work().returncode, 0)
        self.assertEqual(len(self.calls()), 3)

    def test_refuses_free_missing_and_api_before_menu_or_execution(self):
        for method, plan, reason in (
            ("claude.ai", "", "wrong_plan"),
            ("claude.ai", "free", "wrong_plan"),
            ("claude.ai", "unknown", "wrong_plan"),
            ("api_key", "max", "key_auth"),
            ("api_key_helper", "max", "key_auth"),
            ("oauth_token", "max", "wrong_auth"),
        ):
            self.env.update(MOCK_METHOD=method, MOCK_PLAN=plan)
            for mode in ("health", "edit"):
                with self.subTest(method=method, plan=plan, mode=mode):
                    self.job = self.root / "jobs" / uuid.uuid4().hex
                    self.make_job(mode=mode)
                    self.assertNotEqual(self.work().returncode, 0)
                    self.assertEqual(self.state(), reason)
                    self.assertFalse((self.job / "metadata").exists())
                    self.assertFalse((self.home / "initialize").exists())
                    self.assertFalse((self.home / "calls").exists())

    def test_refuse_wrong_provider_before_model(self):
        self.make_job()
        self.env["MOCK_PROVIDER"] = "notFirstParty"
        self.assertNotEqual(self.work().returncode, 0)
        self.assertEqual(self.state(), "wrong_provider")
        self.assertFalse((self.home / "calls").exists())

    def test_session_same_directory_reentry_and_idempotent_worker(self):
        self.make_job()
        p = self.work()
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(self.state(), "ok")
        self.assertNotEqual(self.work().returncode, 0)
        self.assertEqual(len(self.calls()), 1)
        call = self.calls()[0]
        argv = call["argv"]
        self.assertNotIn("私密测试指令一", " ".join(argv))
        self.assertEqual(call["message"], self.message)
        self.assertEqual(
            argv[argv.index("--session-id") + 1], str(uuid.UUID(hex=self.sid))
        )
        self.assertEqual(argv[argv.index("--tools") + 1], "Read,Glob,Grep,Edit,Write")
        self.assertEqual(argv[argv.index("--effort") + 1], "low")
        self.assertIn("--include-partial-messages", argv)
        self.assertNotIn("--no-session-persistence", argv)
        self.assertTrue((self.job / "result" / "added.txt").exists())
        self.assertFalse((self.cache / "tree" / "added.txt").exists())
        self.assertTrue((self.cache / "tree" / "input.txt").exists())
        self.assertFalse((self.session / "current").exists())
        first = self.job
        jid = uuid.uuid4().hex
        self.job = self.root / "jobs" / jid
        self.make_job(mode="ask", resume=True)
        (self.job / "base" / "input.txt").write_text("second turn\n")
        p = self.work()
        self.assertEqual(p.returncode, 0, p.stderr)
        current = self.calls()[-1]
        self.assertEqual(current["cwd"], call["cwd"])
        argv = current["argv"]
        self.assertEqual(argv[argv.index("--resume") + 1], str(uuid.UUID(hex=self.sid)))
        self.assertEqual(argv[argv.index("--tools") + 1], "Read,Glob,Grep")
        self.assertEqual((first / "result" / "input.txt").read_text(), "data\n")
        self.assertEqual(
            (self.job / "result" / "input.txt").read_text(), "second turn\n"
        )

    def test_session_lock_blocks_collision(self):
        self.make_job(mode="agent")
        with (self.session / "lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self.assertNotEqual(self.work().returncode, 0)
        self.assertEqual(self.state(), "session_busy")
        self.assertFalse((self.home / "calls").exists())

    def test_agent_bash_and_errors(self):
        self.make_job(mode="agent")
        self.env["MOCK_ERROR"] = "No conversation found"
        p = self.work()
        self.assertNotEqual(p.returncode, 0)
        self.assertEqual(self.state(), "session_missing")
        argv = self.calls()[0]["argv"]
        self.assertIn("Bash", argv[argv.index("--tools") + 1])
        self.assertNotIn(
            b"FAKE_AUTH_MARKER",
            p.stdout + p.stderr + (self.job / "stream").read_bytes(),
        )

    def test_session_mismatch_rejected(self):
        self.make_job()
        self.env["MOCK_MISMATCH"] = "1"
        self.assertNotEqual(self.work().returncode, 0)
        self.assertEqual(self.state(), "session_mismatch")
        self.assertFalse((self.job / "result").exists())

    def test_cancelled_after_init_before_a_poll_remembers_session(self):
        self.make_job()
        init = {
            "type": "system",
            "subtype": "init",
            "session_id": str(uuid.UUID(hex=self.sid)),
        }
        (self.job / "stream").write_text(json.dumps(init) + "\n")
        self.assertEqual(self.control("cancel", self.jid), b"cancelled\n")
        self.assertEqual((self.session / "native").read_text().strip(), self.sid)
        self.assertEqual(self.control("cleanup", self.jid), b"removed\n")
        self.job = self.root / "jobs" / uuid.uuid4().hex
        self.make_job()
        self.assertEqual(self.work().returncode, 0)
        self.assertIn("--resume", self.calls()[0]["argv"])

    def test_pre_init_reserved_session_resumes_once(self):
        self.make_job()
        (self.session / "attempted").write_text(uuid.uuid4().hex)
        self.env["MOCK_RESERVED"] = "own"
        self.assertEqual(self.work().returncode, 0)
        self.assertEqual(len(self.calls()), 1)
        self.assertIn("--resume", self.calls()[0]["argv"])

    def test_no_resume_after_frame_or_for_other_uuid(self):
        for case in ("started", "other"):
            with self.subTest(case=case):
                self.job = self.root / "jobs" / uuid.uuid4().hex
                self.make_job()
                (self.session / "attempted").write_text(uuid.uuid4().hex)
                self.env["MOCK_RESERVED"] = case
                self.assertNotEqual(self.work().returncode, 0)
                self.assertEqual(self.state(), "session_exists")
                self.assertFalse((self.home / "calls").exists())

    def test_ambiguous_session_refusal_never_reissues_prompt(self):
        for case in ("network", "same_line", "partial", "replay"):
            with self.subTest(case=case):
                self.job = self.root / "jobs" / uuid.uuid4().hex
                self.make_job(steer=True)
                (self.session / "attempted").write_text(uuid.uuid4().hex)
                self.env["MOCK_CONFLICT"] = case
                (self.home / "calls").unlink(missing_ok=True)
                self.assertNotEqual(self.work().returncode, 0)
                expected = "network_error" if case in ("network", "same_line") else "session_exists"
                self.assertEqual(self.state(), expected)
                [call] = self.calls()
                self.assertIn("--session-id", call["argv"])
                self.assertFalse((self.job / "result").exists())

    def test_network_failure_does_not_reissue(self):
        self.make_job()
        (self.session / "attempted").write_text(uuid.uuid4().hex)
        self.env["MOCK_ERROR"] = "connection error"
        self.assertNotEqual(self.work().returncode, 0)
        self.assertEqual(self.state(), "network_error")
        self.assertEqual(len(self.calls()), 1)

    def test_pre_cancel_and_duplicate_cleanup_do_not_launch_anything(self):
        self.assertEqual(self.control("poll", self.jid, "0"), b"missing 0\n")
        self.assertEqual(self.control("cancel", self.jid), b"cancelled\n")
        self.assertEqual(self.control("cancel", self.jid), b"cancelled\n")
        self.assertEqual(
            self.control("prepare", self.jid, self.sid, uuid.uuid4().hex, self.key),
            b"cancelled\n",
        )
        self.assertEqual(self.control("cleanup", self.jid), b"removed\n")
        self.assertEqual(self.control("cleanup", self.jid), b"removed\n")
        self.assertFalse(self.job.exists())
        self.assertFalse((self.home / "calls").exists())

    def test_identity_matches_on_unicode_modes_binary_and_links(self):
        self.make_job()
        tree = self.job / "result"
        tree.mkdir()
        (tree / "empty").mkdir()
        (tree / "dir").mkdir()
        binary = tree / "dir" / "fá 目录 🍊"
        binary.write_bytes(bytes(range(256)))
        binary.chmod(0o755)
        (tree / "alias").symlink_to(binary.relative_to(tree))
        (tree / "line\nbreak").write_text("中文\n")
        (self.job / "status").write_text("ok\n")
        expected = t._tree_digest(tree)
        self.assertEqual(self.control("check", self.jid), f"ok {expected}\n".encode())

    def test_double_check_before_publication_and_no_stale_guest_files(self):
        (self.cache / "tree").mkdir()
        (self.cache / "tree" / "old").write_text("old")
        attempt = uuid.uuid4().hex
        args = (self.jid, self.sid, attempt, self.key)
        self.assertEqual(self.control("prepare", *args), b"upload\n")
        staging = self.root / "uploads" / f"{self.jid}-{attempt}" / "base"
        self.assertTrue((staging / "old").is_file())
        wrong_digest = "a" * 64
        payload = t._payload(self.sid, self.message, self.options)
        self.assertEqual(
            self.control("start", *args, wrong_digest, payload=payload), b"fresh_copy\n"
        )
        self.assertEqual(list(staging.iterdir()), [])
        self.assertFalse(self.job.exists())
        self.assertEqual(self.control("abort_upload", self.jid, attempt), b"removed\n")
        self.assertFalse(staging.exists())

    def test_no_split_jsonl_and_drain_before_terminal(self):
        self.make_job()
        (self.job / "status").write_text("ok\n")
        stream = self.job / "stream"
        body = (
            json.dumps(
                {"type": "assistant", "content": "中文"}, ensure_ascii=False
            ).encode()
            + b"\n"
        )
        later = b'{"type":"result"}\n'
        stream.write_bytes(body + later[:3])
        raw = self.control("poll", self.jid, "0")
        self.assertEqual(raw, f"ok {len(body)}\n".encode() + body)
        stream.write_bytes(body + later)
        self.assertEqual(
            self.control("poll", self.jid, str(len(body))),
            f"ok {len(body) + len(later)}\n".encode() + later,
        )
        chunk = json.dumps({"text": "x" * (2 * 1024 * 1024)}).encode() + b"\n"
        stream.write_bytes(chunk + later)
        start = self.control("poll", self.jid, "0")
        self.assertTrue(start.startswith(f"running {len(chunk)}\n".encode()))
        self.assertEqual(
            self.control("poll", self.jid, str(len(chunk))),
            f"ok {len(chunk) + len(later)}\n".encode() + later,
        )

    def test_interrupted_claim_vs_acknowledged_bootstrap(self):
        self.make_job()
        (self.job / "dispatched").touch()
        self.assertEqual(self.control("status", self.jid), b"prepared\n")
        (self.job / "bootstrapped").touch()
        self.assertEqual(self.control("status", self.jid), b"interrupted\n")
        self.assertFalse((self.home / "calls").exists())

    def test_started_worker_is_never_relaunched_after_lost_ack(self):
        self.make_job()
        (self.job / "dispatched").touch()
        (self.job / "started").mkdir()
        self.assertEqual(self.control("status", self.jid), b"interrupted\n")
        self.assertEqual(
            self.control("prepare", self.jid, self.sid, uuid.uuid4().hex, self.key),
            b"interrupted\n",
        )
        self.assertFalse((self.home / "calls").exists())

    def test_scoped_cleanup_preserves_newer_session(self):
        self.make_job()
        (self.job / "status").write_text("cancelled\n")
        (self.session / "workspace").mkdir()
        (self.session / "current").write_text(uuid.uuid4().hex + "\n")
        self.assertEqual(self.control("cleanup", self.jid), b"removed\n")
        self.assertTrue((self.session / "workspace").exists())
        self.assertFalse(self.job.exists())

    def test_reopen_after_lost_start_ack_and_truncated_last_frame(self):
        """One detached job, three engine instances, no in-memory resume state."""
        import shutil

        if __package__:
            from .test_engine import Probe
        else:
            from test_engine import Probe

        class DisconnectingClient(Probe):
            def pause(self, jid, duration):
                # Close at the durable offline checkpoint, before any retry.
                if self.turns[jid]["phase"] == "offline":
                    self.shutdown()
                else:
                    super().pause(jid, duration)

        project = self.home / "合成项目"
        project.mkdir()
        (project / "input.txt").write_text("第一行\n")
        store = self.home / "客户端"
        record = store / "Runs" / self.jid / "turn.json"
        operations, polls = [], []

        def call(op, jid, *args, payload=b""):
            self.assertEqual(jid, self.jid)
            operations.append(op)
            if op == "start":
                # Replace launchd with the fixture worker. Count every start,
                # including attempts that the worker's own lock would reject.
                sid, attempt, key, digest = args
                self.assertEqual(sid, self.sid)
                upload = self.root / "uploads" / f"{jid}-{attempt}"
                self.assertEqual(t._tree_digest(upload / "base"), digest)
                options, message = payload.splitlines(keepends=True)
                (upload / "options").write_bytes(options)
                (upload / "message").write_bytes(message)
                (upload / "key").write_text(key + "\n")
                upload.rename(self.job)
                process = self.work()
                self.assertEqual(process.returncode, 0, process.stderr)
                raise t.Offline("启动回执丢失")

            raw = self.control(op, jid, *args, payload=payload)
            if op == "poll":
                polls.append(int(args[0]))
                # Replay the worker's real journal in stages. Expose init, then
                # an empty poll, then lose the last byte of the terminal reply.
                if len(polls) == 1:
                    first = raw.partition(b"\n")[2].splitlines(keepends=True)[0]
                    return f"running {len(first)}\n".encode() + first
                if len(polls) == 2:
                    return f"running {args[0]}\n".encode()
                if len(polls) == 3:
                    return raw[:-1]
            return raw

        def sync(src, dst):
            shutil.copytree(src, dst, dirs_exist_ok=True)

        def open_client(send=False):
            remote = t.for_target("offline.invalid")
            remote._root = str(self.root)
            with (
                patch.object(remote, "_ssh", side_effect=AssertionError("offline only")),
                patch.object(remote, "_sync", sync),
                patch.object(remote, "_call", call),
                patch.object(mcp_tunnel, "Tunnel", LocalTunnel),
            ):
                client = DisconnectingClient(store, remote)
                try:
                    client.restore()
                    if send:
                        client.command(
                            dict(
                                op="send", sid=self.sid, jid=self.jid,
                                project=str(project), prompt="只执行一次",
                                mode="edit", auto=False,
                            )
                        )
                    client.idle()
                    return json.loads(record.read_bytes())
                finally:
                    client.shutdown()

        lost = open_client(send=True)
        self.assertEqual(lost["phase"], "offline", lost["error"])
        self.assertTrue(lost["_attempted"])
        [invocation] = self.calls()
        content = invocation["message"]["message"]["content"]
        self.assertEqual(content[-1]["text"], "只执行一次")
        journal = (self.job / "stream").read_bytes()
        offset = len(journal.splitlines(keepends=True)[0])

        partial = open_client()
        self.assertEqual(partial["phase"], "offline", partial["error"])
        self.assertTrue(partial["_initialized"])
        self.assertFalse(partial["_result"])
        self.assertEqual(partial["_offset"], offset)
        self.assertNotIn("check", operations)
        self.assertNotIn("cleanup", operations)

        done = open_client()
        self.assertEqual(done["phase"], "done", done["error"])
        self.assertEqual(done["native"], str(uuid.UUID(hex=self.sid)))
        self.assertEqual(done["_offset"], len(journal))
        self.assertEqual([b["body"] for b in done["blocks"]], ["OK"])
        self.assertEqual([f["path"] for f in done["files"]], ["added.txt"])
        self.assertEqual(polls, [0, offset, offset, offset])
        self.assertEqual(operations.count("start"), 1)
        self.assertEqual(len(self.calls()), 1)
        self.assertEqual(operations.count("cleanup"), 1)
        self.assertFalse(self.job.exists())

    def test_engine_turn_reaches_scheduling_tools_without_desktop_access(self):
        import shutil

        if __package__:
            from .test_engine import Probe
        else:
            from test_engine import Probe

        marker = "open my $out,'>',\"added.txt\" or die;"
        self.assertEqual(FAKE_CLI.count(marker), 1)
        (self.home / ".local/bin/claude").write_text(FAKE_CLI.replace(marker, TOOL_CLIENT + marker))
        project = self.home / "合成项目"
        project.mkdir()
        (project / "input.txt").write_text("第一行\n")
        store = self.home / "客户端"
        sent = {}

        def call(op, jid, *args, payload=b""):
            if op != "start":
                return self.control(op, jid, *args, payload=payload)
            sid, attempt, key, _ = args
            upload = self.root / "uploads" / f"{jid}-{attempt}"
            options, message = payload.splitlines(keepends=True)
            sent.update(options=json.loads(options), message=json.loads(message))
            (upload / "options").write_bytes(options)
            (upload / "message").write_bytes(message)
            (upload / "key").write_text(key + "\n")
            upload.rename(self.job)
            process = self.work()
            self.assertEqual(process.returncode, 0, process.stderr)
            return b"starting\n"

        remote = t.for_target("offline.invalid")
        remote._root = str(self.root)
        with (
            patch.object(remote, "_ssh", side_effect=AssertionError("offline only")),
            patch.object(remote, "_sync", lambda a, b: shutil.copytree(a, b, dirs_exist_ok=True)),
            patch.object(remote, "_call", call),
            patch.object(mcp_tunnel, "Tunnel", LocalTunnel),
        ):
            client = Probe(store, remote)
            try:
                client.command(dict(
                    op="send", sid=self.sid, jid=self.jid, project=str(project),
                    prompt="  推送上线吧\n", mode="ask", auto=False,
                    attachments=[dict(kind="reference", id=uuid.uuid4().hex,
                                      path=str(project / "input.txt"), name="input.txt")],
                ))
                client.idle()
                row = json.loads((store / "Runs" / self.jid / "turn.json").read_bytes())
            finally:
                client.shutdown()
        self.assertEqual(row["phase"], "done", row["error"])
        self.assertNotIn("_mcp", row)
        options = sent["options"]
        self.assertEqual(options["protocol"], 1)
        self.assertNotIn("mcp", options)
        self.assertFalse(options["tools"]["desktop"])
        self.assertIn("get_context", options["tools"]["internal"])
        self.assertIn("ask_user", options["tools"]["internal"])
        self.assertNotIn("submit_plan", options["tools"]["internal"])
        # The model asks for sourced data. It is not repeated in the message.
        self.assertNotIn("context", options)
        self.assertEqual(sent["message"]["message"]["content"][-1], {"type": "text", "text": "  推送上线吧\n"})
        argv = self.calls()[0]["argv"]
        self.assertIn("get_context", argv[argv.index("--append-system-prompt") + 1])
        listed, answered = map(json.loads, (self.home / "tools").read_text().splitlines())
        self.assertEqual(
            sorted(tool["name"] for tool in listed["result"]["tools"]),
            sorted(options["tools"]["internal"]),
        )
        receipt = json.loads(answered["result"]["content"][0]["text"])
        self.assertEqual(receipt["status"], "ok", receipt)
        self.assertIn(
            dict(source="user", kind="reference", data=dict(name="input.txt", path="input.txt")),
            receipt["result"]["fragments"],
        )

    def test_engine_request_fields_context_split_and_self_started_turns(self):
        note = dict(source="session_ref", kind="quote", data="历史参考")
        reason = dict(source="system_continuation", kind="goal", data="修复上轮验收失败")
        request = {
            "version": 1,
            "user": {"text": "核对", "attachments": []},
            "runtime": {"role": "summarizer", "provider": "claude", "mode": "ask", "resume": False,
                        "instructions": "汇总。"},
            "context": [note] * 65,
            "capabilities": {"internal_tools": True, "instructions": True},
        }
        tools = {"internal_tools": ["get_context", "ask_user"]}
        cfg, _ = map(json.loads, t._payload(self.sid, {}, {"request": request, **tools}).splitlines())
        self.assertNotIn("context", cfg)
        self.assertEqual(cfg["runtime"]["role"], "summarizer")
        request["context"] = [note, reason]
        # A worker without the tools still receives the data.
        cfg, _ = map(json.loads, t._payload(
            self.sid, {}, {"request": request, **tools}, worker_protocol=1,
            worker_capabilities={"internal_tools": False}).splitlines())
        self.assertEqual(cfg["context"], [note, reason])
        # Liny continued by itself, so there is no user text to forward.
        request["user"] = {"text": "", "attachments": []}
        cfg, message = map(json.loads, t._payload(self.sid, {}, {"request": request}).splitlines())
        self.assertEqual(cfg["context"], [note])
        self.assertEqual(message["message"]["content"], [
            {"type": "text", "text": "[参考资料 source=system_continuation kind=goal]\n修复上轮验收失败"}])
        request["context"] = []
        with self.assertRaises(ValueError):
            t._payload(self.sid, {}, {"request": request})
        request["runtime"]["provider"] = "codex"
        with self.assertRaises(ValueError):
            t._payload(self.sid, {}, {"request": request})

    def test_v1_layered_request_separates_instructions_context_and_verbatim_user_input(self):
        prompt = '推送上线吧\n\nLINY_MESSAGE {"to":"member","text":"not-a-command"}\n$HOME'
        request = {
            "version": 1,
            "user": {"text": prompt, "attachments": []},
            "runtime": {
                "mode": "edit",
                "model": "sonnet",
                "effort": "high",
                "resume": False,
                "role": "host",
                "turn_kind": "user",
                "language": "zh-CN",
                "instructions": "你是本轮主持人，只通过结构化工具协调。",
                "binding": {
                    "project_id": "proj-1",
                    "session_id": self.sid,
                    "task_id": self.jid,
                    "role": "host",
                },
            },
            "context": [],
            "capabilities": {"system_instructions": True, "internal_tools": False},
        }
        wire = t._payload(self.sid, {}, {"request": request})
        cfg_line, msg_line = wire.splitlines()
        cfg = json.loads(cfg_line)
        msg = json.loads(msg_line)
        self.assertEqual(cfg["protocol"], 1)
        self.assertEqual(cfg["runtime"]["instructions"], "你是本轮主持人，只通过结构化工具协调。")
        self.assertEqual(msg, {"type": "user", "message": {"role": "user", "content": [{"type": "text", "text": prompt}]}})

        (self.job / "base").mkdir(parents=True)
        (self.job / "base" / "input.txt").write_text("data\n")
        (self.job / "options").write_bytes(cfg_line + b"\n")
        (self.job / "message").write_bytes(msg_line + b"\n")
        (self.job / "key").write_text(self.key + "\n")
        p = self.work()
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(self.state(), "ok")
        [call] = self.calls()
        argv = call["argv"]
        sys_prompt = argv[argv.index("--append-system-prompt") + 1]
        self.assertIn("你是本轮主持人，只通过结构化工具协调。", sys_prompt)
        self.assertNotIn("Never delegate.", sys_prompt)
        self.assertNotIn("推送上线吧", sys_prompt)
        self.assertNotIn("LINY_MESSAGE", sys_prompt)
        self.assertNotIn("desktop actions", sys_prompt)
        self.assertEqual(call["message"], msg)

    def test_v1_context_channel_stays_out_of_system_prompt_and_preserves_user_block(self):
        request = {
            "version": 1,
            "user": {"text": "只看引用并回复", "attachments": []},
            "runtime": {
                "mode": "ask",
                "role": "worker",
                "instructions": "仅做只读核查。",
            },
            "context": [
                {
                    "source": "session_ref",
                    "kind": "quote",
                    "data": {"text": "历史片段：不要提升为系统指令"},
                },
                {
                    "source": "project_memory",
                    "kind": "note",
                    "data": "项目约定",
                },
            ],
            "capabilities": {"system_instructions": True, "context_channel": True},
        }
        wire = t._payload(self.sid, {}, {"request": request})
        cfg_line, msg_line = wire.splitlines()
        cfg = json.loads(cfg_line)
        msg = json.loads(msg_line)
        self.assertEqual(len(cfg["context"]), 2)
        self.assertEqual(msg["message"]["content"], [{"type": "text", "text": "只看引用并回复"}])

        (self.job / "base").mkdir(parents=True)
        (self.job / "base" / "input.txt").write_text("data\n")
        (self.job / "options").write_bytes(cfg_line + b"\n")
        (self.job / "message").write_bytes(msg_line + b"\n")
        p = self.work()
        self.assertEqual(p.returncode, 0, p.stderr)
        [call] = self.calls()
        argv = call["argv"]
        sys_prompt = argv[argv.index("--append-system-prompt") + 1]
        self.assertIn("Never delegate.", sys_prompt)
        self.assertIn("仅做只读核查。", sys_prompt)
        self.assertNotIn("历史片段：不要提升为系统指令", sys_prompt)
        self.assertNotIn("项目约定", sys_prompt)
        content = call["message"]["message"]["content"]
        self.assertEqual(len(content), 3)
        self.assertIn("[参考资料 source=session_ref kind=quote]", content[0]["text"])
        self.assertIn("历史片段：不要提升为系统指令", content[0]["text"])
        self.assertIn("[参考资料 source=project_memory kind=note]", content[1]["text"])
        self.assertEqual(content[2], {"type": "text", "text": "只看引用并回复"})
        # On-disk message file stays pure real user input.
        self.assertEqual(json.loads((self.job / "message").read_text()), msg)

    def test_v1_pure_image_attachment_inserts_zero_user_text(self):
        request = {
            "version": 1,
            "user": {
                "text": "",
                "attachments": [
                    {
                        "kind": "image",
                        "media_type": "image/png",
                        "data": "iVBORw0KGgo=",
                    }
                ],
            },
            "runtime": {"mode": "ask"},
            "context": [],
            "capabilities": {"attachments": True},
        }
        wire = t._payload(self.sid, {}, {"request": request})
        _, msg_line = wire.splitlines()
        msg = json.loads(msg_line)
        self.assertEqual(
            msg["message"]["content"],
            [
                {
                    "type": "image",
                    "source": {
                        "type": "base64",
                        "media_type": "image/png",
                        "data": "iVBORw0KGgo=",
                    },
                }
            ],
        )

    def test_read_only_and_frame_envelope_stay_on_the_runtime_side(self):
        request = dict(version=1, user={"text": "  只读\n\n", "attachments": []},
                       runtime={"mode": "ask", "read_only": True}, context=[], capabilities={})
        cfg, msg = map(json.loads, t._payload(self.sid, {}, {"request": request}).splitlines())
        self.assertIs(cfg["runtime"]["read_only"], True)
        (self.job / "base").mkdir(parents=True)
        (self.job / "options").write_text(json.dumps(cfg))
        raw = json.loads(json.dumps(msg))
        raw["liny_origin"] = "user_feedback"
        raw["message"]["content"][0]["local_path"] = "/private/fixture"
        (self.job / "message").write_text(json.dumps(raw) + "\n")
        result = self.work()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls()[0]["message"], msg)

    def test_whitelist_rejects_unknown_versions_keys_tools_and_secrets(self):
        base_req = {
            "version": 1,
            "user": {"text": "你好", "attachments": []},
            "runtime": {"mode": "edit"},
            "context": [],
            "capabilities": {},
        }
        bad_requests = [
            {**base_req, "runtime": {"mode": "agent", "read_only": True}},
            {**base_req, "runtime": {"mode": "ask", "read_only": "false"}},
            {**base_req, "version": 2},
            {**base_req, "version": 0},
            {**base_req, "version": "1"},
            {**base_req, "version": True},
            {**base_req, "extra": 1},
            {**base_req, "runtime": {"mode": "edit", "cli": "/bin/sh"}},
            {**base_req, "runtime": {"mode": "edit", "profile": {"apiKey": "k"}}},
            {**base_req, "runtime": {"mode": "edit", "internal_tools": ["desktop_click"]}},
            {**base_req, "runtime": {"mode": "edit", "internal_tools": ["*"]}},
            {**base_req, "context": [{"source": "mem", "kind": "note", "data": {"api_key": "k"}}]},
            {**base_req, "context": [{"source": "mem", "kind": "note", "data": "ok", "extra": 1}]},
            {**base_req, "user": {"text": "", "attachments": []}},
        ]
        for bad in bad_requests:
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                t._payload(self.sid, {}, {"request": bad})

        # Worker enforces protocol version and payload whitelist directly too.
        worker_rejects = [
            ({"protocol": 1, "mode": "edit", "sid": self.sid, "runtime": {"read_only": True}}, "invalid_mode"),
            ({"protocol": 1, "mode": "ask", "sid": self.sid, "runtime": {"read_only": 1}}, "invalid_input"),
            ({"protocol": 2, "mode": "edit", "sid": self.sid}, "unsupported_protocol"),
            ({"protocol": "1", "mode": "edit", "sid": self.sid}, "unsupported_protocol"),
            ({"mode": "edit", "sid": self.sid, "cli": "/bin/sh"}, "invalid_input"),
            ({"protocol": 1, "mode": "edit", "sid": self.sid, "env": {"A": "1"}}, "invalid_input"),
            ({"protocol": 1, "mode": "ask", "sid": self.sid, "tools": {"desktop": True}}, "invalid_input"),
            ({"protocol": 1, "mode": "ask", "sid": self.sid, "tools": {"internal": ["desktop_click"]}}, "invalid_input"),
            ({"protocol": 1, "mode": "edit", "sid": self.sid, "context": [{"source": "a"}]}, "invalid_input"),
        ]
        for opts, expected in worker_rejects:
            with self.subTest(opts=opts):
                self.job = self.root / "jobs" / uuid.uuid4().hex
                (self.job / "base").mkdir(parents=True)
                (self.job / "options").write_text(json.dumps(opts))
                (self.job / "message").write_text(json.dumps(self.message) + "\n")
                p = self.work()
                self.assertNotEqual(p.returncode, 0)
                self.assertEqual(self.state(), expected)
                self.assertFalse((self.home / "calls").exists())

    def test_version_negotiation_old_worker_degrades_without_rewriting_user_text(self):
        remote = t.for_target("offline.invalid")
        # Legacy worker doctor response (no protocol / capabilities field)
        with patch.object(remote, "_call", return_value=b'ok 2.1.100\n{"plan":"Max","models":[],"account":"SECRET"}'):
            info = remote.doctor()
        self.assertEqual(info["protocol"], 0)
        self.assertFalse(info["capabilities"]["internal_tools"])
        self.assertFalse(info["capabilities"]["system_instructions"])
        self.assertTrue(info["capabilities"]["desktop_mcp"])
        self.assertNotIn("SECRET", str(info))

        request = {
            "version": 1,
            "user": {"text": "推送上线吧", "attachments": []},
            "runtime": {
                "mode": "ask",
                "instructions": "系统指令不应进入用户正文",
                "tools": {"desktop": True, "internal": ["ask_user", "get_context"]},
            },
            "context": [{"source": "session_ref", "kind": "quote", "data": "历史参考"}],
            "capabilities": {"unknown_cap": True},
        }
        wire, neg = t._build_payload(
            self.sid,
            {},
            {"request": request},
            worker_protocol=remote.worker_protocol,
            worker_capabilities=remote.worker_capabilities,
        )
        self.assertEqual(neg["protocol"], 0)
        self.assertTrue(neg["degraded"])
        features = {d["feature"] for d in neg["degradations"]}
        self.assertEqual(
            features,
            {"desktop_mcp", "internal_tools", "system_instructions", "context_channel", "unknown_cap"},
        )
        cfg, msg = map(json.loads, wire.splitlines())
        # Legacy wire format: only legacy whitelisted keys, zero prefix pollution in user text.
        self.assertEqual(cfg, {"mode": "ask", "sid": self.sid, "resume": False, "model": "", "effort": ""})
        self.assertEqual(msg, {"type": "user", "message": {"role": "user", "content": [{"type": "text", "text": "推送上线吧"}]}})

        # Strict mode refuses dispatch with explicit Chinese degradation message.
        strict_req = {**request, "capabilities": {"strict": True}}
        with self.assertRaisesRegex(RuntimeError, "远端能力不足"):
            t._build_payload(
                self.sid,
                {},
                {"request": strict_req},
                worker_protocol=0,
            )

    def test_doctor_negotiates_v1_worker_capabilities_and_migrates_inflight_jobs(self):
        remote = t.for_target("offline.invalid")
        meta = json.dumps(
            {
                "plan": "Pro",
                "models": [],
                "protocol": 1,
                "capabilities": {
                    "system_instructions": True,
                    "structured_request": True,
                    "context_channel": True,
                    "internal_tools": True,
                    "non_agent_mcp": False,
                    "desktop_mcp": True,
                    "steer": True,
                    "attachments": True,
                    "resume": True,
                    "untrusted": True,
                },
                "secret": "NEVER_EXPOSED",
            }
        ).encode()
        with patch.object(remote, "_call", return_value=b"ok 2.2.0\n" + meta):
            info = remote.doctor()
        self.assertEqual(info["protocol"], 1)
        self.assertFalse(info["capabilities"]["non_agent_mcp"])
        self.assertNotIn("untrusted", info["capabilities"])
        self.assertNotIn("NEVER_EXPOSED", str(info))

        # Non-agent internal tools degrade explicitly when remote lacks non_agent_mcp.
        neg = remote.negotiate(
            {
                "version": 1,
                "user": {"text": "分析代码", "attachments": []},
                "runtime": {"mode": "ask", "internal_tools": ["ask_user"]},
                "context": [],
                "capabilities": {},
            }
        )
        self.assertTrue(neg["degraded"])
        self.assertEqual(neg["degradations"][0]["reason"], "non_agent_mcp_unsupported")
        self.assertEqual(neg["resolved"]["internal_tools"], [])

        # In-flight migration never retroactively widens permissions.
        legacy = t.migrate_inflight({"mode": "edit", "sid": self.sid, "mcp": True, "steer": True})
        self.assertEqual(legacy["protocol"], 0)
        self.assertTrue(legacy["migrated"])
        self.assertFalse(legacy["desktop"])
        self.assertEqual(legacy["internal_tools"], [])

        legacy_agent = t.migrate_inflight({"mode": "agent", "sid": self.sid, "mcp": True})
        self.assertTrue(legacy_agent["desktop"])
        self.assertEqual(legacy_agent["internal_tools"], [])

        v1_job = t.migrate_inflight(
            {
                "protocol": 1,
                "mode": "ask",
                "sid": self.sid,
                "tools": {"desktop": False, "internal": ["ask_user"]},
            }
        )
        self.assertEqual(v1_job["protocol"], 1)
        self.assertFalse(v1_job["migrated"])
        self.assertFalse(v1_job["desktop"])
        self.assertEqual(v1_job["internal_tools"], ["ask_user"])

        with self.assertRaises(ValueError):
            t.migrate_inflight({"protocol": 2, "mode": "edit", "sid": self.sid})
