"""Tests for the Steam account login in the game tester. Run:  python3 -I test_steam_login.py
A fake steamcmd stands in for the real one: it refuses anonymous logins for app 111, accepts the account
user 'acct_user' / 'S3cretPw!', and (like the real steamcmd) echoes the login line into its output."""
import importlib.util
import os
import stat
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("gse_game_test", str(HERE / "gse_game_test.py"))
gt = importlib.util.module_from_spec(spec)
sys.modules["gse_game_test"] = gt
spec.loader.exec_module(gt)

FAKE = r'''#!/bin/bash
script="$2"; cat "$script" | grep -E "^(login|set_steam_guard)" | sed 's/^/Steam> /'
dir=$(grep force_install_dir "$script" | sed 's/force_install_dir "\(.*\)"/\1/')
ok() { mkdir -p "$dir"; echo ok > "$dir/server.bin"; echo "Success! App '111' fully installed."; exit 0; }
if grep -q "^login anonymous" "$script"; then
  if [ "$FAKE_MODE" = "free" ]; then mkdir -p "$dir"; echo ok > "$dir/server.bin"; echo "Success! App '222' fully installed."; exit 0; fi
  echo "ERROR! Failed to install app '111' (No subscription)"; exit 8
fi
if grep -q "^login acct_user S3cretPw!" "$script"; then
  echo "Logging in user 'acct_user' to Steam Public..."
  case "$FAKE_MODE" in
    guardreq)  # a new machine: needs the emailed code, GOODCODE is the right one
      if grep -q "^set_steam_guard_code GOODCODE" "$script"; then ok; fi
      if grep -q "^set_steam_guard_code" "$script"; then echo "That Steam Guard code was invalid."; echo "ERROR (Invalid Login Auth Code)"; exit 5; fi
      echo "Please check your email for the message from Steam. This computer has not been authenticated using Steam Guard."; exit 5;;
    *) ok;;
  esac
fi
echo "FAILED (Invalid Password)"; exit 5
'''

class Rec:
    def __init__(self):
        self.lines = []

    def log(self, level, msg):
        self.lines.append(gt.redact(f"[{level}] {msg}"))


class Args:
    steamcmd = None
    install_retries = 0
    install_timeout = 60
    validate = False
    steam_login = "auto"


class SteamLogin(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="gt-steam-"))
        self.fake = self.tmp / "steamcmd.sh"
        self.fake.write_text(FAKE)
        self.fake.chmod(self.fake.stat().st_mode | stat.S_IXUSR)
        self.fh = self.tmp / "fakehome"
        self.fh.mkdir()
        self.out = self.tmp / "out"
        self.out.mkdir()
        self.root = self.tmp / "game"
        self.args = Args()
        self.args.steamcmd = str(self.fake)
        gt.STEAM_CREDS.clear()
        del gt.SECRETS[:]
        os.environ.pop("FAKE_MODE", None)

    def plan(self, app="111", login=""):
        return {"os": "linux", "arch": "", "mod": {"installer_name": app, "installer_login": login, "betaname": "", "betapwd": ""}}

    def creds(self, guard=""):
        cf = self.tmp / "cred"
        cf.write_text(f"acct_user\nS3cretPw!\n{guard}\n")
        gt.load_steam_creds(str(cf), True)
        self.assertFalse(cf.exists(), "the credential file must be deleted once read")

    def leaks(self):
        bad = []
        for f in self.tmp.rglob("*"):
            if f.is_file() and f.name != "steamcmd.sh":
                t = f.read_text(errors="replace")
                if "S3cretPw!" in t:
                    bad.append(f.name)
        return bad

    def test_anonymous_refused_no_account(self):
        with self.assertRaises(gt.StageFail) as c:
            gt.install_steam(self.plan(), self.root, self.args, self.fh, self.out, Rec())
        self.assertEqual(c.exception.verdict, "SKIPPED_NEEDS_LOGIN")
        self.assertIn("no Steam account was supplied", c.exception.msg)

    def test_account_used_after_anonymous_refused(self):
        self.creds()
        rec = Rec()
        r = gt.install_steam(self.plan(), self.root, self.args, self.fh, self.out, rec)
        self.assertEqual(r["login"], "account")
        self.assertTrue((self.root / "server.bin").exists())
        self.assertEqual(self.leaks(), [])
        log = (self.out / "install_steamcmd.log").read_text()

        self.assertIn("***", log)
        self.assertIn("login <panel Steam account> ***", (self.out / "steamcmd_install.txt").read_text())
        self.assertEqual([p.name for p in self.fh.iterdir() if p.name.startswith(".gse_steam_")], [], "login script removed")
        self.assertFalse(any("S3cretPw!" in l for l in rec.lines))

    def test_anonymous_enough_does_not_touch_account(self):
        self.creds()
        os.environ["FAKE_MODE"] = "free"
        r = gt.install_steam(self.plan("222"), self.root, self.args, self.fh, self.out, Rec())
        self.assertEqual(r["login"], "anonymous")
        self.assertNotIn("acct_user", (self.out / "install_steamcmd.log").read_text())

    def test_cached_login_never_sends_the_guard_code(self):
        self.creds(guard="STALE1")
        r = gt.install_steam(self.plan(), self.root, self.args, self.fh, self.out, Rec())
        self.assertEqual(r["login"], "account")
        self.assertNotIn("set_steam_guard_code", (self.out / "install_steamcmd.log").read_text().replace("***", ""))

    def test_new_machine_uses_the_guard_code_when_asked(self):
        os.environ["FAKE_MODE"] = "guardreq"
        self.creds(guard="GOODCODE")
        r = gt.install_steam(self.plan(), self.root, self.args, self.fh, self.out, Rec())
        self.assertEqual(r["login"], "account+guard code")
        self.assertEqual(self.leaks(), [])
        self.assertNotIn("GOODCODE", (self.out / "install_steamcmd.log").read_text())

    def test_new_machine_without_a_code_is_its_own_verdict(self):
        os.environ["FAKE_MODE"] = "guardreq"
        self.creds()
        with self.assertRaises(gt.StageFail) as c:
            gt.install_steam(self.plan(), self.root, self.args, self.fh, self.out, Rec())
        self.assertEqual(c.exception.verdict, "FAIL_STEAM_GUARD")
        self.assertIn("none is set", c.exception.msg)

    def test_stale_guard_code_is_reported_as_rejected(self):
        os.environ["FAKE_MODE"] = "guardreq"
        self.creds(guard="OLDCODE")
        with self.assertRaises(gt.StageFail) as c:
            gt.install_steam(self.plan(), self.root, self.args, self.fh, self.out, Rec())
        self.assertEqual(c.exception.verdict, "FAIL_STEAM_GUARD")
        self.assertIn("rejected", c.exception.msg)
        self.assertEqual(self.leaks(), [])
        self.assertNotIn("OLDCODE", (self.out / "install_steamcmd.log").read_text())

    def test_bad_password_is_not_retried(self):
        cf = self.tmp / "cred"
        cf.write_text("other_user\nWrongPw123\n")
        gt.load_steam_creds(str(cf), True)
        self.args.install_retries = 3
        with self.assertRaises(gt.StageFail) as c:
            gt.install_steam(self.plan(), self.root, self.args, self.fh, self.out, Rec())
        self.assertEqual(c.exception.verdict, "FAIL_STEAM_LOGIN")
        self.assertEqual((self.out / "install_steamcmd.log").read_text().count("===== attempt"), 2, "one anonymous attempt (x1) + one account attempt only")

    def test_named_xml_login_without_password_is_skipped(self):
        self.creds()
        with self.assertRaises(gt.StageFail) as c:
            gt.install_steam(self.plan(login="someone"), self.root, self.args, self.fh, self.out, Rec())
        self.assertEqual(c.exception.verdict, "SKIPPED_NEEDS_LOGIN")

    def test_env_credentials_are_consumed(self):
        os.environ.update({"GSE_STEAM_USER": "acct_user", "GSE_STEAM_PASS": "S3cretPw!"})
        gt.load_steam_creds(None, False)
        self.assertNotIn("GSE_STEAM_PASS", os.environ)
        r = gt.install_steam(self.plan(), self.root, self.args, self.fh, self.out, Rec())
        self.assertEqual(r["login"], "account")

    def test_account_only_mode_without_account(self):
        self.args.steam_login = "account"
        with self.assertRaises(gt.StageFail) as c:
            gt.install_steam(self.plan(), self.root, self.args, self.fh, self.out, Rec())
        self.assertEqual(c.exception.verdict, "SKIPPED_NEEDS_LOGIN")


if __name__ == "__main__":
    unittest.main(verbosity=2)
