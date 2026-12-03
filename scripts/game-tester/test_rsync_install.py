"""Offline tests for the rsync installs of the game tester. Run:  python3 -I test_rsync_install.py

Nothing here contacts the real file server or any other host. A wrapper script stands in for the rsync program: it maps
rsync://files.vpn.isaserver.net/repository/ to a local fixture folder, records every argument list, and can be told to
fail; the real rsync still does the copying. The installation itself runs through the agent's own code
(GSE/Installation.pm), so these tests need perl and the agent folder this file sits in.

The same file is used in the Linux and the Windows agent. The agent's operating system is read from its layout."""
import contextlib
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
import unittest.mock
from argparse import Namespace
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("gse_game_test", str(HERE / "gse_game_test.py"))
gt = importlib.util.module_from_spec(spec)
sys.modules["gse_game_test"] = gt
spec.loader.exec_module(gt)

AGENT = HERE.parent.parent
LIB = AGENT / "AgentScripts" if (AGENT / "AgentScripts" / "GSE" / "Installation.pm").is_file() else AGENT
OS_NAME = "windows" if LIB.name == "AgentScripts" else "linux"
SOURCE = f"rsync://files.vpn.isaserver.net/repository/games/testgame/{OS_NAME}/"
HAVE_TOOLS = bool(shutil.which("perl")) and os.path.exists("/usr/bin/rsync")

WRAPPER = r'''#!/bin/bash
# Stands in for rsync: maps the repository to a local folder, records the arguments, can fail.
args=(); listonly=0
for a in "$@"; do
  case "$a" in
    rsync://files.vpn.isaserver.net/repository/*) a="$GSE_TEST_REPO/${a#rsync://files.vpn.isaserver.net/repository/}" ;;
    --list-only) listonly=1 ;;
  esac
  case "$a" in --contimeout=*) continue ;; esac
  args+=("$a")
done
{ printf '%s\n' "ARGS-BEGIN"; printf '%s\n' "$@"; printf '%s\n' "ARGS-END"; } >> "$GSE_TEST_LOG"
case "${GSE_TEST_MODE:-real}" in
  fail:*) [ $listonly = 0 ] && exit "${GSE_TEST_MODE#fail:}" ;;
esac
exec /usr/bin/rsync "${args[@]}"
'''

FAKE_GAME = '''#!/usr/bin/env python3
import signal, socket, sys
port = int(sys.argv[1])
srv = socket.socket()
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", port))
srv.listen(5)
signal.signal(signal.SIGTERM, lambda *a: sys.exit(0))
open("server.log", "a").write("fake game listening on %d\\n" % port)
while True:
    conn, _ = srv.accept()
    conn.close()
'''


def game_xml(root_extra="", platform_extra="", installer="rsync", platform_installer="", exe="server", exe_location="",
             post_install="", mods="", console_log="server.log", key="testgame", pre_install=""):
    platform_installer_tag = f"<installer>{platform_installer}</installer>" if platform_installer else ""
    location = f"<exe_location>{exe_location}</exe_location>" if exe_location else ""
    post = f"<post_install><![CDATA[{post_install}]]></post_install>" if post_install else ""
    pre = f"<pre_install><![CDATA[{pre_install}]]></pre_install>" if pre_install else ""
    return f"""<?xml version="1.0"?>
<game_config>
  <game_key>{key}</game_key>
  <game_name>Test game</game_name>
  <installer>{installer}</installer>
  {root_extra}
  {mods}
  <os>
    <{OS_NAME} arch="64">
      {platform_installer_tag}
      {platform_extra}
      <exe>{exe}</exe>
      {location}
      <cli_template>%PORT%</cli_template>
      <console_log>{console_log}</console_log>
      {pre}
      {post}
    </{OS_NAME}>
  </os>
</game_config>
"""


STEAM_MODS = ('<mods><mod key="main"><name>Main</name><installer_name>740</installer_name>'
              '<installer_login>anonymous</installer_login><betaname>beta1</betaname></mod></mods>')


def source_for(key, os_name=None):
    return f"rsync://files.vpn.isaserver.net/repository/games/{key}/{os_name or OS_NAME}/"


class Env:
    """One temporary folder with the fixture repository, the rsync wrapper and a work folder."""

    def __init__(self):
        self.root = Path(tempfile.mkdtemp(prefix="gse-rsync-test-"))
        self.repo = self.root / "repo"
        game = self.repo / "games" / "testgame" / OS_NAME
        (game / "config").mkdir(parents=True)
        (game / "saves").mkdir()
        (game / "server").write_text(FAKE_GAME)
        (game / "server").chmod(0o755)
        (game / "server.cfg").write_text("default config\n")
        (game / "config" / "server.ini").write_text("default ini\n")
        (game / "readme.txt").write_text("version 2\n")
        (game / "saves" / "world.dat").write_text("default world\n")
        (self.repo / "games" / "emptygame" / OS_NAME).mkdir(parents=True)
        self.game = game
        self.wrapper = self.root / "bin" / "rsync"
        self.wrapper.parent.mkdir()
        self.wrapper.write_text(WRAPPER)
        self.wrapper.chmod(0o755)
        self.log = self.root / "rsync_calls.log"
        self.work = self.root / "work"
        self.reports = self.root / "reports"
        (self.work / "homes").mkdir(parents=True)
        (self.work / "fakehome").mkdir()
        self.reports.mkdir()
        os.environ["GSE_TEST_REPO"] = str(self.repo)
        os.environ["GSE_TEST_LOG"] = str(self.log)
        os.environ["GSE_TEST_MODE"] = "real"

    def close(self):
        os.environ["GSE_TEST_MODE"] = "real"
        shutil.rmtree(self.root, ignore_errors=True)

    def xml(self, text, name="testgame"):
        path = self.root / f"{name}.xml"
        path.write_text(text)
        return path

    def args(self, **extra):
        values = dict(agent_dir=str(LIB), rsync_binary=str(self.wrapper), install_timeout=120, os=OS_NAME)
        values.update(extra)
        return Namespace(**values)

    def install(self, xml_text, mode="install", fresh=True, **extra):
        """Runs install_rsync for the plan in xml_text. Returns (plan, rec, home, result dict or StageFail)."""
        plan = gt.load_plan(self.xml(xml_text), OS_NAME)
        home = self.work / "homes" / plan["game_key"]
        if fresh:
            shutil.rmtree(home, ignore_errors=True)
        (home / "gamefiles").mkdir(parents=True, exist_ok=True)
        outdir = self.reports / plan["game_key"]
        outdir.mkdir(parents=True, exist_ok=True)
        rec = gt.Recorder(outdir, gt.Progress(None))
        try:
            outcome = gt.install_rsync(plan, self.work, home, home / "gamefiles", self.args(**extra), self.work / "fakehome", outdir, rec,
                                       gt.Progress(None), install_mode=mode)
        except gt.StageFail as e:
            outcome = e
        rec.close()
        return plan, rec, home, outcome

    def rsync_calls(self):
        return self.log.read_text() if self.log.exists() else ""


class PlanTests(unittest.TestCase):
    def plan(self, text):
        d = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, d, True)
        path = Path(d) / "g.xml"
        path.write_text(text)
        return gt.load_plan(path, OS_NAME)

    def test_rsync_plan_from_root_keeps_old_fields_and_adds_new(self):
        plan = self.plan(game_xml(root_extra=f"<rsync_source>{SOURCE}</rsync_source><rsync_protect>server.cfg\nsaves/</rsync_protect>",
                                  exe_location="bin", post_install="echo hi"))
        for field in ("installer", "game_key", "exe", "exe_location", "post_install", "os_available", "os_missing"):
            self.assertIn(field, plan)
        self.assertEqual((plan["installer"], plan["game_key"], plan["exe"], plan["exe_location"]), ("rsync", "testgame", "server", "bin"))
        self.assertEqual(plan["post_install"], "echo hi")
        self.assertEqual(plan["os_available"], [OS_NAME])
        self.assertFalse(plan["os_missing"])
        self.assertEqual(plan["rsync_source"], SOURCE)
        self.assertEqual(plan["rsync_key"], "testgame")
        self.assertEqual(plan["rsync_protect"], ["server.cfg", "saves/"])

    def test_platform_block_overrides_root(self):
        plan = self.plan(game_xml(root_extra=f"<rsync_source>{source_for('rootkey')}</rsync_source><rsync_protect>root.cfg</rsync_protect>",
                                  platform_extra=f"<rsync_source>{source_for('platkey')}</rsync_source><rsync_protect>plat.cfg</rsync_protect>"))
        self.assertEqual((plan["rsync_key"], plan["rsync_protect"]), ("platkey", ["plat.cfg"]))

    def test_root_source_is_used_when_the_platform_has_none(self):
        plan = self.plan(game_xml(root_extra=f"<rsync_source>{source_for('rootkey')}</rsync_source>", installer="steamcmd", platform_installer="rsync"))
        self.assertEqual((plan["installer"], plan["rsync_key"]), ("rsync", "rootkey"))

    def test_steamcmd_platform_ignores_inherited_rsync(self):
        # the root still carries an rsync_source that would be refused and an unsafe protect path: neither may matter
        plan = self.plan(game_xml(root_extra="<rsync_source>http://evil.example/x</rsync_source><rsync_protect>../x</rsync_protect>",
                                  installer="rsync", platform_installer="steamcmd", mods=STEAM_MODS))
        self.assertEqual(plan["installer"], "steamcmd")
        self.assertEqual((plan["rsync_source"], plan["rsync_key"], plan["rsync_protect"]), ("", "", []))
        self.assertEqual(plan["mod"]["installer_name"], "740")   # the Steam fields stay intact

    def test_rsync_platform_ignores_inherited_steam_fields(self):
        plan = self.plan(game_xml(root_extra=f"<rsync_source>{SOURCE}</rsync_source>", installer="steamcmd", platform_installer="rsync", mods=STEAM_MODS))
        self.assertEqual(plan["installer"], "rsync")
        for m in plan["mods"]:
            self.assertEqual((m["installer_name"], m["installer_login"], m["betaname"], m["betapwd"]), ("", "", "", ""))
        self.assertEqual(plan["mod"]["installer_name"], "")

    def test_copy_and_steamcmd_plans_have_no_rsync_fields(self):
        for installer in ("steamcmd", "copy"):
            plan = self.plan(game_xml(installer=installer, mods=STEAM_MODS))
            self.assertEqual((plan["installer"], plan["rsync_source"], plan["rsync_protect"]), (installer, "", []))
            self.assertEqual(plan["mod"]["installer_name"], "740")

    def test_other_platform_is_not_read(self):
        other = "windows" if OS_NAME == "linux" else "linux"
        text = game_xml(root_extra=f"<rsync_source>{SOURCE}</rsync_source>").replace(
            "</os>", f"<{other}><exe>x</exe><rsync_source>garbage</rsync_source></{other}></os>")
        self.assertEqual(self.plan(text)["rsync_key"], "testgame")

    def test_missing_source_is_refused(self):
        with self.assertRaises(ValueError):
            self.plan(game_xml())

    def test_invalid_sources_are_refused(self):
        other = "windows" if OS_NAME == "linux" else "linux"
        base = "rsync://files.vpn.isaserver.net/repository/games/"
        bad = {
            "other host": f"rsync://files.example.com/repository/games/testgame/{OS_NAME}/",
            "other module": f"rsync://files.vpn.isaserver.net/other/games/testgame/{OS_NAME}/",
            "other scheme": f"http://files.vpn.isaserver.net/repository/games/testgame/{OS_NAME}/",
            "traversal": f"{base}../testgame/{OS_NAME}/",
            "traversal in key": f"{base}testgame/../{OS_NAME}/",
            "encoded traversal": f"{base}%2e%2e/testgame/{OS_NAME}/",
            "encoded key": f"{base}test%67ame/{OS_NAME}/",
            "no trailing slash": f"{base}testgame/{OS_NAME}",
            "wrong os": f"{base}testgame/{other}/",
            "os typo": f"{base}testgame/solaris/",
            "no os": f"{base}testgame/",
            "below os dir": f"{base}testgame/{OS_NAME}/bin/",
            "userinfo": f"rsync://user@files.vpn.isaserver.net/repository/games/testgame/{OS_NAME}/",
            "userinfo and password": f"rsync://user:pw@files.vpn.isaserver.net/repository/games/testgame/{OS_NAME}/",
            "port": f"rsync://files.vpn.isaserver.net:873/repository/games/testgame/{OS_NAME}/",
            "query": f"{base}testgame/{OS_NAME}/?x=1",
            "fragment": f"{base}testgame/{OS_NAME}/#x",
            "shell characters": f"{base}testgame/{OS_NAME}/;rm",
            "space": f"{base}test game/{OS_NAME}/",
            "backslash": f"{base}testgame\\{OS_NAME}/",
            "reserved key": f"{base}logs/{OS_NAME}/",
            "key starts with a dot": f"{base}.hidden/{OS_NAME}/",
            "device name": f"{base}CON/{OS_NAME}/",
            "double slash": f"{base}testgame//{OS_NAME}/",
        }
        for name, source in bad.items():
            with self.subTest(name):
                key, error = gt.validate_rsync_source(source, OS_NAME)
                self.assertTrue(error and not key, f"{name} was accepted")
                with self.assertRaises(ValueError):
                    self.plan(game_xml(root_extra=f"<rsync_source>{source}</rsync_source>"))

    def test_invalid_protect_paths_are_refused(self):
        for bad in ("/etc/passwd", "../x", "a/../b", "a//b", "C:/x", "a\\b", "*.cfg", "a?b", "[x]", "a|b", ".gse-rsync-partial/x", "./x"):
            with self.subTest(bad):
                self.assertTrue(gt.parse_protected_files(bad)[1])
                with self.assertRaises(ValueError):
                    self.plan(game_xml(root_extra=f"<rsync_source>{SOURCE}</rsync_source><rsync_protect>ok.cfg\n{bad}</rsync_protect>"))
        self.assertTrue(gt.parse_protected_files("\n".join(f"p{i}" for i in range(201)))[1])


@unittest.skipUnless(HAVE_TOOLS, "needs perl and /usr/bin/rsync")
class AgentRulesMatchTests(unittest.TestCase):
    """The tester's rules and the agent's Perl (GSE::Installation) must give the same answer for the same input."""

    def perl_answers(self, function, cases):
        script = ("use strict; use warnings; use JSON::PP; unshift @INC, $ARGV[0]; require GSE::Installation;"
                  "my $cases = decode_json($ARGV[1]); my @out;"
                  "foreach my $c (@$cases) { my @r = GSE::Installation::" + function + "(@$c);"
                  " push @out, [map { defined $_ ? (ref $_ ? $_ : \"$_\") : undef } @r]; }"
                  "print encode_json(\\@out);")
        out = subprocess.run(["perl", "-e", script, str(LIB), json.dumps(cases)], stdout=subprocess.PIPE, check=True, universal_newlines=True).stdout
        return json.loads(out)

    def test_sources(self):
        other = "windows" if OS_NAME == "linux" else "linux"
        base = "rsync://files.vpn.isaserver.net/repository/games/"
        sources = [SOURCE, source_for("a.b-c_d"), source_for("urban_terror_4"), f"{base}testgame/{other}/", f"{base}testgame/{OS_NAME}",
                   f"{base}../x/{OS_NAME}/", f"{base}%2e%2e/x/{OS_NAME}/", f"rsync://u@files.vpn.isaserver.net/repository/games/x/{OS_NAME}/",
                   f"rsync://files.vpn.isaserver.net:1/repository/games/x/{OS_NAME}/", f"{base}x/{OS_NAME}/?q", f"{base}logs/{OS_NAME}/",
                   f"{base}.x/{OS_NAME}/", f"{base}x./{OS_NAME}/", f"{base}NUL/{OS_NAME}/", f"{base}com1.txt/{OS_NAME}/", f"{base}{'a' * 65}/{OS_NAME}/",
                   f"{base}{'a' * 64}/{OS_NAME}/", f"{base}a..b/{OS_NAME}/", f"{base}x/{OS_NAME}/\n", "", f"{base}x/{OS_NAME}/x/"]
        answers = self.perl_answers("validate_rsync_source", [[s, OS_NAME] for s in sources])
        for source, answer in zip(sources, answers):
            with self.subTest(source):
                key, error = gt.validate_rsync_source(source, OS_NAME)
                agent_key = answer[0] if answer and answer[0] else ""
                self.assertEqual(key, agent_key, "the tester and the agent disagree")

    def test_protected_paths(self):
        texts = ["server.cfg\nsaves/", "", "  a/b  \n\n c ", "/abs", "../x", "a/../b", "a//b", "a\\b", "*", "a?", "[a]", "a:b", 'a"b', "a<b", "a|b",
                 ".gse-rsync-partial", "x/.gse-rsync-partial/y", "./x", "a/./b", "a\tb", "x" * 241, "x" * 240, "dup\ndup", "a{NEWLINE_TOKEN}b",
                 "\n".join(f"p{i}" for i in range(200)), "\n".join(f"p{i}" for i in range(201))]
        answers = self.perl_answers("parse_protected_files", [[t] for t in texts])
        for text, answer in zip(texts, answers):
            with self.subTest(text[:40]):
                paths, error = gt.parse_protected_files(text)
                agent_ok = bool(answer) and answer[0] is not None
                self.assertEqual(not error, agent_ok, "the tester and the agent disagree")
                if not error:
                    self.assertEqual(paths, json.loads(json.dumps(answer[0])))


class OutcomeTests(unittest.TestCase):
    """rsync_outcome turns the agent's record into stages: download, payload and post-install are separate."""

    def stages(self, outcome):
        return {name: res for name, res, _ in outcome["stages"]}

    def record(self, **status):
        base = {"state": "failed", "phase": "rsync", "error_code": "", "error_message": "", "bytes_transferred": 10, "attempt": 1, "exit_code": None}
        base.update(status)
        return {"accepted": True, "status": base}

    def test_completed(self):
        out = gt.rsync_outcome(self.record(state="completed", phase="done"), True)
        self.assertIsNone(out["verdict"])
        self.assertEqual(self.stages(out), {"download": "pass", "payload": "pass", "post_install": "pass"})
        self.assertEqual(self.stages(gt.rsync_outcome(self.record(state="completed", phase="done"), False))["post_install"], "skip")

    def test_failed_transfer_runs_nothing_after_it(self):
        out = gt.rsync_outcome(self.record(phase="rsync", error_code="partial_transfer", exit_code=23), True)
        self.assertEqual(out["verdict"], "FAIL_DOWNLOAD")
        self.assertEqual(self.stages(out), {"download": "fail", "payload": "skip", "post_install": "skip"})

    def test_each_failure_phase(self):
        cases = [("repository_check", "FAIL_DOWNLOAD", {"download": "fail", "payload": "skip", "post_install": "skip"}),
                 ("prepare_destination", "FAIL_INSTALL_SETUP", {"install_setup": "fail", "download": "skip", "payload": "skip", "post_install": "skip"}),
                 ("pre_install", "FAIL_PRE_INSTALL", {"pre_install": "fail", "download": "skip", "payload": "skip", "post_install": "skip"}),
                 ("verify_payload", "FAIL_PAYLOAD", {"download": "pass", "payload": "fail", "post_install": "skip"}),
                 ("post_install", "FAIL_POST_INSTALL", {"download": "pass", "payload": "skip", "post_install": "fail"}),
                 ("permissions", "FAIL_INSTALL_FINISH", {"download": "pass", "post_install": "pass", "install_finish": "fail", "payload": "skip"}),
                 ("verify_runtime", "FAIL_PAYLOAD", {"download": "pass", "post_install": "pass", "payload": "fail"})]
        for phase, verdict, expected in cases:
            with self.subTest(phase):
                out = gt.rsync_outcome(self.record(phase=phase), True)
                self.assertEqual(out["verdict"], verdict)
                self.assertEqual(self.stages(out), expected)

    def test_refused_and_missing_rsync(self):
        out = gt.rsync_outcome({"accepted": False, "error_code": "invalid_exec_path", "error_message": "bad"}, False)
        self.assertEqual((out["verdict"], self.stages(out)["download"]), ("FAIL_INSTALL", "fail"))
        out = gt.rsync_outcome({"accepted": False, "error_code": "rsync_missing", "error_message": "none"}, False)
        self.assertEqual((out["verdict"], self.stages(out)["download"]), ("SKIPPED_NO_RSYNC", "skip"))
        self.assertEqual(gt.rsync_outcome(None, False)["verdict"], "FAIL_INSTALL")

    def test_milestones_never_call_a_download_a_working_game(self):
        stages = {"download": {"result": "pass", "detail": "ok"}, "payload": {"result": "pass", "detail": ""},
                  "post_install": {"result": "skip", "detail": "none"}}
        ms = gt.build_milestones(stages)
        self.assertEqual(list(ms), ["download", "payload_validation", "post_install", "dedicated_server_startup", "query_response", "clean_shutdown"])
        self.assertEqual(ms["download"]["result"], "pass")
        for later in ("dedicated_server_startup", "query_response", "clean_shutdown"):
            self.assertEqual(ms[later]["result"], "not_run")
        stages.update(start1={"result": "pass", "detail": ""}, joinable1={"result": "warn", "detail": "no answer"},
                      stop1={"result": "pass", "detail": ""}, stop2={"result": "fail", "detail": "left over"})
        ms = gt.build_milestones(stages)
        self.assertEqual((ms["dedicated_server_startup"]["result"], ms["query_response"]["result"], ms["clean_shutdown"]["result"]),
                         ("pass", "warn", "fail"))


@unittest.skipUnless(HAVE_TOOLS, "needs perl and /usr/bin/rsync")
class InstallTests(unittest.TestCase):
    def setUp(self):
        self.env = Env()
        self.addCleanup(self.env.close)
        # SteamCMD must never be reached from an rsync install
        for name in ("install_steam", "ensure_steamcmd", "_steam_run"):
            patcher = unittest.mock.patch.object(gt, name, side_effect=AssertionError(f"{name} was called for an rsync install"))
            patcher.start()
            self.addCleanup(patcher.stop)

    def xml(self, **kwargs):
        protect = kwargs.pop("protect", "")
        extra = f"<rsync_source>{kwargs.pop('source', SOURCE)}</rsync_source>" + (f"<rsync_protect>{protect}</rsync_protect>" if protect else "")
        return game_xml(root_extra=extra, **kwargs)

    def stages(self, rec):
        return {k: v["result"] for k, v in rec.stages.items()}

    def test_install_runs_the_agent_code_and_reports_each_step(self):
        plan, rec, home, out = self.env.install(self.xml(post_install='echo done > "{GAME_HOME_DIR}/post_marker"'))
        self.assertIsInstance(out, dict, getattr(out, "msg", ""))
        self.assertEqual((out["tool"], out["install_mode"], out["attempts"]), ("rsync", "install", 1))
        self.assertEqual(self.stages(rec), {"download": "pass", "payload": "pass", "post_install": "pass"})
        gamefiles = home / "gamefiles"
        self.assertEqual((gamefiles / "server.cfg").read_text(), "default config\n")
        self.assertTrue((gamefiles / "post_marker").exists())
        self.assertTrue((self.env.reports / "testgame" / "install_rsync.log").exists())
        status = json.loads((self.env.reports / "testgame" / "install_rsync_status.json").read_text())
        self.assertEqual((status["status"]["state"], status["status"]["installer"]), ("completed", "rsync"))
        calls = self.env.rsync_calls()
        for flag in ("--archive", "--safe-links", "--partial-dir=.gse-rsync-partial", "--no-inc-recursive", SOURCE):
            self.assertIn(flag, calls)
        for never in ("--delete", "--inplace", "--update", "--copy-links"):
            self.assertNotIn(never + "\n", calls)
        self.assertFalse((self.env.work / "install_state" / "testgame").exists(), "the job folder is cleaned up")

    def test_protected_files_survive_an_update(self):
        text = self.xml(protect="server.cfg\nconfig/server.ini\nsaves/")
        plan, rec, home, out = self.env.install(text)
        self.assertIsInstance(out, dict)
        gamefiles = home / "gamefiles"
        (gamefiles / "server.cfg").write_text("customer config\n")
        (gamefiles / "saves" / "world.dat").write_text("customer world\n")
        (gamefiles / "saves" / "mine.dat").write_text("customer only\n")
        (gamefiles / "config" / "server.ini").unlink()           # a missing protected file is installed again
        (self.env.game / "readme.txt").write_text("version 3\n")
        plan, rec, home, out = self.env.install(text, mode="update", fresh=False)
        self.assertIsInstance(out, dict, getattr(out, "msg", ""))
        self.assertEqual((gamefiles / "server.cfg").read_text(), "customer config\n")
        self.assertEqual((gamefiles / "saves" / "world.dat").read_text(), "customer world\n")
        self.assertEqual((gamefiles / "saves" / "mine.dat").read_text(), "customer only\n")
        self.assertEqual((gamefiles / "config" / "server.ini").read_text(), "default ini\n")
        self.assertEqual((gamefiles / "readme.txt").read_text(), "version 3\n")
        self.assertIn("--exclude=/server.cfg", self.env.rsync_calls())

    def test_failed_transfer_skips_post_install_and_never_falls_back_to_steamcmd(self):
        os.environ["GSE_TEST_MODE"] = "fail:23"
        plan, rec, home, out = self.env.install(self.xml(post_install='echo done > "{GAME_HOME_DIR}/post_marker"'))
        self.assertIsInstance(out, gt.StageFail)
        self.assertEqual(out.verdict, "FAIL_DOWNLOAD")
        self.assertIn("partial_transfer", out.msg)
        self.assertFalse((home / "gamefiles" / "post_marker").exists(), "post-install must not run after a failed transfer")
        self.assertEqual(self.stages(rec), {"download": "fail", "payload": "skip", "post_install": "skip"})
        self.assertIn("INSTALL_FAILED", [f["code"] for f in rec.findings])
        # the patched steam functions raise if anything reached them; getting here proves they were not called

    def test_post_install_failure_is_its_own_verdict(self):
        plan, rec, home, out = self.env.install(self.xml(post_install="exit 3"))
        self.assertEqual(out.verdict, "FAIL_POST_INSTALL")
        self.assertEqual(self.stages(rec), {"download": "pass", "payload": "skip", "post_install": "fail"})

    def test_pre_install_runs_before_the_download(self):
        plan, rec, home, out = self.env.install(self.xml(pre_install="exit 4"))
        self.assertEqual(out.verdict, "FAIL_PRE_INSTALL")
        self.assertEqual(self.env.rsync_calls().count("ARGS-BEGIN"), 1, "only the repository check ran")

    def test_missing_executable_is_a_payload_failure_with_candidates(self):
        plan, rec, home, out = self.env.install(self.xml(exe="wrong_name", exe_location="bin", post_install="true"))
        self.assertEqual(out.verdict, "FAIL_PAYLOAD")
        self.assertEqual(self.stages(rec), {"download": "pass", "payload": "fail", "post_install": "pass"})
        finding = [f for f in rec.findings if f["code"] == "MISSING_EXE"][0]
        self.assertEqual(finding["evidence"]["candidates"], [])

    def test_empty_repository_is_a_download_failure(self):
        plan, rec, home, out = self.env.install(self.xml(source=source_for("emptygame"), key="emptygame"))
        self.assertEqual(out.verdict, "FAIL_DOWNLOAD")
        self.assertIn("repository_empty", out.msg)

    def test_agent_code_or_rsync_missing_is_a_skip(self):
        with unittest.mock.patch.object(gt, "find_agent_lib", return_value=None):
            plan, rec, home, out = self.env.install(self.xml())
        self.assertEqual(out.verdict, "SKIPPED_NO_AGENT_CODE")
        plan, rec, home, out = self.env.install(self.xml(), rsync_binary=str(self.env.root / "no-such-rsync"))
        self.assertEqual(out.verdict, "SKIPPED_NO_RSYNC")

    def test_agent_refuses_a_source_the_tester_did_not_check(self):
        # a source for the other operating system: the agent's own check refuses it before rsync is started
        other = "windows" if OS_NAME == "linux" else "linux"
        plan = gt.load_plan(self.env.xml(self.xml()), OS_NAME)
        plan["rsync_source"] = source_for("testgame", other)
        home = self.env.work / "homes" / "testgame"
        (home / "gamefiles").mkdir(parents=True)
        outdir = self.env.reports / "x"
        rec = gt.Recorder(outdir, gt.Progress(None))
        with self.assertRaises(gt.StageFail) as raised:
            gt.install_rsync(plan, self.env.work, home, home / "gamefiles", self.env.args(), self.env.work / "fakehome", outdir, rec, gt.Progress(None))
        rec.close()
        self.assertEqual(raised.exception.verdict, "FAIL_INSTALL")
        self.assertIn("invalid_rsync_source", raised.exception.msg)
        self.assertEqual(self.env.rsync_calls(), "", "rsync never ran")


@unittest.skipUnless(HAVE_TOOLS and sys.platform.startswith("linux"), "needs perl, rsync and Linux process tables")
class FullRunTests(unittest.TestCase):
    """The whole tester (install, start, query, stop, restart, uninstall) with a tiny TCP game."""

    def setUp(self):
        self.env = Env()
        self.addCleanup(self.env.close)

    def xml(self):
        return game_xml(root_extra=f"<rsync_source>{SOURCE}</rsync_source>")

    def run_tester(self, xml_text, extra=()):
        argv = ["--xml", str(self.env.xml(xml_text)), "--os", OS_NAME, "--work-dir", str(self.env.work), "--report-dir", str(self.env.reports),
                "--agent-dir", str(LIB), "--rsync-binary", str(self.env.wrapper), "--launcher", "direct",
                "--ip", "127.0.0.1", "--port-range", "29500-29590", "--startup-timeout", "40", "--ready-grace", "3", "--settle", "1",
                "--sample-interval", "1", "--poll", "1", "--stop-wait", "2", "--final-wait", "1", "--term-timeout", "5", "--min-free-gb", "0",
                "--no-autofix", "--allow-root", "--install-timeout", "120"] + list(extra)
        with contextlib.redirect_stdout(open(os.devnull, "w")):
            gt.main(argv)
        return json.loads((self.env.reports / "testgame" / "report.json").read_text())

    def test_rsync_game_reports_every_milestone(self):
        report = self.run_tester(self.xml())
        # the fake game listens but speaks no query protocol, so the query is a warning of its own, not a pass
        self.assertEqual(report["verdict"], "PASS_WITH_WARNINGS", report.get("stop_reason"))
        ms = report["milestones"]
        for name in ("download", "payload_validation", "dedicated_server_startup", "clean_shutdown"):
            self.assertEqual(ms[name]["result"], "pass", name)
        self.assertEqual(ms["query_response"]["result"], "warn")
        self.assertEqual(ms["post_install"]["result"], "skip")
        self.assertEqual(report["install"]["tool"], "rsync")
        self.assertEqual(report["plan"]["rsync_source"], SOURCE)
        self.assertIn("## Milestones", (self.env.reports / "testgame" / "report.md").read_text())
        self.assertFalse((self.env.work / "homes" / "testgame").exists(), "uninstalled")

    def test_download_success_is_not_a_working_game(self):
        # the files arrive, but the executable is not a game: startup fails and the verdict is a failure
        (self.env.game / "server").write_text("#!/bin/sh\nexit 1\n")
        report = self.run_tester(self.xml())
        self.assertTrue(report["verdict"].startswith("FAIL"), report["verdict"])
        ms = report["milestones"]
        self.assertEqual((ms["download"]["result"], ms["payload_validation"]["result"]), ("pass", "pass"))
        self.assertEqual(ms["dedicated_server_startup"]["result"], "fail")
        self.assertEqual((ms["query_response"]["result"], ms["clean_shutdown"]["result"]), ("not_run", "not_run"))

    def test_failed_transfer_ends_the_test_before_any_start(self):
        os.environ["GSE_TEST_MODE"] = "fail:23"
        report = self.run_tester(self.xml())
        self.assertEqual(report["verdict"], "FAIL_DOWNLOAD")
        ms = report["milestones"]
        self.assertEqual(ms["download"]["result"], "fail")
        for later in ("payload_validation", "post_install"):
            self.assertEqual(ms[later]["result"], "skip")
        self.assertEqual(ms["dedicated_server_startup"]["result"], "not_run")
        self.assertEqual(report["runs"], [])

    def test_copy_installer_is_unchanged(self):
        source = self.env.root / "copy_source"
        source.mkdir()
        (source / "server").write_text(FAKE_GAME)
        (source / "server").chmod(0o755)
        mods = f'<mods><mod key="main"><name>Main</name><installer_name>{source}</installer_name></mod></mods>'
        xml = game_xml(installer="copy", mods=mods, post_install='echo copied > "{GAME_HOME_DIR}/post_marker"')
        report = self.run_tester(xml, ["--keep"])
        self.assertIn(report["verdict"], ("PASS", "PASS_WITH_WARNINGS"), report.get("stop_reason"))
        self.assertNotIn("milestones", report)
        self.assertEqual(report["stages"]["install"]["result"], "pass")
        self.assertNotIn("download", report["stages"])
        self.assertEqual(report["install"]["tool"], "copy")
        self.assertTrue((self.env.work / "homes" / "testgame" / "gamefiles" / "post_marker").exists(), "the tester still runs post_install for copy")
        self.assertEqual(self.env.rsync_calls(), "")


class UnchangedPathsTests(unittest.TestCase):
    def plan_for(self, text):
        d = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, d, True)
        path = Path(d) / "g.xml"
        path.write_text(text)
        return gt.load_plan(path, OS_NAME)

    def test_steamcmd_plan_does_not_look_for_the_agent_code(self):
        with unittest.mock.patch.object(gt, "find_agent_lib", side_effect=AssertionError("steamcmd must not look for the agent code")):
            plan = self.plan_for(game_xml(installer="steamcmd", mods=STEAM_MODS))
        self.assertEqual((plan["installer"], plan["mod"]["installer_name"], plan["mod"]["betaname"]), ("steamcmd", "740", "beta1"))

    def test_unknown_installer_is_not_an_rsync_plan(self):
        plan = self.plan_for(game_xml(installer="smokinguns"))
        self.assertEqual((plan["installer"], plan["rsync_source"]), ("smokinguns", ""))


if __name__ == "__main__":
    unittest.main(verbosity=1)
