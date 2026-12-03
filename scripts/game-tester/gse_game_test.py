#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
gse_game_test.py - GSE game server lifecycle tester (standalone, stdlib only)

For every game XML (GSE server_configs format) this script:
  1. parses the XML and builds the plan for this host's OS
  2. installs the game (SteamCMD, same directives the GSE agent uses; rsync through the
     agent's own installation code, GSE/Installation.pm)
  3. starts it, waits for it to listen, probes it (is it joinable?)
  4. snapshots processes, ports, CPU / RAM / disk, console + game logs
  5. stops it, waits (default 60 s), verifies no process or port is left
  6. starts it again, checks the SAME ports and processes come back
  7. stops it, uninstalls it, verifies the folder is gone
  8. writes a report folder per game plus a summary across games

Nothing here depends on Leroy, Claude or Codex. It only needs Python 3.8+.
Optional: psutil (better process data on Windows), screen (matches how the
Linux agent launches games), ldd (library check).

Run it as an unprivileged user, ideally a throw-away one on a test host.
"""
from __future__ import annotations

import argparse
import contextlib
import csv
import datetime as dt
import hashlib
import json
import os
import platform
import re
import shutil
import signal
import socket
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.request
import xml.etree.ElementTree as ET
from pathlib import Path

try:  # optional
    import psutil  # type: ignore
except Exception:  # pragma: no cover
    psutil = None

VERSION = "1.4.0"
IS_WIN = os.name == "nt"
HOST_OS = "windows" if IS_WIN else "linux"
CLK = os.sysconf("SC_CLK_TCK") if hasattr(os, "sysconf") else 100
PAGE = os.sysconf("SC_PAGE_SIZE") if hasattr(os, "sysconf") else 4096
MARKER = ".gse-test-home"
STEAMCMD_URL = "https://steamcdn-a.akamaihd.net/client/installer/steamcmd_linux.tar.gz"

FINAL_VERDICT_PREFIXES = ("PASS", "FAIL", "SKIPPED")
DEFAULT_PORT_RANGE = (28000, 28100)  # the range the panel assigns test servers from
DEFAULT_PORT_INCREMENT = 10


# --------------------------------------------------------------------------- helpers
def iso(ts=None):
    return dt.datetime.fromtimestamp(ts or time.time(), dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def human_bytes(n):
    n = float(n or 0)
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024 or unit == "TB":
            return f"{n:.1f} {unit}" if unit != "B" else f"{int(n)} B"
        n /= 1024


def run_cmd(cmd, timeout=30, env=None, cwd=None, shell=False):
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout,
                           env=env, cwd=cwd, shell=shell, universal_newlines=True, errors="replace")
        return p.returncode, p.stdout
    except Exception as e:  # missing binary, timeout ...
        return 127, f"{type(e).__name__}: {e}"


def read_text(path, limit=4_000_000):
    try:
        with open(path, "rb") as f:
            data = f.read(limit)
        return data.decode("utf-8", "replace")
    except Exception:
        return ""


def tail_lines(path, n=60):
    txt = read_text(path)
    return txt.splitlines()[-n:]


def write_json(path, obj):
    tmp = str(path) + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(obj, f, indent=2, sort_keys=False, default=str)
    os.replace(tmp, path)


def dir_size(path):
    total = 0
    stack = [str(path)]
    while stack:
        d = stack.pop()
        try:
            with os.scandir(d) as it:
                for e in it:
                    try:
                        if e.is_symlink():
                            continue
                        if e.is_dir(follow_symlinks=False):
                            stack.append(e.path)
                        else:
                            total += e.stat(follow_symlinks=False).st_size
                    except OSError:
                        pass
        except OSError:
            pass
    return total


def under(path, base):
    if not path or not base:
        return False
    return path == base or path.startswith(base.rstrip("/\\") + os.sep)


def primary_ip():
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("203.0.113.1", 9))  # no packet is sent for UDP connect
        ip = s.getsockname()[0]
        s.close()
        return ip
    except Exception:
        return "127.0.0.1"


class StageFail(Exception):
    def __init__(self, verdict, msg):
        super().__init__(msg)
        self.verdict = verdict
        self.msg = msg


# --------------------------------------------------------------------------- secrets
STEAM_CREDS = {}   # {"user", "pass", "guard"} for this run only. Never put into args, a report or a log.
SECRETS = []       # strings that must never appear in anything the tester writes


def redact(text):
    if not text:
        return text
    for sec in SECRETS:
        if sec and len(sec) >= 3:
            text = text.replace(sec, "***")
    return re.sub(r"(set_steam_guard_code)\s+\S+", r"\1 ***", text)


def redact_file(path):
    try:
        raw = Path(path).read_text(encoding="utf-8", errors="replace")
    except OSError:
        return
    red = redact(raw)
    if red != raw:
        Path(path).write_text(red, encoding="utf-8")


def load_steam_creds(cred_file, delete_after):
    """Steam account for apps that refuse anonymous logins. File: line 1 user, line 2 password, line 3 optional
    Steam Guard code. Or the environment: GSE_STEAM_USER / GSE_STEAM_PASS / GSE_STEAM_GUARD."""
    user = pw = guard = ""
    if cred_file:
        p = Path(cred_file)
        try:
            parts = (p.read_text(encoding="utf-8").split("\n") + ["", "", ""])[:3]
            user, pw, guard = (x.rstrip("\r") for x in parts)
        except OSError as exc:
            print(f"cannot read --steam-cred-file: {exc}", file=sys.stderr)
        finally:
            if delete_after:
                with contextlib.suppress(OSError):
                    p.write_bytes(b"\0" * 256)
                    p.unlink()
    else:
        user, pw, guard = (os.environ.get(k, "") for k in ("GSE_STEAM_USER", "GSE_STEAM_PASS", "GSE_STEAM_GUARD"))
    for k in ("GSE_STEAM_USER", "GSE_STEAM_PASS", "GSE_STEAM_GUARD"):
        os.environ.pop(k, None)          # do not hand them on to the game processes
    STEAM_CREDS.clear()
    if user and user.lower() != "anonymous" and pw:
        STEAM_CREDS.update({"user": user, "pass": pw, "guard": guard})
        SECRETS.extend(x for x in (user, pw, guard) if x)


# --------------------------------------------------------------------------- recorder
class Progress:
    """Small JSON file the panel can poll for the 'Test' button."""

    def __init__(self, path):
        self.path = path
        self.state = {"version": VERSION, "started": iso(), "status": "running", "game": None,
                      "phase": None, "index": 0, "total": 0, "results": {}}

    def update(self, **kw):
        self.state.update(kw)
        self.state["updated"] = iso()
        if self.path:
            try:
                write_json(self.path, self.state)
            except Exception:
                pass


class Recorder:
    def __init__(self, outdir, progress):
        self.dir = Path(outdir)
        self.dir.mkdir(parents=True, exist_ok=True)
        self.logf = open(self.dir / "timeline.log", "a", buffering=1, encoding="utf-8")
        self.progress = progress
        self.phases = []
        self.findings = []
        self.data = {}
        self.stages = {}

    def log(self, level, msg):
        line = redact(f"{iso()} [{level}] {msg}")
        self.logf.write(line + "\n")
        print(line, flush=True)

    @contextlib.contextmanager
    def phase(self, name):
        ph = {"name": name, "start": iso(), "status": "running"}
        t0 = time.time()
        self.phases.append(ph)
        self.log("INFO", f"== {name}: start")
        self.progress.update(phase=name)
        try:
            yield ph
        except StageFail as e:
            ph["status"] = "fail"
            ph["detail"] = e.msg
            self.log("ERROR", f"== {name}: FAIL {e.verdict}: {e.msg}")
            raise
        except Exception as e:
            ph["status"] = "error"
            ph["detail"] = f"{type(e).__name__}: {e}"
            self.log("ERROR", f"== {name}: exception {ph['detail']}")
            raise
        finally:
            ph["seconds"] = round(time.time() - t0, 1)
            if ph["status"] == "running":
                ph["status"] = "ok"
            self.log("INFO", f"== {name}: end status={ph['status']} seconds={ph['seconds']}")

    def finding(self, severity, code, message, evidence=None, hint=None):
        f = {"severity": severity, "code": code, "message": message}
        if evidence:
            f["evidence"] = evidence
        if hint:
            f["hint"] = hint
        if not any(x["code"] == code and x["message"] == message for x in self.findings):
            self.findings.append(f)
        self.log("WARN" if severity != "error" else "ERROR", f"finding {code}: {message}")

    def stage(self, name, result, detail=""):
        self.stages[name] = {"result": result, "detail": detail}

    def close(self):
        try:
            self.logf.close()
        except Exception:
            pass



# --------------------------------------------------------------------------- rsync source rules
# The same rules as the agents' shared installation core (GSE/Installation.pm: validate_game_key,
# validate_rsync_source, parse_protected_files). test_rsync_install.py runs one table of cases through
# both this code and the agent's Perl, so a change in one that is not made in the other fails there.
RSYNC_SOURCE_PREFIX = "rsync://files.vpn.isaserver.net/repository/games/"
RSYNC_PARTIAL_DIR = ".gse-rsync-partial"
RESERVED_KEYS = {"logs", "log", "tmp", "temp", "cache", "metadata", "meta", "maintenance"}
RESERVED_DEVICE_NAMES = {"CON", "PRN", "AUX", "NUL"} | {f"{n}{i}" for n in ("COM", "LPT") for i in range(1, 10)}


def validate_game_key(key):
    """'' when the key is a safe repository key, otherwise the reason."""
    if not key:
        return "Game key is empty."
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}", key):
        return "Game key must start with a letter or digit and use only letters, digits, dot, dash and underscore."
    if ".." in key:
        return 'Game key must not contain "..".'
    if key.endswith("."):
        return "Game key must not end with a dot."
    if key.lower() in RESERVED_KEYS:
        return "Game key is a reserved name."
    if key.upper().split(".", 1)[0] in RESERVED_DEVICE_NAMES:
        return "Game key is a device name."
    return ""


def validate_rsync_source(source, os_name):
    """Returns (repository key, '') for exactly rsync://files.vpn.isaserver.net/repository/games/<key>/<os>/,
    otherwise ('', reason). Userinfo, port, query, fragment, encoding, traversal and shell characters all fail
    the character test or the shape test."""
    if not source:
        return "", "rsync_source is empty."
    if re.search(r"[^A-Za-z0-9._/:-]", source):
        return "", "rsync_source has characters that are not allowed (userinfo, port, query, fragment, encoding, shell syntax)."
    if not source.startswith(RSYNC_SOURCE_PREFIX):
        return "", "rsync_source is not on the approved repository."
    m = re.fullmatch(r"([^/]+)/([^/]+)/", source[len(RSYNC_SOURCE_PREFIX):])
    if not m:
        return "", "rsync_source must be <repository>/games/<key>/<os>/ with a trailing slash."
    key_error = validate_game_key(m.group(1))
    if key_error:
        return "", "rsync_source key: " + key_error
    if m.group(2) != os_name:
        return "", "rsync_source is for a different operating system."
    return m.group(1), ""


def parse_protected_files(text):
    """Returns (paths, ''), or ([], reason). One relative path per line, a trailing / marks a folder."""
    text = (text or "").replace("{NEWLINE_TOKEN}", "\n")
    paths = []
    for line in re.split(r"[\r\n]+", text):
        line = line.strip()
        if not line:
            continue
        if len(line) > 240:
            return [], f"Protected path is too long: {line}"
        if re.search(r'[\x00-\x1f\x7f\\*?\[\]:"<>|]', line) or line.startswith("/") or "//" in line:
            return [], f"Protected path is not safe: {line}"
        if any(seg in (".", "..", RSYNC_PARTIAL_DIR) for seg in line.split("/")):
            return [], f"Protected path is not safe: {line}"
        if line not in paths:
            paths.append(line)
    if len(paths) > 200:
        return [], "Too many protected paths."
    return paths, ""

# --------------------------------------------------------------------------- XML plan
def _t(el, tag, default=""):
    if el is None:
        return default
    c = el.find(tag)
    if c is not None and c.text and c.text.strip():
        return c.text.strip()
    return default


def _raw(el, tag):
    if el is None:
        return ""
    c = el.find(tag)
    return (c.text or "") if c is not None else ""


def add_rsync_fields(plan, root, blk, os_name):
    """Only the ACTIVE installer counts, the way the panel resolves it. A rsync definition reads rsync_source and
    rsync_protect (the platform block overrides the root) and ignores the Steam fields the root may still carry.
    Any other installer ignores an inherited rsync_source and rsync_protect. Raises ValueError for a bad source."""
    if plan["installer"] != "rsync":
        return
    for m in plan["mods"]:
        for field in ("installer_name", "installer_login", "betaname", "betapwd"):
            m[field] = ""
    source = _t(blk, "rsync_source") or _t(root, "rsync_source")
    key, error = validate_rsync_source(source, os_name)
    if error:
        raise ValueError(error)
    protect_text = _raw(blk, "rsync_protect")
    if not protect_text.strip():
        protect_text = _raw(root, "rsync_protect")
    paths, error = parse_protected_files(protect_text)
    if error:
        raise ValueError(error)
    plan["rsync_source"] = source
    plan["rsync_key"] = key
    plan["rsync_protect"] = paths


def load_plan(xml_path, os_name, mod_key=None):
    root = ET.parse(str(xml_path)).getroot()
    if root.tag != "game_config":
        raise ValueError(f"root element is <{root.tag}>, not <game_config>")
    plan = {
        "xml": str(xml_path),
        "game_key": _t(root, "game_key"),
        "game_name": _t(root, "game_name"),
        "protocol": _t(root, "protocol"),
        "query_name": _t(root, "lgsl_query_name") or _t(root, "gameq_query_name"),
        "installer": _t(root, "installer"),
        "max_players": int(_t(root, "max_user_amount", "0") or 0),
        "os": os_name,
        "rsync_source": "",
        "rsync_key": "",
        "rsync_protect": [],
    }
    if not plan["game_key"]:
        raise ValueError("missing <game_key>")
    blk = None
    os_el = root.find("os")
    if os_el is not None:
        for c in os_el:
            if c.tag.lower() == os_name:
                blk = c
    available = [c.tag.lower() for c in os_el] if os_el is not None else []
    plan["os_available"] = available
    mods = []
    for m in root.iter("mod"):
        mods.append({"key": m.get("key", ""), "name": _t(m, "name"), "installer_name": _t(m, "installer_name"),
                     "installer_login": _t(m, "installer_login", ""), "betaname": _t(m, "betaname"),
                     "betapwd": _t(m, "betapwd")})
    plan["mods"] = mods
    sel = None
    for m in mods:
        if mod_key and m["key"] == mod_key:
            sel = m
    plan["mod"] = sel or (mods[0] if mods else None)
    if blk is None:
        plan["os_missing"] = True
        return plan
    plan["os_missing"] = False
    plan["arch"] = blk.get("arch", "")
    if _t(blk, "installer"):
        plan["installer"] = _t(blk, "installer")
    add_rsync_fields(plan, root, blk, os_name)
    # Newer XMLs keep these inside <linux>/<windows>; older (OGP-style) XMLs keep them at the root.
    plan["exe"] = _t(blk, "exe") or _t(root, "exe")
    plan["exe_location"] = (_t(blk, "exe_location") or _t(root, "exe_location")).strip("/\\")
    plan["cli_template"] = _t(blk, "cli_template") or _t(root, "cli_template")
    plan["env"] = (_raw(blk, "environment_variables") or _raw(root, "environment_variables")).strip()
    plan["pre_start"] = (_raw(blk, "pre_start") or _raw(root, "pre_start")).strip()
    plan["post_install"] = (_raw(blk, "post_install") or _raw(root, "post_install")).strip()
    plan["pre_install"] = (_raw(blk, "pre_install") or _raw(root, "pre_install")).strip()
    plan["control_protocol"] = _t(blk, "control_protocol") or _t(root, "control_protocol")
    cl = None
    for el in list(blk.iter("console_log")) + list(root.iter("console_log")):
        if el.text and el.text.strip():
            cl = el.text.strip()
            break
    plan["console_log"] = cl or ""
    plan["config_files"] = [f.text.strip() for f in (list(blk.iter("file")) or list(root.iter("file"))) if f.text and f.text.strip()]
    cp = {}
    for p in (list(blk.iter("cli_param")) or list(root.iter("cli_param"))):
        cp[p.get("id", "")] = {"cli_string": p.get("cli_string") or "", "separator": p.get("separator") or " "}
    plan["cli_params"] = cp
    sp = {}
    for p in (list(blk.iter("param")) or list(root.iter("param"))):
        sp[p.get("id", "")] = {"key": p.get("key") or "", "type": p.get("type") or "",
                               "default": (_t(p, "default") or ""), "caption": _t(p, "caption")}
    plan["server_params"] = sp
    rp = []
    for el in list(blk.iter("port")) + [x for x in root.iter("port") if x not in list(blk.iter("port"))]:
        if el.get("id") and (el.text or "").strip().lstrip("-").isdigit():
            rp.append({"id": el.get("id"), "offset": int((el.text or "0").strip()), "type": el.get("type", "add")})
    plan["reserve_ports"] = rp
    return plan


def resolve_tokens(text, ctx):
    """Agent-style {TOKEN} replacement."""
    if not text:
        return text
    text = re.sub(r"\{GSP_(HOME_[A-Z_]*)\}", r"{GAME_\1}", text)
    text = re.sub(r"\{GSP_([A-Z_]+)\}", r"{\1}", text)
    for k, v in ctx.items():
        text = text.replace("{" + k + "}", str(v))
    return text


def reserved_ports(plan, base_port):
    """<reserve_ports> as id -> port, the way the panel derives them: game port plus the offset, or minus it for type="subtract"."""
    return {r["id"]: base_port + (-r["offset"] if r.get("type") == "subtract" else r["offset"])
            for r in plan.get("reserve_ports", [])}


def build_cmdline(plan, base_port, ip, players, ctx):
    """Replace %ID% placeholders the way the panel does (cli_params, server_params, reserved ports)."""
    unresolved = []
    std = {"IP": ip, "PORT": str(base_port), "PLAYERS": str(players), "HOSTNAME": "GSE-Test", "GAME_TYPE": (plan.get("mod") or {}).get("key", ""),
           "PID_FILE": str(ctx.get("MANAGEMENT_HOME_DIR", "")) + "/game.pid",
           "HOME_PATH": str(ctx.get("GAME_HOME_DIR", ""))}
    ports = reserved_ports(plan, base_port)

    def repl(m):
        ident = m.group(1)
        if ident in std or ident in plan["cli_params"]:
            val = std.get(ident, "")
            cs = plan["cli_params"].get(ident, {}).get("cli_string", "")
            sep = plan["cli_params"].get(ident, {}).get("separator", " ")
            if val == "":
                unresolved.append(ident)
                return ""
            return f"{cs}{sep}{val}" if cs else val
        if ident in ports:
            return str(ports[ident])
        sp = plan["server_params"].get(ident)
        if sp is not None:
            d = sp["default"].strip()
            if not d:
                return ""
            return f"{sp['key']} {d}".strip() if sp["key"] else d
        unresolved.append(ident)
        return ""

    cmd = re.sub(r"%([A-Za-z0-9_]+)%", repl, plan.get("cli_template", ""))
    cmd = resolve_tokens(cmd, ctx)
    return re.sub(r"\s+", " ", cmd).strip(), sorted(set(unresolved)), ports


# --------------------------------------------------------------------------- process / port inspection
def _rl(p):
    try:
        return os.readlink(p)
    except OSError:
        return ""


def read_procs():
    """pid -> dict. /proc on Linux, psutil elsewhere."""
    out = {}
    if os.path.isdir("/proc/self"):
        for name in os.listdir("/proc"):
            if not name.isdigit():
                continue
            base = "/proc/" + name
            try:
                with open(base + "/stat", "rb") as f:
                    raw = f.read().decode("utf-8", "replace")
                lp = raw.rfind(")")
                comm = raw[raw.find("(") + 1:lp]
                fl = raw[lp + 2:].split()
                if fl[0] == "Z":
                    continue
                pid = int(name)
                try:
                    with open(base + "/cmdline", "rb") as f:
                        cmd = f.read().replace(b"\0", b" ").decode("utf-8", "replace").strip()
                except OSError:
                    cmd = ""
                try:
                    uid = os.stat(base).st_uid
                except OSError:
                    uid = -1
                out[pid] = {"pid": pid, "ppid": int(fl[1]), "sid": int(fl[3]), "name": comm, "cmd": cmd,
                            "exe": _rl(base + "/exe").replace(" (deleted)", ""), "cwd": _rl(base + "/cwd"),
                            "utime": int(fl[11]), "stime": int(fl[12]), "threads": int(fl[17]),
                            "rss": int(fl[21]) * PAGE, "start_ticks": int(fl[19]), "uid": uid}
            except (OSError, IndexError, ValueError):
                continue
    elif psutil is not None:
        for p in psutil.process_iter(["pid", "ppid", "name", "cmdline", "exe", "cwd", "memory_info", "cpu_times",
                                      "num_threads"]):
            try:
                i = p.info
                ct = i.get("cpu_times")
                out[i["pid"]] = {"pid": i["pid"], "ppid": i["ppid"], "sid": 0, "name": i["name"] or "",
                                 "cmd": " ".join(i.get("cmdline") or []), "exe": i.get("exe") or "",
                                 "cwd": i.get("cwd") or "", "utime": int((ct.user if ct else 0) * CLK),
                                 "stime": int((ct.system if ct else 0) * CLK), "threads": i.get("num_threads") or 0,
                                 "rss": (i["memory_info"].rss if i.get("memory_info") else 0), "start_ticks": 0,
                                 "uid": -1}
            except Exception:
                continue
    return out


def fd_count(pid):
    try:
        return len(os.listdir(f"/proc/{pid}/fd"))
    except OSError:
        return None


def proc_io(pid):
    d = {}
    for line in read_text(f"/proc/{pid}/io", 4096).splitlines():
        if ":" in line:
            k, v = line.split(":", 1)
            if k in ("read_bytes", "write_bytes"):
                d[k] = int(v.strip())
    return d


class Tracker:
    """Finds every process that belongs to one test home: by path, by session and by ancestry."""

    def __init__(self, home):
        self.home = str(home)
        self.sids = set()
        self.ever = {}  # pid -> name, everything ever seen

    def _match(self, i):
        h = self.home
        cmd = i["cmd"] + " "
        return under(i["cwd"], h) or under(i["exe"], h) or (h + "/") in cmd or (h + " ") in cmd

    def pids(self, procs):
        me = os.getpid()
        try:
            mysid = os.getsid(0)
        except Exception:
            mysid = -1
        ancestors = set()
        p = me
        while p in procs and p not in ancestors:
            ancestors.add(p)
            p = procs[p]["ppid"]
        matched = {pid for pid, i in procs.items() if pid not in ancestors and self._match(i)}
        for pid in matched:
            sid = procs[pid]["sid"]
            if sid > 1 and sid != mysid:
                self.sids.add(sid)
        sel = set(matched)
        sel |= {pid for pid, i in procs.items() if i["sid"] in self.sids and pid not in ancestors}
        kids = {}
        for pid, i in procs.items():
            kids.setdefault(i["ppid"], []).append(pid)
        stack = list(sel)
        while stack:
            for c in kids.get(stack.pop(), []):
                if c not in sel and c not in ancestors:
                    sel.add(c)
                    stack.append(c)
        sel = {p for p in sel if p > 1}
        for p in sel:
            self.ever[p] = procs[p]["name"]
        return sel


def _hex_ip(h):
    try:
        b = bytes.fromhex(h)
        if len(h) == 8:
            return socket.inet_ntoa(b[::-1])
        b = b"".join(b[i:i + 4][::-1] for i in range(0, 16, 4))
        return socket.inet_ntop(socket.AF_INET6, b)
    except Exception:
        return h


def listening_sockets(procs, pids):
    """Listening TCP + bound UDP sockets owned by `pids`: [{proto, ip, port, pid, proc}]."""
    res = []
    if os.path.isdir("/proc/self"):
        inode_pid = {}
        for pid in pids:
            try:
                for fd in os.listdir(f"/proc/{pid}/fd"):
                    t = _rl(f"/proc/{pid}/fd/{fd}")
                    if t.startswith("socket:["):
                        inode_pid[t[8:-1]] = pid
            except OSError:
                pass
        for proto, fn, want in (("tcp", "tcp", "0A"), ("tcp", "tcp6", "0A"), ("udp", "udp", "07"), ("udp", "udp6", "07")):
            txt = read_text("/proc/net/" + fn, 8_000_000).splitlines()[1:]
            for line in txt:
                f = line.split()
                if len(f) < 10 or f[3] != want:
                    continue
                inode = f[9]
                if inode not in inode_pid:
                    continue
                ip, port = f[1].rsplit(":", 1)
                pid = inode_pid[inode]
                res.append({"proto": proto, "ip": _hex_ip(ip), "port": int(port, 16), "pid": pid,
                            "proc": procs.get(pid, {}).get("name", "?"), "v6": fn.endswith("6")})
    elif psutil is not None:
        try:
            for c in psutil.net_connections(kind="inet"):
                if c.pid in pids and c.laddr and (c.status == "LISTEN" or c.type == socket.SOCK_DGRAM):
                    res.append({"proto": "tcp" if c.type == socket.SOCK_STREAM else "udp", "ip": c.laddr.ip,
                                "port": c.laddr.port, "pid": c.pid, "proc": procs.get(c.pid, {}).get("name", "?"),
                                "v6": ":" in c.laddr.ip})
        except Exception:
            pass
    seen, uniq = set(), []
    for s in res:
        k = (s["proto"], s["port"], s["ip"], s["pid"])
        if k not in seen:
            seen.add(k)
            uniq.append(s)
    return sorted(uniq, key=lambda s: (s["proto"], s["port"]))


def all_listeners_on_ports(ports):
    """Any socket (any owner) listening on these ports, from /proc/net - used to prove ports are free."""
    found = []
    if not os.path.isdir("/proc/self"):
        return found
    for proto, fn, want in (("tcp", "tcp", "0A"), ("tcp", "tcp6", "0A"), ("udp", "udp", "07"), ("udp", "udp6", "07")):
        for line in read_text("/proc/net/" + fn, 8_000_000).splitlines()[1:]:
            f = line.split()
            if len(f) > 9 and f[3] == want:
                p = int(f[1].rsplit(":", 1)[1], 16)
                if (proto, p) in ports:
                    found.append({"proto": proto, "port": p, "inode": f[9]})
    return found


def bind_free(port, proto):
    s = None
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM if proto == "tcp" else socket.SOCK_DGRAM)
        if proto == "tcp":
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind(("0.0.0.0", port))
        return True
    except OSError:
        return False
    finally:
        if s:
            s.close()


def ephemeral_range():
    try:
        a, b = read_text("/proc/sys/net/ipv4/ip_local_port_range", 100).split()
        return int(a), int(b)
    except Exception:
        return 32768, 60999


def is_eph(port, spec=None):
    """Outbound/ephemeral port? The test's own assigned block is never ephemeral, whatever the kernel range is."""
    if spec and spec[0] <= port < spec[1]:
        return False
    lo, hi = ephemeral_range()
    return lo <= port <= hi


def system_info():
    info = {"python": sys.version.split()[0], "platform": platform.platform(), "machine": platform.machine(),
            "hostname": socket.gethostname(), "cpus": os.cpu_count(), "script_version": VERSION}
    for line in read_text("/etc/os-release", 4000).splitlines():
        if line.startswith("PRETTY_NAME="):
            info["distro"] = line.split("=", 1)[1].strip('"')
    for line in read_text("/proc/meminfo", 4000).splitlines():
        if line.startswith("MemTotal:"):
            info["mem_total_mb"] = int(line.split()[1]) // 1024
    for tool, args in (("screen", ["screen", "--version"]), ("ldd", ["ldd", "--version"]),
                       ("rsync", ["rsync", "--version"]), ("java", ["java", "-version"]),
                       ("wine", ["wine", "--version"])):
        if shutil.which(tool):
            rc, out = run_cmd(args, 10)
            info[tool] = (out.splitlines() or [""])[0][:120]
    info["psutil"] = bool(psutil)
    return info


def sys_load():
    d = {}
    la = read_text("/proc/loadavg", 200).split()
    if la:
        d["loadavg"] = la[:3]
    for line in read_text("/proc/meminfo", 4000).splitlines():
        if line.startswith(("MemAvailable:", "MemFree:", "SwapFree:")):
            d[line.split(":")[0]] = int(line.split()[1]) // 1024
    return d


# --------------------------------------------------------------------------- probes (is it joinable?)
def probe_a2s(host, port, timeout=3.0):
    pkt = b"\xff\xff\xff\xffTSource Engine Query\x00"
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(timeout)
    try:
        s.sendto(pkt, (host, port))
        data, _ = s.recvfrom(4096)
        if len(data) > 5 and data[4] == 0x41:  # challenge
            s.sendto(pkt + data[5:9], (host, port))
            data, _ = s.recvfrom(4096)
        if len(data) > 5 and data[:4] == b"\xff\xff\xff\xff" and data[4] in (0x49, 0x6D):
            body = data[6:] if data[4] == 0x49 else data[5:]
            name = body.split(b"\0")[0 if data[4] == 0x49 else 1].decode("utf-8", "replace")[:80]
            return {"ok": True, "kind": "a2s", "server_name": name}
        return {"ok": False, "kind": "a2s", "note": f"unexpected reply {data[:12].hex()}"}
    except Exception as e:
        return {"ok": False, "kind": "a2s", "note": type(e).__name__}
    finally:
        s.close()


def probe_quake(host, port, timeout=3.0):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(timeout)
    try:
        s.sendto(b"\xff\xff\xff\xffgetstatus\n", (host, port))
        data, _ = s.recvfrom(8192)
        if data[:4] == b"\xff\xff\xff\xff" and b"statusResponse" in data[:30]:
            return {"ok": True, "kind": "quake-getstatus", "sample": data[:80].decode("latin-1", "replace")}
        return {"ok": False, "kind": "quake-getstatus", "note": f"reply {data[:12].hex()}"}
    except Exception as e:
        return {"ok": False, "kind": "quake-getstatus", "note": type(e).__name__}
    finally:
        s.close()


def probe_raknet(host, port, timeout=3.0):
    magic = bytes.fromhex("00ffff00fefefefefdfdfdfd12345678")
    pkt = b"\x01" + struct.pack(">Q", int(time.time() * 1000) & 0xFFFFFFFFFFFF) + magic + struct.pack(">Q", 12345)
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(timeout)
    try:
        s.sendto(pkt, (host, port))
        data, _ = s.recvfrom(4096)
        if data[:1] == b"\x1c":
            return {"ok": True, "kind": "raknet-ping"}
        return {"ok": False, "kind": "raknet-ping", "note": f"reply {data[:8].hex()}"}
    except Exception as e:
        return {"ok": False, "kind": "raknet-ping", "note": type(e).__name__}
    finally:
        s.close()


def _varint(n):
    out = b""
    while True:
        b = n & 0x7F
        n >>= 7
        out += bytes([b | (0x80 if n else 0)])
        if not n:
            return out


def probe_minecraft(host, port, timeout=4.0):
    try:
        s = socket.create_connection((host, port), timeout=timeout)
        s.settimeout(timeout)
        h = host.encode()
        payload = _varint(0) + _varint(767) + _varint(len(h)) + h + struct.pack(">H", port) + _varint(1)
        s.sendall(_varint(len(payload)) + payload + b"\x01\x00")
        data = b""
        t0 = time.time()
        while time.time() - t0 < timeout and len(data) < 400:
            chunk = s.recv(2048)
            if not chunk:
                break
            data += chunk
            if b'"version"' in data or b'"players"' in data:
                break
        s.close()
        if b'"version"' in data or b'"players"' in data:
            return {"ok": True, "kind": "minecraft-slp"}
        return {"ok": False, "kind": "minecraft-slp", "note": f"{len(data)} bytes"}
    except Exception as e:
        return {"ok": False, "kind": "minecraft-slp", "note": type(e).__name__}


def probe_tcp(host, port, timeout=3.0):
    try:
        s = socket.create_connection((host, port), timeout=timeout)
        s.close()
        return {"ok": True, "kind": "tcp-connect"}
    except Exception as e:
        return {"ok": False, "kind": "tcp-connect", "note": type(e).__name__}


def run_probes(host, sockets, query_name):
    """Try every known query on every listening port; return list of attempts + joinable flag."""
    target = "127.0.0.1" if host in ("0.0.0.0", "") else host
    attempts = []
    seen = set()
    for s in sockets[:24]:
        key = (s["proto"], s["port"])
        if key in seen:
            continue
        seen.add(key)
        if s["proto"] == "udp":
            for fn in (probe_a2s, probe_quake, probe_raknet):
                r = fn(target, s["port"])
                r.update(proto="udp", port=s["port"])
                attempts.append(r)
                if r["ok"]:
                    break
        else:
            r = probe_tcp(target, s["port"])
            r.update(proto="tcp", port=s["port"])
            attempts.append(r)
            if r["ok"]:
                m = probe_minecraft(target, s["port"], 2.0)
                m.update(proto="tcp", port=s["port"])
                attempts.append(m)
    queried = [a for a in attempts if a["ok"] and a["kind"] != "tcp-connect"]
    tcp_ok = [a for a in attempts if a["ok"] and a["kind"] == "tcp-connect"]
    return {"target": target, "attempts": attempts, "query_ok": bool(queried), "tcp_connect_ok": bool(tcp_ok),
            "answered_by": [f"{a['kind']}:{a['proto']}/{a['port']}" for a in queried]}


# --------------------------------------------------------------------------- log signature scan
SIGS = [
    ("MISSING_LIB", "error", r"error while loading shared libraries: ([^:\s]+)",
     "Install the missing library (32-bit games need :i386 packages) or ship it with the game / LD_LIBRARY_PATH in the XML."),
    ("EXEC_FORMAT", "error", r"Exec format error|cannot execute binary file",
     "Wrong CPU architecture, or a Windows .exe without wine. Check <exe> and arch= in the XML."),
    ("LIBC_TOO_OLD", "error", r"version `(GLIBC[X]*_[0-9.]+)' not found",
     "Host libc/libstdc++ older than the build needs. Use a newer distro or a container for this game."),
    ("PORT_IN_USE", "error", r"Address already in use|Could not bind|bind\(\) failed|[Ff]ailed to bind|port \d+ (is )?(already )?in use",
     "A port is taken. Compare the ports this game really uses with the XML <reserve_ports>."),
    ("CRASH", "error", r"Segmentation fault|SIGSEGV|core dumped|Unhandled [Ee]xception|terminate called|Aborted",
     "The game crashed; see the console log around this line."),
    ("ILLEGAL_INSTR", "error", r"Illegal instruction", "CPU lacks an instruction set the binary needs (AVX/SSE4.x)."),
    ("OOM", "error", r"Cannot allocate memory|Out of memory|std::bad_alloc|OutOfMemoryError",
     "Not enough RAM at the settings used; see the memory numbers in this report."),
    ("EULA", "error", r"EULA|eula\.txt", "Needs eula.txt eula=true (add to <post_install>)."),
    ("JAVA", "error", r"java: command not found|Unable to access jarfile|UnsupportedClassVersionError|Could not find or load main class|No Java runtime",
     "Java missing or wrong version for this game."),
    ("NEEDS_DISPLAY", "error", r"cannot open display|Unable to open display|[Nn]o protocol specified|could not connect to display|Xlib:",
     "Wants an X display: run under xvfb or use -batchmode -nographics."),
    ("GSLT", "warn", r"Steam Game Server Login Token|sv_setsteamaccount|\bGSLT\b",
     "Needs a Steam Game Server Login Token (account-level setting) for public listing/join."),
    ("STEAM_API", "warn", r"SteamAPI_Init\(\) failed|steamclient\.so.*(not found|cannot|fail)|Failed to init SteamAPI|dlopen failed.*steam",
     "steamclient.so missing in ~/.steam/sdk32 or sdk64 (post_install symlink)."),
    ("PERMISSION", "warn", r"Permission denied", "File or directory permission problem for the server user."),
    ("MISSING_FILE", "warn", r"No such file or directory|[Cc]annot open (file|config)|[Cc]ould not (find|open|load) (the )?(file|config)",
     "A file the game expects is missing; may need a default config in <post_install>."),
    ("WINE", "warn", r"wine: |err:module:|err:virtual:", "wine problem; check prefix/dlls."),
]


def scan_logs(files):
    hits = {}
    for path in files:
        for line in read_text(path, 6_000_000).splitlines():
            for code, sev, rx, hint in SIGS:
                m = re.search(rx, line)
                if m:
                    h = hits.setdefault(code, {"severity": sev, "hint": hint, "lines": [], "files": set(), "groups": set()})
                    if len(h["lines"]) < 3 and line.strip()[:300] not in h["lines"]:
                        h["lines"].append(line.strip()[:300])
                    h["files"].add(os.path.basename(str(path)))
                    if m.groups():
                        h["groups"].add(m.group(1))
                    break  # SIGS is ordered most-specific first: one signature per line
    return hits


# --------------------------------------------------------------------------- installers
def disk_free(path):
    try:
        return shutil.disk_usage(path).free
    except Exception:
        return 0


def ensure_steamcmd(args, fakehome, rec):
    if args.steamcmd and Path(args.steamcmd).exists():
        return args.steamcmd
    cand = Path(fakehome) / "steamcmd" / "steamcmd.sh"
    if cand.exists():
        return str(cand)
    found = shutil.which("steamcmd")
    if found:
        return found
    rec.log("INFO", f"downloading steamcmd from {STEAMCMD_URL}")
    cand.parent.mkdir(parents=True, exist_ok=True)
    tgz = cand.parent / "steamcmd_linux.tar.gz"
    urllib.request.urlretrieve(STEAMCMD_URL, str(tgz))
    with tarfile.open(str(tgz)) as t:
        t.extractall(str(cand.parent))
    os.chmod(cand, 0o755)
    return str(cand)


def classify_steam_failure(text, used_account=False):
    if used_account:
        if re.search(r"Steam Guard code was invalid|Invalid Login Auth Code|code (has )?expired", text, re.I):
            return "STEAM_GUARD_INVALID"
        if re.search(r"Steam Guard|Two-?factor|Account Logon Denied|set_steam_guard_code", text, re.I):
            return "STEAM_GUARD_NEEDED"
        if re.search(r"Invalid Password|Login Failure|Rate Limit Exceeded|Account Disabled|Too many login failures|FAILED \(login", text, re.I):
            return "STEAM_BAD_LOGIN"
        if re.search(r"No subscription|Failed to install app .*\(No subscription\)", text, re.I):
            return "STEAM_NOT_OWNED"
    if re.search(r"Invalid Password|Login Failure|No subscription|Missing configuration|Rate Limit Exceeded|requires? (a )?(valid )?(steam )?(login|account)|Failed to install app .*\(No subscription\)", text, re.I):
        return "NEEDS_LOGIN"
    m = re.search(r"Error! App '(\d+)' state is (0x[0-9a-f]+) after update job", text)
    if m:
        return f"STEAM_STATE_{m.group(2)}"
    return "STEAM_UNKNOWN"


def _steam_run(plan, game_root, args, steamcmd, fakehome, outdir, rec, use_account, with_guard=False):
    """One full steamcmd install (with retries) as anonymous or as the panel's Steam account.
    Returns the install record, or the string 'NEEDS_LOGIN' when anonymous was refused."""
    mod = plan["mod"]
    lines = ["@ShutdownOnFailedCommand 1", "@NoPromptForPassword 1", f"@sSteamCmdForcePlatformType {plan['os']}"]
    if plan.get("arch") in ("x64", "x86_64", "64"):
        lines.append("@sSteamCmdForcePlatformBitness 64")
    elif plan.get("arch") in ("x86", "32"):
        lines.append("@sSteamCmdForcePlatformBitness 32")
    lines.append(f'force_install_dir "{game_root}"')
    shown = list(lines)                      # the copy that goes into the report: never holds a secret
    if use_account:
        if with_guard and STEAM_CREDS.get("guard"):
            lines.append(f"set_steam_guard_code {STEAM_CREDS['guard']}")
            shown.append("set_steam_guard_code ***")
        lines.append(f"login {STEAM_CREDS['user']} {STEAM_CREDS['pass']}")
        shown.append("login <panel Steam account> ***")
    else:
        lines.append("login anonymous")
        shown.append("login anonymous")
    app = f"app_update {mod['installer_name']}"
    if mod["betaname"]:
        app += f" -beta {mod['betaname']}" + (f" -betapassword {mod['betapwd']}" if mod["betapwd"] else "")
    tail = [app + (" validate" if args.validate else ""), "exit"]
    lines += tail
    shown += tail
    (Path(outdir) / "steamcmd_install.txt").write_text("\n".join(shown) + "\n", encoding="utf-8")
    log = Path(outdir) / "install_steamcmd.log"
    env = dict(os.environ)
    in_fake = str(Path(steamcmd).resolve()).startswith(str(Path(fakehome).resolve()))
    if not use_account or in_fake:
        env["HOME"] = str(fakehome)          # isolated; an account login on the agent's own steamcmd keeps the real HOME so its cached Steam Guard login is reused
    secret_script = None
    if use_account:
        fd, secret_script = tempfile.mkstemp(prefix=".gse_steam_", suffix=".txt", dir=str(fakehome))
        with os.fdopen(fd, "w", encoding="utf-8") as sf:
            sf.write("\n".join(lines) + "\n")
        script = Path(secret_script)
    else:
        script = Path(outdir) / "steamcmd_run.txt"
        script.write_text("\n".join(lines) + "\n", encoding="utf-8")
    who = ("account+guard code" if with_guard else "account") if use_account else "anonymous"
    last_err = ""
    try:
        for attempt in range(1, args.install_retries + 2):
            rec.log("INFO", f"steamcmd attempt {attempt} ({who}): {steamcmd} +runscript <script>")
            t0 = time.time()
            with open(log, "ab") as lf:
                lf.write(f"\n===== attempt {attempt} ({who}) {iso()} =====\n".encode())
                lf.flush()
                p = subprocess.Popen([steamcmd, "+runscript", str(script), "+exit"], stdout=lf, stderr=subprocess.STDOUT,
                                     stdin=subprocess.DEVNULL, env=env, cwd=str(Path(steamcmd).parent),
                                     start_new_session=not IS_WIN)
                last_beat = 0
                while p.poll() is None:
                    time.sleep(5)
                    el = time.time() - t0
                    if el - last_beat >= 60:
                        last_beat = el
                        rec.log("INFO", f"steamcmd still running {int(el)}s, game dir {human_bytes(dir_size(game_root))}")
                    if el > args.install_timeout:
                        with contextlib.suppress(Exception):
                            os.killpg(p.pid, signal.SIGKILL)
                        redact_file(log)
                        raise StageFail("FAIL_INSTALL", f"steamcmd timed out after {args.install_timeout}s")
            redact_file(log)
            out = read_text(log)
            if re.search(r"Success! App '\d+' fully installed", out):
                return {"seconds": round(time.time() - t0, 1), "attempts": attempt, "tool": "steamcmd", "login": who}
            cls = classify_steam_failure(out, use_account)
            last_err = cls
            rec.log("WARN", f"steamcmd attempt {attempt} ({who}) failed: {cls} rc={p.returncode}")
            if cls == "STEAM_GUARD_NEEDED":
                if not with_guard and STEAM_CREDS.get("guard"):
                    return "NEEDS_GUARD"
                raise StageFail("FAIL_STEAM_GUARD", "Steam wants a Steam Guard code for the panel's account on this machine and none is set. "
                                "Log in once by hand as the agent user (steamcmd +login <user>, enter the emailed code) so the login is cached, "
                                "or put a fresh code in the panel's Steam settings")
            if cls == "STEAM_GUARD_INVALID":
                raise StageFail("FAIL_STEAM_GUARD", "Steam rejected the Steam Guard code in the panel's Steam settings (codes are single use and "
                                "expire within minutes). Put a fresh code in, or log in once by hand as the agent user so the login is cached")
            if cls == "STEAM_BAD_LOGIN":
                raise StageFail("FAIL_STEAM_LOGIN", "Steam refused the panel's Steam account (wrong password, rate limit or locked); "
                                "see install_steamcmd.log. Not retried, to avoid locking the account")
            if cls == "STEAM_NOT_OWNED":
                raise StageFail("FAIL_STEAM_NOT_OWNED", f"the panel's Steam account has no license for app {mod['installer_name']}")
            if cls == "NEEDS_LOGIN" and not use_account:
                return "NEEDS_LOGIN"
            time.sleep(5)
    finally:
        if secret_script:
            with contextlib.suppress(OSError):
                os.remove(secret_script)
    raise StageFail("FAIL_INSTALL", f"steamcmd failed ({last_err}); see install_steamcmd.log")


def install_steam(plan, game_root, args, fakehome, outdir, rec):
    mod = plan["mod"]
    if not mod or not mod["installer_name"]:
        if plan.get("post_install"):
            rec.log("INFO", "no Steam app id: the XML installs through <post_install> only")
            return {"seconds": 0, "attempts": 1, "tool": "post_install-only"}
        raise StageFail("SKIPPED_NO_APPID", "no <installer_name> (Steam app id) for the selected mod")
    xml_login = mod["installer_login"]
    if xml_login and xml_login != "anonymous":
        raise StageFail("SKIPPED_NEEDS_LOGIN", f"installer_login={xml_login}: the XML names a Steam user but no password for it")
    have_account = bool(STEAM_CREDS.get("user") and STEAM_CREDS.get("pass"))
    mode = args.steam_login
    if mode == "account" and not have_account:
        raise StageFail("SKIPPED_NEEDS_LOGIN", "--steam-login account was asked for but no Steam account was supplied (--steam-cred-file)")
    steamcmd = ensure_steamcmd(args, fakehome, rec)
    order = {"anonymous": [False], "account": [True], "auto": [False, True] if have_account else [False]}[mode]
    for use_account in order:
        res = _steam_run(plan, game_root, args, steamcmd, fakehome, outdir, rec, use_account)
        if res == "NEEDS_GUARD":
            rec.log("INFO", "Steam wants a Steam Guard code for this machine: retrying once with the code from the panel's Steam settings")
            res = _steam_run(plan, game_root, args, steamcmd, fakehome, outdir, rec, use_account, with_guard=True)
        if res != "NEEDS_LOGIN":
            return res
        if use_account is False and True in order:
            rec.log("INFO", "Steam refused an anonymous login for this app: retrying with the panel's Steam account")
            continue
    hint = ("no Steam account was supplied to the tester (the panel passes the account from Settings > Steam user)"
            if not have_account else "Steam refused it")
    raise StageFail("SKIPPED_NEEDS_LOGIN", f"SteamCMD says this app needs a logged-in Steam account: {hint}")


def install_copy(plan, game_root, rec):
    src = plan["mod"]["installer_name"] if plan.get("mod") else ""
    if not src or not Path(src).is_dir():
        raise StageFail("FAIL_INSTALL", f"copy installer: source dir {src!r} missing")
    shutil.copytree(src, str(game_root), dirs_exist_ok=True)
    return {"seconds": 0, "attempts": 1, "tool": "copy"}


# The agent's own installation code (GSE/Installation.pm, the same file in the Linux and the Windows agent)
# does the whole rsync install: validation, the rsync arguments, retries, protected paths, post-install only after
# a good transfer, payload checks and the status record. This small Perl entry only configures the adapter, hands
# the request over exactly as the start_rsync_install_v2 RPC does (accept_job) and runs the job in this process
# (run_job, the body of the agent's detached worker), then writes the final status record as JSON.
RSYNC_INSTALL_PERL = r"""
use strict;
use warnings;
use JSON::PP ();

my ($lib_dir, $job_file) = @ARGV;
sub slurp { open(my $fh, '<', $_[0]) or die "$_[0]: $!\n"; local $/; my $text = <$fh>; close($fh); return $text; }
my $job = JSON::PP->new->decode(slurp($job_file));
unshift @INC, $lib_dir;
require GSE::Installation;
require GSE::InstallationAdapter;

my %settings = (run_dir => $job->{run_dir});
$settings{rsync_binary} = $job->{rsync_binary} if(defined $job->{rsync_binary} && $job->{rsync_binary} ne '');
GSE::InstallationAdapter::configure(%settings);

my %request = %{ $job->{request} };
my ($accepted, $code, $message) = GSE::Installation::accept_job(%request);
my $result;
if(!$accepted)
{
	$result = { accepted => JSON::PP::false, error_code => $code, error_message => $message };
}
else
{
	$SIG{TERM} = sub { $accepted->{terminated} = 1; };    # the worker's own TERM handling: stop rsync, record it
	GSE::Installation::run_job($accepted);
	my ($record, $error) = GSE::Installation::read_status($request{home_id}, $accepted->{id});
	$result = { accepted => JSON::PP::true, status => $record, error_message => $error };
}
open(my $out, '>', $job->{result_file}) or die "$job->{result_file}: $!\n";
print {$out} JSON::PP->new->canonical->encode($result);
close($out);
"""

# Phases of the agent's job, in order (see docs/features/unified-game-installation.md).
RSYNC_SETUP_PHASES = ("accepted", "prepare_destination", "unlock_files")
RSYNC_DOWNLOAD_PHASES = ("repository_check", "rsync")
RSYNC_LATE_PHASES = ("permissions", "restore_protection")


def find_agent_lib(args):
    """The folder that holds GSE/Installation.pm: --agent-dir, GSE_AGENT_DIR, the agent this script sits in
    (scripts/game-tester/ is two levels below the agent folder; the Windows agent keeps it in AgentScripts/),
    then any agent folder one or two levels under the home directory. None when there is none."""
    here = Path(__file__).resolve().parent
    bases = [getattr(args, "agent_dir", None), os.environ.get("GSE_AGENT_DIR")] + list(here.parents)[:3]
    home = Path.home()
    bases += sorted(home.glob("*"))
    bases += sorted(home.glob("*/*"))
    for base in bases:
        if not base:
            continue
        for lib in (Path(base), Path(base) / "AgentScripts"):
            if (lib / "GSE" / "Installation.pm").is_file():
                return lib
    return None


def rsync_outcome(result, has_post_install):
    """Turns the agent's final installation record into the report stages. Pure function, no I/O.
    Returns {"stages": [(name, result, detail), ...], "verdict": None or "FAIL_*"/"SKIPPED_*", "message": str,
    "error_code": str}.
    download = the transfer finished, payload = files and the expected executable are there,
    post_install = the XML's script ran and exited 0. A stage that was never reached is 'skip'."""
    stages = {}

    def put(name, res, detail=""):
        stages[name] = (name, res, detail)

    def finish(verdict, message, code=""):
        for name in ("download", "payload", "post_install"):
            if name not in stages:
                put(name, "skip", "not run: " + (message or "an earlier step failed"))
        return {"stages": list(stages.values()), "verdict": verdict, "message": message, "error_code": code}

    if not result:
        return finish("FAIL_INSTALL", "the agent installation code returned no result")
    if not result.get("accepted"):
        code, message = result.get("error_code") or "rejected", result.get("error_message") or ""
        if code == "rsync_missing":
            return finish("SKIPPED_NO_RSYNC", message, code)
        put("download", "fail", f"the agent refused the request ({code}): {message}")
        return finish("FAIL_INSTALL", f"the agent refused the request ({code}): {message}", code)
    st = result.get("status") or {}
    state, phase, code = st.get("state", ""), st.get("phase", ""), st.get("error_code") or ""
    message = f"{code or state}: {st.get('error_message') or ''}".strip(": ")
    transferred = f"{human_bytes(st.get('bytes_transferred'))} transferred, attempt {st.get('attempt')}"
    post_ok = ("pass", "post-install script exited 0") if has_post_install else ("skip", "the XML has no <post_install>")
    if state == "completed":
        put("download", "pass", "rsync finished, " + transferred)
        put("payload", "pass", "files installed and the executable is present")
        put("post_install", *post_ok)
        return finish(None, "")
    if phase in RSYNC_SETUP_PHASES:
        put("install_setup", "fail", message)
        return finish("FAIL_INSTALL_SETUP", message, code)
    if phase == "pre_install":
        put("pre_install", "fail", message)
        return finish("FAIL_PRE_INSTALL", message, code)
    if phase in RSYNC_DOWNLOAD_PHASES:
        put("download", "fail", message + (f" (rsync exit {st.get('exit_code')})" if st.get("exit_code") is not None else ""))
        return finish("FAIL_DOWNLOAD", message, code)
    put("download", "pass", "rsync finished, " + transferred)
    if phase == "verify_payload":
        put("payload", "fail", message)
        return finish("FAIL_PAYLOAD", message, code)
    if phase == "post_install":
        put("post_install", "fail", message)
        return finish("FAIL_POST_INSTALL", message, code)
    put("post_install", *post_ok)
    if phase == "verify_runtime":
        put("payload", "fail", message)
        return finish("FAIL_PAYLOAD", message, code)
    put("install_finish", "fail", message)
    return finish("FAIL_INSTALL_FINISH", message, code)


def wait_for_perl(proc, deadline, state_dir, progress, home_id):
    """Waits for the installer entry, passing the job's phase to the progress file. Stops it politely at the time limit."""
    while proc.poll() is None:
        if time.time() > deadline:
            proc.terminate()
            try:
                proc.wait(30)
            except subprocess.TimeoutExpired:
                proc.kill()
            return False
        time.sleep(1)
        for status_file in state_dir.glob(f"installations/home_{home_id}/*/status.json"):
            with contextlib.suppress(Exception):
                st = json.loads(status_file.read_text())
                progress.update(install_state=st.get("state"), install_phase=st.get("phase"), install_percent=st.get("progress_percent"))
    return True


def install_rsync(plan, work, home, game_root, args, fakehome, outdir, rec, progress, install_mode="install"):
    """Installs through GSE::Installation (the agent's code), then reports download, payload and post-install
    separately. No SteamCMD fallback: a failed rsync install stays a failure."""
    lib = find_agent_lib(args)
    if not lib:
        rec.stage("download", "skip", "the agent installation code (GSE/Installation.pm) was not found")
        raise StageFail("SKIPPED_NO_AGENT_CODE", "GSE/Installation.pm was not found; give --agent-dir or set GSE_AGENT_DIR (the agent must have the installation contract: agent_version reports install_contract)")
    perl = shutil.which("perl")
    if not perl:
        rec.stage("download", "skip", "perl was not found")
        raise StageFail("SKIPPED_NO_PERL", "perl is needed to run the agent installation code")
    home_id = 1   # one isolated state folder per test game, so one number is enough
    state_dir = Path(work) / "install_state" / plan["game_key"]
    shutil.rmtree(state_dir, ignore_errors=True)
    state_dir.mkdir(parents=True)
    exe_in_gamefiles = "/".join(x for x in (plan["exe_location"], plan["exe"]) if x)
    ctx = {"GAME_HOME_DIR": game_root, "MANAGEMENT_HOME_DIR": home}
    job = {"run_dir": str(state_dir), "rsync_binary": getattr(args, "rsync_binary", None) or "", "result_file": str(state_dir / "result.json"),
           "request": {"home_id": home_id, "management_home": str(home), "game_key": plan["rsync_key"],
                       "rsync_source": plan["rsync_source"], "exec_folder_path": plan["exe_location"], "exec_path": exe_in_gamefiles,
                       "precmd": resolve_tokens(plan.get("pre_install", ""), ctx), "postcmd": resolve_tokens(plan.get("post_install", ""), ctx),
                       "files_to_lock_unlock": "", "protected_files": "\n".join(plan["rsync_protect"]), "install_mode": install_mode}}
    (state_dir / "job.json").write_text(json.dumps(job))
    (state_dir / "entry.pl").write_text(RSYNC_INSTALL_PERL)
    t0 = time.time()
    with open(Path(outdir) / "install_rsync_entry.log", "ab") as entry_log:
        proc = subprocess.Popen([perl, str(state_dir / "entry.pl"), str(lib), str(state_dir / "job.json")], stdout=entry_log, stderr=entry_log,
                                stdin=subprocess.DEVNULL, env=dict(os.environ, HOME=str(fakehome)))
        in_time = wait_for_perl(proc, t0 + args.install_timeout, state_dir, progress, home_id)
    seconds = round(time.time() - t0, 1)
    result = None
    with contextlib.suppress(Exception):
        result = json.loads((state_dir / "result.json").read_text())
    for log in state_dir.rglob("install.log"):
        shutil.copy(log, Path(outdir) / "install_rsync.log")
    if result:
        write_json(Path(outdir) / "install_rsync_status.json", result)
    shutil.rmtree(state_dir, ignore_errors=True)
    outcome = rsync_outcome(result, bool(plan.get("post_install")))
    for name, res, detail in outcome["stages"]:
        rec.stage(name, res, detail)
    if not in_time:
        outcome["message"] = f"stopped after {args.install_timeout}s: " + outcome["message"]
    if outcome["error_code"] == "executable_missing":
        exe_path = Path(game_root) / exe_in_gamefiles
        rec.finding("error", "MISSING_EXE", f"{exe_path.relative_to(home)} does not exist after install",
                    evidence={"candidates": find_exe_candidates(game_root, plan["exe"])},
                    hint="Fix <exe>/<exe_location> in the XML; candidates found by name are listed.")
    if outcome["verdict"]:
        if not outcome["verdict"].startswith("SKIPPED"):
            rec.finding("error", "INSTALL_FAILED", outcome["message"], hint="See install_rsync.log (the agent's job log).")
        raise StageFail(outcome["verdict"], outcome["message"])
    st = result["status"]
    return {"seconds": seconds, "attempts": st.get("attempt") or 1, "tool": "rsync", "installation_id": st.get("installation_id"),
            "bytes_transferred": st.get("bytes_transferred"), "install_mode": install_mode, "rsync_source": plan["rsync_source"],
            "protected_paths": len(plan["rsync_protect"])}


MILESTONES = (("download", ("download",)), ("payload_validation", ("payload",)), ("post_install", ("post_install",)),
              ("dedicated_server_startup", ("start1", "start2")), ("query_response", ("joinable1", "joinable2")),
              ("clean_shutdown", ("stop1", "stop2")))


def build_milestones(stages):
    """The six things a rsync test reports separately (spec section 25), each pass, warn, fail, skip or not_run.
    A passing download says nothing about the game: startup, query and shutdown have their own entries."""
    out = {}
    for name, keys in MILESTONES:
        found = [stages[k] for k in keys if k in stages]
        if not found:
            out[name] = {"result": "not_run", "detail": ""}
            continue
        results = [f["result"] for f in found]
        worst = "fail" if "fail" in results else "warn" if "warn" in results else "skip" if "skip" in results else "pass"
        out[name] = {"result": worst, "detail": "; ".join(f["detail"] for f in found if f["detail"])}
    return out


def run_post_install(plan, game_root, home, fakehome, outdir, rec):
    body = plan.get("post_install", "").strip()
    if not body:
        return
    script = Path(home) / "post_install.sh"
    script.write_text("#!/bin/bash\n" + resolve_tokens(body, {"GAME_HOME_DIR": game_root,
                                                              "MANAGEMENT_HOME_DIR": home}) + "\n")
    env = dict(os.environ, HOME=str(fakehome))
    rc, out = run_cmd(["bash", str(script)], timeout=600, env=env, cwd=str(game_root))
    (Path(outdir) / "post_install.log").write_text(f"exit={rc}\n{out}")
    if rc != 0:
        rec.finding("warn", "POST_INSTALL_FAILED", f"<post_install> exited {rc}", out[-400:])


# --------------------------------------------------------------------------- start / stop
def find_exe_candidates(game_root, exe):
    base = os.path.basename(exe).lower()
    found = []
    depth0 = str(game_root).count(os.sep)
    for d, dirs, files in os.walk(str(game_root)):
        if d.count(os.sep) - depth0 > 6:
            dirs[:] = []
            continue
        for f in files:
            if f.lower() == base or (base and base.rsplit(".", 1)[0] and f.lower().startswith(base.rsplit(".", 1)[0]) and len(found) < 5):
                found.append(os.path.relpath(os.path.join(d, f), str(game_root)))
        if len(found) >= 10:
            break
    return found[:10]


def write_launcher(plan, home, game_root, run_dir, cmdline, fakehome, ctx):
    exe = plan["exe"]
    exe_path = os.path.join(run_dir, exe)
    ext = exe.lower()[-4:]
    if ext == ".jar":
        command = cmdline
    else:
        prefix = "wine " if ext in (".exe", ".bat") else ""
        command = f'{prefix}"{exe_path}" {cmdline}'
    env = resolve_tokens(plan.get("env", ""), ctx)
    pre = resolve_tokens(plan.get("pre_start", ""), ctx)
    sh = f"""#!/bin/bash
# generated by gse_game_test.py - mirrors the agent's serverStart.sh
cd "{run_dir}" || exit 97
export HOME="{fakehome}"
export TERM="${{TERM:-xterm}}"
{env}
{pre}
echo "[gse-test] launching: {command}"
{command}
rc=$?
echo "$rc" > "{home}/last-exit.txt"
echo "[gse-test] game exited with code $rc"
exit $rc
"""
    p = Path(home) / "serverStart.sh"
    p.write_text(sh)
    os.chmod(p, 0o755)
    with contextlib.suppress(OSError):
        if os.path.exists(exe_path):
            os.chmod(exe_path, os.stat(exe_path).st_mode | stat.S_IXUSR | stat.S_IXGRP)
    return str(p), command


def screen_ok():
    if IS_WIN or not shutil.which("screen"):
        return False
    rc, out = run_cmd(["screen", "--version"], 5)
    m = re.search(r"(\d+)\.(\d+)", out)
    return bool(m) and (int(m.group(1)), int(m.group(2))) >= (4, 6)


def launch(script, log_path, name, args, work):
    env = dict(os.environ)
    mode = args.launcher
    if mode == "auto":
        mode = "screen" if screen_ok() else "direct"
    if mode == "screen":
        sd = Path(work) / "screens"
        sd.mkdir(exist_ok=True)
        os.chmod(sd, 0o700)
        env["SCREENDIR"] = str(sd)
        rc, out = run_cmd(["screen", "-L", "-Logfile", str(log_path), "-dmS", name, "bash", script], 20, env=env)
        if rc != 0:
            raise StageFail("FAIL_START", f"screen failed: {out[:200]}")
        run_cmd(["screen", "-S", name, "-X", "logfile", "flush", "1"], 5, env=env)
        return {"mode": "screen", "name": name, "env": env}
    lf = open(log_path, "ab")
    p = subprocess.Popen(["bash", script], stdout=lf, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                         start_new_session=True, env=env)
    return {"mode": "direct", "pid": p.pid, "proc": p, "file": lf}


def kill_pids(pids, sig):
    for p in pids:
        if p > 1:
            with contextlib.suppress(Exception):
                os.kill(p, sig)


def stop_game(handle, tracker, rec, term_timeout):
    """SIGTERM everything, wait, SIGKILL leftovers. Returns dict."""
    procs = read_procs()
    pids = tracker.pids(procs)
    info = {"tracked_before": sorted(pids), "names": {str(p): procs[p]["name"] for p in pids if p in procs}}
    if not pids:
        info.update(graceful=True, killed=[], seconds=0)
        return info
    t0 = time.time()
    if handle.get("mode") == "screen":
        run_cmd(["screen", "-S", handle["name"], "-X", "quit"], 5, env=handle["env"])
    kill_pids(pids, signal.SIGTERM)
    while time.time() - t0 < term_timeout:
        time.sleep(1)
        left = tracker.pids(read_procs())
        if not left:
            break
    left = tracker.pids(read_procs())
    info["killed"] = []
    if left:
        procs = read_procs()
        info["killed"] = [{"pid": p, "name": procs.get(p, {}).get("name", "?")} for p in sorted(left)]
        rec.log("WARN", f"SIGTERM not enough after {term_timeout}s, SIGKILL: {info['killed']}")
        kill_pids(left, signal.SIGKILL)
        time.sleep(2)
    info["graceful"] = not info["killed"]
    info["seconds"] = round(time.time() - t0, 1)
    if handle.get("mode") == "screen":
        run_cmd(["screen", "-wipe"], 5, env=handle["env"])
    if handle.get("proc"):
        with contextlib.suppress(Exception):
            handle["proc"].wait(timeout=2)
    return info


# --------------------------------------------------------------------------- snapshots
def process_table(procs, pids):
    rows = []
    for pid in sorted(pids):
        i = procs.get(pid)
        if not i:
            continue
        r = {"pid": pid, "ppid": i["ppid"], "name": i["name"], "exe": i["exe"], "cwd": i["cwd"], "cmd": i["cmd"][:600],
             "threads": i["threads"], "rss_mb": round(i["rss"] / 1048576, 1),
             "cpu_ticks": i["utime"] + i["stime"], "fds": fd_count(pid)}
        r.update(proc_io(pid))
        rows.append(r)
    return rows


def sample_resources(tracker, seconds, interval, rec):
    series, prev_t, prev_ticks = [], None, None
    end = time.time() + seconds
    while True:
        procs = read_procs()
        pids = tracker.pids(procs)
        ticks = sum(procs[p]["utime"] + procs[p]["stime"] for p in pids if p in procs)
        rss = sum(procs[p]["rss"] for p in pids if p in procs)
        thr = sum(procs[p]["threads"] for p in pids if p in procs)
        t = time.time()
        cpu = None
        if prev_t is not None and t > prev_t:
            cpu = max(0.0, (ticks - prev_ticks) / CLK / (t - prev_t) * 100)
        series.append({"t": iso(t), "procs": len(pids), "rss_mb": round(rss / 1048576, 1), "threads": thr,
                       "cpu_pct": None if cpu is None else round(cpu, 1)})
        prev_t, prev_ticks = t, ticks
        if time.time() >= end:
            break
        time.sleep(interval)
    cpus = [s["cpu_pct"] for s in series if s["cpu_pct"] is not None]
    summ = {"samples": len(series), "peak_rss_mb": max((s["rss_mb"] for s in series), default=0),
            "avg_rss_mb": round(sum(s["rss_mb"] for s in series) / max(1, len(series)), 1),
            "peak_cpu_pct": max(cpus, default=0), "avg_cpu_pct": round(sum(cpus) / max(1, len(cpus)), 1),
            "peak_procs": max((s["procs"] for s in series), default=0),
            "peak_threads": max((s["threads"] for s in series), default=0)}
    return summ, series


def collect_logs(game_root, home, since, dest, console_rel, rec):
    dest = Path(dest)
    dest.mkdir(parents=True, exist_ok=True)
    if getattr(rec, "log_sources", None) is None:
        rec.log_sources = {}
    cands = []
    roots = [str(game_root), str(home)]
    for root in roots:
        d0 = root.count(os.sep)
        for d, dirs, files in os.walk(root):
            if d.count(os.sep) - d0 > 6:
                dirs[:] = []
                continue
            for f in files:
                if f.lower().endswith((".log", ".rpt", ".out", ".txt")) and "steamcmd" not in d.lower():
                    p = os.path.join(d, f)
                    try:
                        st = os.stat(p)
                    except OSError:
                        continue
                    if st.st_mtime >= since - 5 and st.st_size > 0 and not f.startswith(("serverStart", "post_install")):
                        cands.append((st.st_mtime, p))
    if console_rel:
        p = os.path.join(str(game_root), console_rel)
        if os.path.exists(p):
            cands.append((time.time(), p))
    cands = sorted(set(cands), reverse=True)[:30]
    copied = []
    for _, p in cands:
        rel = os.path.relpath(p, str(home)).replace(os.sep, "__")
        out = dest / rel
        try:
            size = os.path.getsize(p)
            with open(p, "rb") as f:
                head = b""
                if size > 1_000_000:
                    f.seek(-1_000_000, os.SEEK_END)
                    head = f"[game tester: the first {size - 1_000_000} bytes were cut, this is the end of the file]\n".encode()
                data = head + f.read()
            out.write_bytes(data)
            copied.append(str(out))
            rec.log_sources[str(out)] = p
        except OSError:
            pass
    return copied


# --------------------------------------------------------------------------- the XML must name the game's log
LOG_EXTS = (".log", ".rpt", ".out", ".txt")


def check_declared_log(rec, plan, game_root, sources):
    """The game XML must say where the game writes its log (<console_log>, relative to the game folder), or the
    panel cannot show it. Missing, or naming a file the game never wrote, is a blocker; the log files the game
    did write are listed so the XML can be fixed."""
    gr = str(game_root)
    rel = (plan.get("console_log") or "").strip()
    if rel:
        p = os.path.join(gr, rel)
        try:
            ok = os.path.isfile(p) and os.path.getsize(p) > 0
        except OSError:
            ok = False
        if ok:
            rec.stage("log_declared", "pass", f"<console_log> {rel}")
            return
    cands = sorted({os.path.relpath(s, gr).replace(os.sep, "/") for s in sources
                    if str(s).startswith(gr + os.sep) and str(s).lower().endswith(LOG_EXTS)} - {rel})
    if rel:
        code, msg = "LOG_DECLARED_MISSING", f"<console_log> says {rel} but the game did not write that file"
    else:
        code, msg = "LOG_NOT_DECLARED", "the game XML has no <console_log>, so the panel cannot show this game's log"
    rec.finding("error", code, msg, evidence={"candidates": cands[:20]},
                hint="add <console_log>path/relative/to/the/game/folder</console_log> naming the file the game writes its log to")
    rec.stage("log_declared", "fail", msg)


# --------------------------------------------------------------------------- one run (start + checks)
def one_run(n, plan, ctx, args, rec, home, game_root, run_dir, cmdline, base_port, declared, outdir, fakehome, work, ip):
    """Start the server, wait for ports, probe, sample. Returns run dict (and stops nothing)."""
    run = {"n": n, "started": iso()}
    t_start = time.time()
    log_path = Path(outdir) / f"console_run{n}.log"
    log_path.write_bytes(b"")
    script = str(Path(home) / "serverStart.sh")
    with contextlib.suppress(OSError):
        os.remove(Path(home) / "last-exit.txt")
    tracker = Tracker(home)
    name = f"GSETEST_{plan['game_key']}_{os.getpid()}"[:60]
    handle = launch(script, log_path, name, args, work)
    run["launcher"] = handle["mode"]
    run["tracker"] = tracker
    run["handle"] = handle
    rec.log("INFO", f"run {n}: launched via {handle['mode']}")
    ready_at = first_listen = None
    sockets = []
    probes = None
    exit_early = None
    timeline = []
    while time.time() - t_start < args.startup_timeout:
        time.sleep(args.poll)
        procs = read_procs()
        pids = tracker.pids(procs)
        sockets = listening_sockets(procs, pids)
        el = round(time.time() - t_start, 1)
        timeline.append({"t": el, "procs": len(pids), "listening": [f"{s['proto']}/{s['port']}" for s in sockets]})
        if not pids:
            code = read_text(Path(home) / "last-exit.txt", 20).strip()
            if code or el > 15:
                exit_early = {"exit_code": code or "unknown", "after_s": el}
                break
        if sockets and first_listen is None:
            first_listen = el
            rec.log("INFO", f"run {n}: first listening socket after {el}s: {[(s['proto'], s['port']) for s in sockets]}")
        if sockets:
            probes = run_probes(ip, sockets, plan.get("query_name", ""))
            if probes["query_ok"]:
                ready_at = el
                break
            if el - first_listen >= args.ready_grace:
                ready_at = el
                break
    run["startup_timeline"] = timeline
    run["seconds_to_first_listen"] = first_listen
    run["seconds_to_ready"] = ready_at
    run["exit_early"] = exit_early
    if exit_early:
        run["verdict"] = "FAIL_START"
        run["reason"] = f"process exited early (exit code {exit_early['exit_code']}) after {exit_early['after_s']}s"
    elif first_listen is None:
        alive = bool(tracker.pids(read_procs()))
        run["verdict"] = "FAIL_NO_PORTS" if alive else "FAIL_START"
        run["reason"] = ("process alive but nothing listening after %ss" % args.startup_timeout) if alive else "no process running"
    else:
        run["verdict"] = "OK"
    # snapshots + resource sampling (even for failures: shows what is running)
    if run["verdict"] == "OK":
        rec.log("INFO", f"run {n}: settling/sampling for {args.settle}s")
        summ, series = sample_resources(tracker, args.settle, args.sample_interval, rec)
        run["resources"] = summ
        run["resource_series"] = series
        probes = run_probes(ip, listening_sockets(read_procs(), tracker.pids(read_procs())), plan.get("query_name", ""))
    procs = read_procs()
    pids = tracker.pids(procs)
    sockets = listening_sockets(procs, pids)
    run["processes"] = process_table(procs, pids)
    run["sockets"] = sockets
    run["probes"] = probes
    run["joinable"] = bool(probes and probes["query_ok"])
    run["sys_load"] = sys_load()
    run["disk_bytes"] = dir_size(game_root)
    if not pids and run["verdict"] == "OK":
        run["verdict"] = "FAIL_START"
        run["reason"] = "server died during settle period"
    return run


def compare_runs(r1, r2, spec=None):
    def ports(r):
        return {(s["proto"], s["port"]) for s in r["sockets"] if not is_eph(s["port"], spec)}

    def eph(r):
        return {(s["proto"], s["port"]) for s in r["sockets"] if is_eph(s["port"], spec)}

    def sigs(r):
        # the screen wrapper is the harness's own launcher (its command line holds a per-run log name)
        return sorted((p["name"], re.sub(r"\d{5,}", "N", p["cmd"])) for p in r["processes"]
                      if p["name"].lower() != "screen")

    p1, p2 = ports(r1), ports(r2)
    s1, s2 = sigs(r1), sigs(r2)
    return {"same_ports": p1 == p2, "ports_only_run1": sorted(p1 - p2), "ports_only_run2": sorted(p2 - p1),
            "ephemeral_run1": sorted(eph(r1)), "ephemeral_run2": sorted(eph(r2)),
            "same_processes": s1 == s2,
            "processes_only_run1": [x for x in s1 if x not in s2], "processes_only_run2": [x for x in s2 if x not in s1],
            "process_count": [len(s1), len(s2)]}


def verify_stopped(tracker, run, wait_s, rec, base_ports, spec=None):
    """After stop: wait, then prove no process and no port is left."""
    rec.log("INFO", f"waiting {wait_s}s before verifying everything is gone")
    t0 = time.time()
    while time.time() - t0 < wait_s:
        time.sleep(min(10, max(1, wait_s - (time.time() - t0))))
    procs = read_procs()
    left = tracker.pids(procs)
    left_info = [{"pid": p, "name": procs[p]["name"], "cmd": procs[p]["cmd"][:300]} for p in sorted(left) if p in procs]
    ports = {(s["proto"], s["port"]) for s in run["sockets"]} | {(p[0], p[1]) for p in base_ports}
    ports = {p for p in ports if not is_eph(p[1], spec)}  # outbound/ephemeral sockets are not "game ports"
    still_listen = all_listeners_on_ports(ports)
    not_free = [{"proto": pr, "port": po} for (pr, po) in sorted(ports) if not bind_free(po, pr)]
    res = {"waited_s": wait_s, "leftover_processes": left_info, "ports_still_listening": still_listen,
           "ports_not_bindable": not_free,
           "clean": not left_info and not still_listen and not not_free}
    if left_info:
        kill_pids(left, signal.SIGKILL)
        time.sleep(2)
    return res


# --------------------------------------------------------------------------- one game
def test_game(xml_path, args, progress, work, report_root, port_state, sysinfo, fakehome, idx, total):
    key_guess = Path(xml_path).stem
    outdir = Path(report_root) / key_guess
    if (outdir / "report.json").exists() and not args.force:
        try:
            old = json.loads((outdir / "report.json").read_text())
            if str(old.get("verdict", "")).startswith(FINAL_VERDICT_PREFIXES):
                return old
        except Exception:
            pass
    if outdir.exists():
        shutil.rmtree(outdir, ignore_errors=True)
    rec = Recorder(outdir, progress)
    progress.update(game=key_guess, index=idx, total=total, phase="start")
    shutil.copy(xml_path, outdir / "game.xml")
    report = {"game_file": key_guess, "script_version": VERSION, "started": iso(), "host": sysinfo,
              "xml_sha256": hashlib.sha256(Path(xml_path).read_bytes()).hexdigest()[:16], "args": vars(args)}
    verdict = "FAIL_INTERNAL"
    home = None
    tracker_final = None
    handle_final = None
    runs, stops = [], []
    try:
        with rec.phase("parse-xml"):
            try:
                plan = load_plan(xml_path, args.os, args.mod)
            except Exception as e:
                raise StageFail("SKIPPED_XML_INVALID", f"{type(e).__name__}: {e}")
            report["plan"] = {k: v for k, v in plan.items() if k not in ("post_install",)}
            report["game_key"] = plan["game_key"]
            report["game_name"] = plan["game_name"]
            if plan.get("os_missing"):
                raise StageFail("SKIPPED_NO_OS_BLOCK", f"no <{args.os}> block (has: {plan['os_available']})")
            if not plan["exe"]:
                raise StageFail("SKIPPED_NO_EXE", "XML has no <exe>")
            inst_kind = plan["installer"]
            if not inst_kind:
                raise StageFail("SKIPPED_NO_INSTALLER", "XML defines no installer (the panel cannot install it; files must be uploaded)")
            if inst_kind not in ("steamcmd", "copy", "rsync"):
                raise StageFail("SKIPPED_INSTALLER_UNSUPPORTED", f"installer '{inst_kind}' is not automated (steamcmd, copy and rsync are)")
        if args.dry_run:
            verdict = "DRY_RUN"
        else:
            home = Path(work) / "homes" / plan["game_key"]
            game_root = home / "gamefiles"
            if disk_free(work) < args.min_free_gb * 1024 ** 3:
                raise StageFail("SKIPPED_LOW_DISK", f"less than {args.min_free_gb} GB free in {work}")
            if home.exists():
                shutil.rmtree(home, ignore_errors=True)
            game_root.mkdir(parents=True)
            (home / MARKER).write_text(iso())
            base_port, port_spec = port_state.allocate(plan)
            ip = args.ip if args.ip != "auto" else primary_ip()
            players = min(plan["max_players"] or args.players, args.players)
            run_dir = str(game_root / plan["exe_location"]) if plan["exe_location"] else str(game_root)
            ctx = {"GAME_HOME_DIR": str(game_root), "MANAGEMENT_HOME_DIR": str(home),
                   "GAME_SHARED_DIR": str(home / "shared"), "STEAM_CMD_DIR": str(Path(fakehome) / "steamcmd")}
            cmdline, unresolved, reserved = build_cmdline(plan, base_port, ip, players, ctx)
            declared = [("tcp", base_port), ("udp", base_port)] + [(pr, p) for p in reserved.values() for pr in ("tcp", "udp")]
            report["run_config"] = {"ip": ip, "base_port": base_port, "reserved_ports": reserved, "players": players,
                                    "command_line_args": cmdline, "run_dir": run_dir, "unresolved_placeholders": unresolved,
                                    "home": str(home)}
            if unresolved:
                rec.finding("warn", "UNRESOLVED_PLACEHOLDER", f"placeholders left empty in cli_template: {unresolved}",
                            hint="Define them in <cli_params>/<server_params> or the game may start without that option.")
            rec.log("INFO", f"plan: exe={plan['exe']} run_dir={run_dir} args={cmdline!r} port={base_port} reserved={reserved}")

            # ---- install
            t_inst = time.time()
            disk_before = disk_free(work)
            try:
                with rec.phase("install") as ph:
                    if plan["installer"] == "steamcmd":
                        inst = install_steam(plan, game_root, args, fakehome, outdir, rec)
                    elif plan["installer"] == "rsync":
                        # the agent's installation code runs <post_install> itself, and only after a good transfer
                        inst = install_rsync(plan, work, home, game_root, args, fakehome, outdir, rec, progress)
                    else:
                        inst = install_copy(plan, game_root, rec)
                    if plan["installer"] != "rsync":
                        run_post_install(plan, game_root, home, fakehome, outdir, rec)
                    inst["disk_bytes"] = dir_size(game_root)
                    inst["disk_free_delta_bytes"] = disk_before - disk_free(work)
                    report["install"] = inst
                    ph["detail"] = f"{human_bytes(inst['disk_bytes'])} in {inst['seconds']}s"
                if plan["installer"] != "rsync":
                    rec.stage("install", "pass", report["install"].get("tool", ""))
            except StageFail as e:
                if plan["installer"] != "rsync":   # install_rsync records its own stages and findings
                    rec.stage("install", "skip" if e.verdict.startswith("SKIPPED") else "fail", e.msg)
                    if not e.verdict.startswith("SKIPPED"):
                        rec.finding("error", "INSTALL_FAILED", e.msg, hint="See install_steamcmd.log.")
                raise

            exe_path = Path(run_dir) / plan["exe"]
            if not exe_path.exists():
                cands = find_exe_candidates(game_root, plan["exe"])
                rec.finding("error", "MISSING_EXE", f"{exe_path.relative_to(home)} does not exist after install",
                            evidence={"candidates": cands},
                            hint="Fix <exe>/<exe_location> in the XML; candidates found by name are listed.")
                rec.stage("start1", "fail", "executable missing")
                raise StageFail("FAIL_START", "executable missing after install")
            # library check
            if not IS_WIN and shutil.which("ldd"):
                try:
                    with open(exe_path, "rb") as f:
                        is_elf = f.read(4) == b"\x7fELF"
                except OSError:
                    is_elf = False
                if is_elf:
                    envsh = resolve_tokens(plan.get("env", ""), ctx)
                    rc, out = run_cmd(["bash", "-c", f'cd "{run_dir}"; {envsh}\nldd "{exe_path}"'], 30,
                                      env=dict(os.environ, HOME=str(fakehome)))
                    (outdir / "ldd.txt").write_text(out)
                    missing = re.findall(r"^\s*(\S+) => not found", out, re.M)
                    report["missing_libs"] = missing
                    if missing:
                        rec.finding("error", "MISSING_LIB", f"ldd reports missing libraries: {', '.join(missing)}",
                                    hint="Install them (32-bit games need the :i386 package) or ship them in the game folder.")
            script, command = write_launcher(plan, home, game_root, run_dir, cmdline, fakehome, ctx)
            (outdir / "serverStart.sh").write_text(read_text(script))
            report["run_config"]["launch_command"] = command
            for rel in plan.get("config_files", []):
                p = game_root / rel
                if p.exists():
                    (outdir / ("config__" + rel.replace("/", "__"))).write_bytes(p.read_bytes()[:200000])

            for n in (1, 2):
                since = time.time()
                with rec.phase(f"start-run{n}") as ph:
                    run = one_run(n, plan, ctx, args, rec, home, game_root, run_dir, cmdline, base_port, declared,
                                  outdir, fakehome, work, ip)
                    tracker_final, handle_final = run["tracker"], run["handle"]
                    ph["detail"] = run["verdict"] + (": " + run.get("reason", "") if run.get("reason") else "")
                    runs.append(run)
                    # logs
                    time.sleep(2)
                    copied = collect_logs(game_root, home, since, outdir / f"game_logs_run{n}", plan.get("console_log", ""), rec)
                    run["game_logs"] = [os.path.relpath(c, outdir) for c in copied]
                    if n == 1 and run["verdict"] == "OK":
                        check_declared_log(rec, plan, game_root, list(getattr(rec, "log_sources", {}).values()))
                    scan = scan_logs([outdir / f"console_run{n}.log"] + [Path(c) for c in copied])
                    run["log_signatures"] = {k: {"lines": v["lines"], "files": sorted(v["files"]),
                                                  "groups": sorted(v["groups"])[:6]} for k, v in scan.items()}
                    for code, v in scan.items():
                        sev = v["severity"]
                        if run["verdict"] != "OK" or sev == "error" or n == 1:
                            rec.finding(sev, code, f"run {n}: " + (v["lines"][0] if v["lines"] else code),
                                        evidence={"files": sorted(v["files"]), "values": sorted(v["groups"])[:6]},
                                        hint=v["hint"])
                if run["verdict"] != "OK":
                    rec.stage(f"start{n}", "fail", run.get("reason", run["verdict"]))
                    # still stop whatever is running, then bail out
                    st = stop_game(handle_final, tracker_final, rec, args.term_timeout)
                    stops.append(st)
                    raise StageFail(run["verdict"] if n == 1 else "FAIL_RESTART", run.get("reason", ""))
                rec.stage(f"start{n}", "pass", f"ready in {run['seconds_to_ready']}s")
                if run["joinable"]:
                    rec.stage(f"joinable{n}", "pass", ", ".join(run["probes"]["answered_by"]))
                else:
                    rec.stage(f"joinable{n}", "warn", "listening but no query protocol answered")
                    rec.finding("warn", "NOT_QUERYABLE", f"run {n}: ports are open but no known query protocol answered",
                                evidence=run["probes"]["attempts"][:8] if run["probes"] else None,
                                hint="Joinability unverified: add a probe for this game or check query port in XML.")
                declared_set = {p for p in declared}
                actual = {(s["proto"], s["port"]) for s in run["sockets"]
                          if not is_eph(s["port"], port_spec)}
                declared_tcp_udp = {(p[1]) for p in declared}
                undeclared = sorted(x for x in actual if x[1] not in declared_tcp_udp)
                not_listening = sorted({p for p in reserved.values()} - {a[1] for a in actual})
                run["undeclared_ports"] = undeclared
                run["declared_not_listening"] = not_listening
                if undeclared and n == 1:
                    rec.finding("info", "UNDECLARED_PORT", f"listening on ports not derived from the assigned base port: {undeclared}",
                                hint="Add to <reserve_ports> (offset) or note as fixed ports; needed for firewall/port reservation.")
                if not_listening and n == 1:
                    rec.finding("warn", "DECLARED_PORT_NOT_LISTENING", f"reserved ports not in use: {not_listening}",
                                hint="Check <reserve_ports> offsets against the ports the game really opens.")
                # stop
                with rec.phase(f"stop-run{n}") as ph:
                    st = stop_game(handle_final, tracker_final, rec, args.term_timeout)
                    stops.append(st)
                    wait = args.stop_wait if n == 1 else args.final_wait
                    vs = verify_stopped(tracker_final, run, wait, rec, declared if n == 1 else [], port_spec)
                    st["verify"] = vs
                    ph["detail"] = f"graceful={st['graceful']} clean={vs['clean']}"
                    if not st["graceful"]:
                        rec.finding("warn", "NOT_GRACEFUL", f"run {n}: needed SIGKILL for {st['killed']}",
                                    hint="Game ignores SIGTERM; the panel must use force stop or a console 'quit' command.")
                    if not vs["clean"]:
                        rec.finding("error", "STOP_NOT_CLEAN", f"run {n}: after stop + {wait}s something is still there",
                                    evidence={"processes": vs["leftover_processes"], "listening": vs["ports_still_listening"],
                                              "not_bindable": vs["ports_not_bindable"]},
                                    hint="Orphan child processes or ports kept; stop logic must kill the whole tree.")
                if not vs["clean"]:
                    rec.stage(f"stop{n}", "fail", "processes/ports left after stop")
                    raise StageFail("FAIL_STOP", f"run {n}: leftover processes/ports after stop")
                rec.stage(f"stop{n}", "pass" if st["graceful"] else "warn", "graceful" if st["graceful"] else "needed SIGKILL")
            cmp_ = compare_runs(runs[0], runs[1], port_spec)
            report["restart_comparison"] = cmp_
            if cmp_["same_ports"] and cmp_["same_processes"]:
                rec.stage("restart_consistency", "pass", "same ports and processes")
            else:
                rec.stage("restart_consistency", "fail", "ports or processes differ after restart")
                rec.finding("error", "RESTART_MISMATCH", "second start differs from first",
                            evidence=cmp_, hint="Ports or child processes changed after a restart; look for stale lock/config rewrites.")
            verdict = None
    except StageFail as e:
        verdict = e.verdict
        rec.log("ERROR", f"stopping: {e.verdict}: {e.msg}")
        report["stop_reason"] = e.msg
    except Exception as e:
        import traceback
        verdict = "FAIL_INTERNAL"
        rec.log("ERROR", "internal error: " + traceback.format_exc())
        report["stop_reason"] = f"{type(e).__name__}: {e}"
    finally:
        # always kill leftovers and uninstall
        if tracker_final is not None:
            with contextlib.suppress(Exception):
                left = tracker_final.pids(read_procs())
                if left:
                    rec.log("WARN", f"cleanup: killing leftovers {sorted(left)}")
                    kill_pids(left, signal.SIGKILL)
                    time.sleep(1)
        if home is not None and not args.keep:
            try:
                with rec.phase("uninstall") as ph:
                    if not (home / MARKER).exists() or not under(str(home), str(Path(work) / "homes")):
                        raise StageFail("FAIL_UNINSTALL", "refusing to delete: marker/path check failed")
                    size = dir_size(home)

                    def _chmod_rm(func, path, exc):
                        with contextlib.suppress(Exception):
                            os.chmod(path, 0o777)
                            func(path)
                    shutil.rmtree(str(home), onerror=_chmod_rm)
                    if home.exists():
                        raise StageFail("FAIL_UNINSTALL", "folder still exists after delete")
                    report["uninstall"] = {"freed_bytes": size}
                    ph["detail"] = f"freed {human_bytes(size)}"
                    rec.stage("uninstall", "pass", f"freed {human_bytes(size)}")
            except StageFail as e:
                rec.stage("uninstall", "fail", e.msg)
                if verdict is None:
                    verdict = e.verdict
            except Exception as e:
                rec.stage("uninstall", "fail", str(e))
                if verdict is None:
                    verdict = "FAIL_UNINSTALL"
        elif home is not None:
            rec.stage("uninstall", "skip", "--keep")
    if verdict is None:
        failed = [k for k, v in rec.stages.items() if v["result"] == "fail"]
        stage_res = [v["result"] for v in rec.stages.values()]
        if failed:
            verdict = "FAIL_RESTART_MISMATCH" if failed[0] == "restart_consistency" else "FAIL_" + failed[0].upper()
        else:
            verdict = "PASS_WITH_WARNINGS" if "warn" in stage_res else "PASS"
    report["runs"] = [{k: v for k, v in r.items() if k not in ("tracker", "handle")} for r in runs]
    report["stops"] = stops
    report["verdict"] = verdict
    report["stages"] = rec.stages
    if plan_installer_is_rsync(report):
        report["milestones"] = build_milestones(rec.stages)
    report["findings"] = rec.findings
    report["phases"] = rec.phases
    report["finished"] = iso()
    write_json(outdir / "report.json", report)
    (outdir / "report.md").write_text(render_markdown(report))
    rec.close()
    return report


# --------------------------------------------------------------------------- reports
def plan_installer_is_rsync(report):
    return (report.get("plan") or {}).get("installer") == "rsync"


def render_markdown(r):
    L = []
    a = L.append
    a(f"# {r.get('game_name') or r['game_file']} (`{r.get('game_key', r['game_file'])}`) - {r['verdict']}")
    a("")
    a(f"- XML: `game.xml` (sha256 {r['xml_sha256']}), script v{r['script_version']}")
    a(f"- Host: {r['host'].get('hostname')} / {r['host'].get('distro', r['host'].get('platform'))} / "
      f"{r['host'].get('cpus')} CPU / {r['host'].get('mem_total_mb')} MB RAM")
    a(f"- Started {r['started']}, finished {r.get('finished')}")
    if r.get("stop_reason"):
        a(f"- **Stopped early:** {r['stop_reason']}")
    a("")
    a("## Stage results")
    a("| stage | result | detail |")
    a("|---|---|---|")
    for k, v in r.get("stages", {}).items():
        a(f"| {k} | {v['result']} | {v['detail']} |")
    a("")
    ms = r.get("milestones")
    if ms:
        a("## Milestones (each one is reported on its own)")
        a("A finished download is not a working game: only startup, a query answer and a clean shutdown show that.")
        a("")
        a("| milestone | result | detail |")
        a("|---|---|---|")
        for k, v in ms.items():
            a(f"| {k} | {v['result']} | {v['detail']} |")
        a("")
    rc = r.get("run_config")
    if rc:
        a("## How it was run")
        a(f"- base port **{rc['base_port']}**, reserved ports {rc['reserved_ports']}, players {rc['players']}, ip {rc['ip']}")
        a(f"- launch: `{rc.get('launch_command', '')}`")
        if rc.get("unresolved_placeholders"):
            a(f"- placeholders left empty: {rc['unresolved_placeholders']}")
        if r.get("install"):
            i = r["install"]
            a(f"- install: {i['tool']}, {i['seconds']}s, {human_bytes(i['disk_bytes'])} on disk, attempts {i['attempts']}")
        a("")
    for run in r.get("runs", []):
        a(f"## Run {run['n']} - {run['verdict']} (launcher: {run['launcher']})")
        a(f"- first listen after {run['seconds_to_first_listen']}s, ready after {run['seconds_to_ready']}s, joinable: **{run['joinable']}**")
        res = run.get("resources")
        if res:
            a(f"- RAM peak {res['peak_rss_mb']} MB (avg {res['avg_rss_mb']}), CPU peak {res['peak_cpu_pct']}% (avg {res['avg_cpu_pct']}%), "
              f"processes {res['peak_procs']}, threads {res['peak_threads']}")
        a(f"- game folder {human_bytes(run['disk_bytes'])}")
        a("")
        a("| proto | port | ip | process |")
        a("|---|---|---|---|")
        for s in run["sockets"]:
            a(f"| {s['proto']} | {s['port']} | {s['ip']} | {s['proc']} (pid {s['pid']}) |")
        a("")
        a("| pid | ppid | name | RSS MB | threads | fds | command |")
        a("|---|---|---|---|---|---|---|")
        for p in run["processes"]:
            a(f"| {p['pid']} | {p['ppid']} | {p['name']} | {p['rss_mb']} | {p['threads']} | {p['fds']} | `{p['cmd'][:140]}` |")
        a("")
        if run.get("probes"):
            for x in run["probes"]["attempts"][:12]:
                a(f"- probe {x['proto']}/{x['port']} {x['kind']}: {'OK' if x['ok'] else 'no'} {x.get('server_name', x.get('note', ''))}")
        a("")
    for i, st in enumerate(r.get("stops", []), 1):
        v = st.get("verify", {})
        a(f"## Stop {i}")
        a(f"- graceful: {st.get('graceful')}, took {st.get('seconds')}s, killed: {st.get('killed')}")
        if v:
            a(f"- after {v['waited_s']}s: leftover processes {len(v['leftover_processes'])}, ports still listening {len(v['ports_still_listening'])}, ports not bindable {len(v['ports_not_bindable'])} -> **{'CLEAN' if v['clean'] else 'NOT CLEAN'}**")
        a("")
    c = r.get("restart_comparison")
    if c:
        a("## Restart comparison")
        a(f"- same ports: **{c['same_ports']}** (only run1 {c['ports_only_run1']}, only run2 {c['ports_only_run2']}; ephemeral ignored: {c['ephemeral_run1']} / {c['ephemeral_run2']})")
        a(f"- same processes: **{c['same_processes']}** (counts {c['process_count']})")
        a("")
    af = r.get("autofix")
    if af:
        a("## Auto-fix")
        a(f"- First attempt: {af['first_verdict']}. After {len(af['attempts'])} fix round(s): **{r['verdict']}**"
          + (" (the fix worked)" if af["fixed"] else " (still failing)"))
        for f in af["applied"]:
            a(f"- `{f['id']}` ({f['kind']}): {f['problem']} -> {f['action']}" + (f" [not applied: {f['not_applied']}]" if f.get("not_applied") else ""))
        if af["xml_changed"]:
            a("- XML change: `game.xml.diff` (original `game.original.xml`, fixed `game.fixed.xml`). The panel XML is NOT changed by the tester.")
        a("- Failed attempts are kept in `attempts/`.")
        a("")
    a("## Findings")
    if not r.get("findings"):
        a("- none")
    for f in r.get("findings", []):
        a(f"- **[{f['severity']}] {f['code']}**: {f['message']}")
        if f.get("hint"):
            a(f"  - hint: {f['hint']}")
        if f.get("evidence"):
            a(f"  - evidence: `{json.dumps(f['evidence'], default=str)[:400]}`")
    a("")
    a("## Timeline")
    a("| phase | status | seconds | detail |")
    a("|---|---|---|---|")
    for p in r.get("phases", []):
        a(f"| {p['name']} | {p['status']} | {p.get('seconds')} | {p.get('detail', '')} |")
    a("")
    a("Files in this folder: `report.json` (everything, machine readable), `timeline.log`, `console_run1.log`, "
      "`console_run2.log`, `game_logs_run1/`, `game_logs_run2/`, `install_steamcmd.log` (rsync: `install_rsync.log`, `install_rsync_status.json`), `serverStart.sh`, `ldd.txt`, `game.xml`.")
    return "\n".join(L) + "\n"


def write_summary(report_root, reports):
    rows = []
    for r in reports:
        run1 = (r.get("runs") or [{}])[0]
        res = run1.get("resources") or {}
        cmp_ = r.get("restart_comparison") or {}
        rows.append({
            "game_file": r["game_file"], "game_name": r.get("game_name", ""), "verdict": r["verdict"],
            "install_s": (r.get("install") or {}).get("seconds", ""),
            "disk_mb": round((r.get("install") or {}).get("disk_bytes", 0) / 1048576) if r.get("install") else "",
            "ready_s": run1.get("seconds_to_ready", ""), "joinable": run1.get("joinable", ""),
            "ports": " ".join(f"{s['proto']}/{s['port']}" for s in run1.get("sockets", [])),
            "peak_rss_mb": res.get("peak_rss_mb", ""), "avg_cpu_pct": res.get("avg_cpu_pct", ""),
            "procs": res.get("peak_procs", ""),
            "stop_clean": (all(s["verify"]["clean"] for s in r["stops"] if s.get("verify"))
                           if any(s.get("verify") for s in r.get("stops", [])) else ""),
            "restart_same": (cmp_.get("same_ports") and cmp_.get("same_processes")) if cmp_ else "",
            "top_findings": "; ".join(sorted({f["code"] for f in r.get("findings", []) if f["severity"] == "error"}))[:200],
            "reason": r.get("stop_reason", "")[:160],
        })
    rows.sort(key=lambda x: (x["verdict"], x["game_file"]))
    write_json(Path(report_root) / "summary.json", rows)
    if rows:
        with open(Path(report_root) / "summary.csv", "w", newline="", encoding="utf-8") as f:
            w = csv.DictWriter(f, fieldnames=list(rows[0].keys()))
            w.writeheader()
            w.writerows(rows)
    counts = {}
    for r in rows:
        counts[r["verdict"]] = counts.get(r["verdict"], 0) + 1
    md = ["# GSE game test summary", "", f"Generated {iso()} - {len(rows)} games", ""]
    md += [f"- {k}: {v}" for k, v in sorted(counts.items())]
    md += ["", "| game | verdict | install s | disk MB | ready s | joinable | ports | peak RAM MB | avg CPU % | stop clean | restart same | errors / reason |",
           "|---|---|---|---|---|---|---|---|---|---|---|---|"]
    for r in rows:
        md.append(f"| {r['game_file']} | {r['verdict']} | {r['install_s']} | {r['disk_mb']} | {r['ready_s']} | {r['joinable']} | {r['ports']} | "
                  f"{r['peak_rss_mb']} | {r['avg_cpu_pct']} | {r['stop_clean']} | {r['restart_same']} | {r['top_findings'] or r['reason']} |")
    (Path(report_root) / "summary.md").write_text("\n".join(md) + "\n")
    (Path(report_root) / "INDEX.md").write_text(
        "# How to read these reports\n\n"
        "- `summary.md` / `summary.csv` / `summary.json`: one line per game.\n"
        "- `<game>/report.md`: human summary; `<game>/report.json`: every fact (processes, ports, probes, resources, findings).\n"
        "- `<game>/console_run1.log`, `console_run2.log`: raw console output of each start.\n"
        "- `<game>/game_logs_run*/`: log files the game wrote (path separators replaced by `__`).\n"
        "- `<game>/timeline.log`: every step with timestamps. `<game>/install_steamcmd.log`: installer output.\n"
        "- Verdicts: PASS, PASS_AFTER_FIX, PASS_WITH_WARNINGS, FAIL_<STAGE>, SKIPPED_<WHY>.\n"
        "- Findings with severity `error` are the config/package changes to make before retesting.\n")


class PortAllocator:
    """Assigns the game port the way the panel does.

    The panel walks an assigned range in port_increment steps and takes the first game port that is
    not already in use (its database lists the ports of existing homes). Here the same walk is done
    over --port-range, and a candidate is only taken when the game port AND every <reserve_ports>
    port derived from it (base + offset, or base - offset for type="subtract") is
      * not in --avoid-ports (the panel passes the ports its database has assigned on this IP),
      * not already listening on this machine (tcp and udp can be bound).
    Each call starts after the previous pick, so a re-run after a port clash gets a different block.
    --assigned-port makes the panel's choice final (it is still checked, never silently moved).
    """

    def __init__(self, start, end, increment, avoid=(), fixed=None):
        self.start, self.end, self.increment = start, end, max(1, increment)
        self.avoid = set(avoid)
        self.fixed = fixed
        self.cursor = 0

    def allocate(self, plan):
        cands = [self.fixed] if self.fixed else list(range(self.start, self.end + 1, self.increment))
        if not cands:
            raise StageFail("SKIPPED_NO_FREE_PORTS", f"empty port range {self.start}-{self.end}")
        order = cands[self.cursor % len(cands):] + cands[:self.cursor % len(cands)]
        tried = []
        for base in order:
            ports = [base] + list(reserved_ports(plan, base).values())
            self.cursor = (cands.index(base) + 1) % len(cands)
            if any(p < 1 or p > 65535 or p in self.avoid for p in ports):
                tried.append((base, "assigned elsewhere or out of range"))
                continue
            busy = [p for p in ports for pr in ("tcp", "udp") if not bind_free(p, pr)]
            if busy:
                tried.append((base, f"in use: {sorted(set(busy))}"))
                continue
            lo, hi = min(ports), max(ports)
            return base, (min(self.start, lo), max(self.end + 1, hi + 1))
        raise StageFail("SKIPPED_NO_FREE_PORTS",
                        f"no free port block in {self.start}-{self.end} step {self.increment}: {tried[:6]}")


# --------------------------------------------------------------------------- auto-fix
CDATA_RX = re.compile(r"^(\s*)<!\[CDATA\[(.*)\]\]>(\s*)$", re.S)


def xml_edit_tag(text, os_name, tag, fn, cdata=False):
    """Set <tag> in a game XML by text edit (comments and layout stay as they are).

    Looks inside the <os_name> block first, then at the XML root (older files keep exe/pre_start/... there).
    fn(old_text) -> new_text gets the unescaped old content ("" when the tag is absent). When the tag
    is absent it is added at the end of the OS block. Returns (new_xml, where) or (None, why).
    """
    from xml.sax.saxutils import escape, unescape
    rx = re.compile(rf"(<{tag}(?:\s[^>]*)?>)(.*?)(</{tag}>)", re.S)
    blk = re.search(rf"<{os_name}\b[^>]*>.*?</{os_name}>", text, re.S | re.I)
    osr = re.search(r"<os\b[^>]*>.*?</os>", text, re.S | re.I)
    spots = [(blk.start(), blk.end(), "os block")] if blk else []
    spots += [(0, osr.start(), "root"), (osr.end(), len(text), "root")] if osr else [(0, len(text), "root")]
    for a, b, where in spots:
        m = rx.search(text, a, b)
        if not m:
            continue
        inner = m.group(2)
        cd = CDATA_RX.match(inner)
        if cd:
            new_inner = cd.group(1) + "<![CDATA[" + fn(cd.group(2)) + "]]>" + cd.group(3)
        elif cdata:
            new_inner = "<![CDATA[" + fn(unescape(inner)) + "]]>"
        else:
            new_inner = escape(fn(unescape(inner)))
        return text[:m.start(2)] + new_inner + text[m.end(2):], where
    if not blk:
        return None, f"no <{os_name}> block to add <{tag}> to"
    close = text.lower().rfind(f"</{os_name}", blk.start(), blk.end())
    body = fn("")
    new_el = f"\n      <{tag}>" + (f"<![CDATA[{body}]]>" if cdata else escape(body)) + f"</{tag}>\n    "
    return text[:close] + new_el + text[close:], "added to os block"


def propose_fixes(report, xml_text, os_name, plan):
    """Simple, safe blockers found in a failed run -> (fixes, new_xml_text).

    Every fix is a change to the XML text (so the panel can show a diff and the admin can apply it) or a
    harness remedy (a new port block). Nothing is guessed: a fix is only proposed when the log or the
    install result names the cause. The caller re-tests with the fixed XML, which is the real proof.
    """
    fixes, text = [], xml_text
    sigs = {}
    for run in report.get("runs", []):
        for code, v in (run.get("log_signatures") or {}).items():
            sigs.setdefault(code, v)
    finds = {f["code"]: f for f in report.get("findings", [])}

    def add(fid, problem, action, change=None):
        nonlocal text
        fx = {"id": fid, "problem": problem, "action": action, "kind": "xml" if change else "harness"}
        if change:
            new, where = change(text)
            if new is None:
                fx["kind"], fx["not_applied"] = "suggestion", where
            elif new == text:
                return
            else:
                fx["where"] = where
                text = new
        fixes.append(fx)

    exe = os.path.basename(plan.get("exe", ""))
    exe_loc = plan.get("exe_location", "")
    # 1. the executable is not where the XML says it is, and exactly one file has that name
    ev = (finds.get("MISSING_EXE") or {}).get("evidence") or {}
    exact = [c for c in ev.get("candidates", []) if os.path.basename(c).lower() == exe.lower()]
    if len(exact) == 1:
        folder = os.path.dirname(exact[0]).replace("\\", "/")
        base = os.path.basename(exact[0])

        def fix_exe(t):
            t2, w = xml_edit_tag(t, os_name, "exe", lambda _: base)
            return xml_edit_tag(t2, os_name, "exe_location", lambda _: folder) if t2 else (t2, w)
        add("exe_path", f"{plan.get('exe')} was not found under {exe_loc or '.'}/",
            f"set <exe> to {base} and <exe_location> to '{folder}' (the only file with that name)", fix_exe)
    # 2. Minecraft-style EULA
    if "EULA" in sigs and "eula=true" not in (plan.get("post_install") or ""):
        add("eula", "the server stops until eula.txt says eula=true",
            "add `echo \"eula=true\" > eula.txt` to <post_install>",
            lambda t: xml_edit_tag(t, os_name, "post_install", lambda old: old.rstrip("\n") + '\necho "eula=true" > eula.txt\n', cdata=True))
    # 3. the executable is not executable
    perm = (sigs.get("PERMISSION") or {}).get("lines", [])
    if exe and any(exe in ln for ln in perm) and f'chmod +x "{exe}"' not in (plan.get("pre_start") or ""):
        add("chmod_exe", f"Permission denied running {exe}", f"add `chmod +x \"{exe}\"` to <pre_start>",
            lambda t: xml_edit_tag(t, os_name, "pre_start", lambda old: old.rstrip("\n") + f'\nchmod +x "{exe}"\n', cdata=True))
    # 4. the XML does not name the game's log: name the one .log file the game wrote
    lf = finds.get("LOG_NOT_DECLARED") or finds.get("LOG_DECLARED_MISSING")
    if lf:
        cands = (lf.get("evidence") or {}).get("candidates", [])
        logs = [c for c in cands if c.lower().endswith(".log")]
        if len(logs) == 1:
            pick = logs[0]
            add("console_log", lf["message"], f"set <console_log> to {pick} (the only .log file the game wrote)",
                lambda t: xml_edit_tag(t, os_name, "console_log", lambda _: pick))
        else:
            why = "more than one file could be the log" if cands else "the game wrote no log file"
            add("console_log", lf["message"], "name the game's log in <console_log>; candidates: " + (", ".join(cands[:8]) or "none found"),
                lambda t: (None, why))
    # 5. a port clash: take another block (the allocator moves on by itself)
    if "PORT_IN_USE" in sigs:
        add("reroll_port", "the game could not bind its port", "re-test on a different port block from the assigned range")
    return fixes, text


def _xml_ok(text):
    try:
        ET.fromstring(text)
        return True
    except ET.ParseError:
        return False


def test_game_autofix(xml_path, args, progress, work, report_root, port_state, sysinfo, fakehome, idx, total):
    """test_game, and when it fails on a simple blocker: fix the XML copy, archive the failed attempt, test again."""
    import difflib
    rep = test_game(xml_path, args, progress, work, report_root, port_state, sysinfo, fakehome, idx, total)
    verdict = str(rep.get("verdict", ""))
    if not args.autofix or args.dry_run or not verdict.startswith("FAIL") or verdict == "FAIL_INTERNAL":
        return rep
    stem = Path(xml_path).stem
    outdir = Path(report_root) / stem
    stash = Path(report_root) / "_attempts" / stem
    shutil.rmtree(stash, ignore_errors=True)
    original = Path(xml_path).read_text(encoding="utf-8", errors="replace")
    current, applied, attempts = original, [], []
    for rnd in range(1, max(0, args.autofix_rounds) + 1):
        try:
            plan = load_plan(xml_path if current is original else Path(work) / "fixed" / f"{stem}.xml", args.os, args.mod)
        except Exception:
            break
        fixes, new_text = propose_fixes(rep, current, args.os, plan)
        seen = {f["id"] for f in applied}
        fixes = [f for f in fixes if f["id"] not in seen]
        if not fixes or not _xml_ok(new_text):
            break
        attempts.append({"round": rnd, "verdict": str(rep.get("verdict")), "stop_reason": rep.get("stop_reason", ""),
                         "fixes_tried": [f["id"] for f in fixes], "dir": f"attempts/attempt{rnd}"})
        (stash).mkdir(parents=True, exist_ok=True)
        shutil.move(str(outdir), str(stash / f"attempt{rnd}"))
        fixed = Path(work) / "fixed" / f"{stem}.xml"
        fixed.parent.mkdir(parents=True, exist_ok=True)
        fixed.write_text(new_text, encoding="utf-8")
        progress.update(note=f"autofix round {rnd}: " + ", ".join(f["id"] for f in fixes))
        applied += fixes
        current = new_text
        rep = test_game(fixed, args, progress, work, report_root, port_state, sysinfo, fakehome, idx, total)
        if not str(rep.get("verdict", "")).startswith("FAIL"):
            break
    if not attempts:
        return rep
    outdir.mkdir(parents=True, exist_ok=True)
    if (stash).exists():
        shutil.move(str(stash), str(outdir / "attempts"))
    (outdir / "game.original.xml").write_text(original, encoding="utf-8")
    changed = current != original
    if changed:
        (outdir / "game.fixed.xml").write_text(current, encoding="utf-8")
        (outdir / "game.xml.diff").write_text("".join(difflib.unified_diff(
            original.splitlines(True), current.splitlines(True), "game.original.xml", "game.fixed.xml")))
    final_ok = not str(rep.get("verdict", "")).startswith("FAIL")
    rep["autofix"] = {"applied": applied, "attempts": attempts, "xml_changed": changed,
                      "first_verdict": attempts[0]["verdict"], "fixed": final_ok}
    if final_ok and str(rep["verdict"]).startswith("PASS") and applied:
        rep["verdict_before_label"] = rep["verdict"]
        rep["verdict"] = "PASS_AFTER_FIX"
    write_json(outdir / "report.json", rep)
    (outdir / "report.md").write_text(render_markdown(rep))
    return rep





# --------------------------------------------------------------------------- main
def main(argv=None):
    ap = argparse.ArgumentParser(description="GSE game server lifecycle tester")
    ap.add_argument("--xml-dir", help="folder with game XML files (server_configs)")
    ap.add_argument("--xml", action="append", default=[], help="a single XML file (repeatable)")
    ap.add_argument("--game", action="append", default=[], help="only these game files/keys (repeatable, comma ok)")
    ap.add_argument("--exclude", action="append", default=[], help="skip these game files/keys")
    ap.add_argument("--os", choices=["linux", "windows"], default=HOST_OS)
    ap.add_argument("--mod", default=None, help="mod key to install (default: first)")
    ap.add_argument("--work-dir", default=os.path.expanduser("~/gse-gametest/work"))
    ap.add_argument("--report-dir", default=os.path.expanduser("~/gse-gametest/reports"))
    ap.add_argument("--steamcmd", default=None, help="path to steamcmd.sh (default: download into work dir)")
    ap.add_argument("--agent-dir", default=None,
                    help="folder of the GSE agent whose installation code runs rsync installs (default: GSE_AGENT_DIR, the agent this script is in, any agent folder under the home directory)")
    ap.add_argument("--rsync-binary", default=None,
                    help="rsync program for rsync installs (default: the agent's own, /usr/bin/rsync). Tests point it at a wrapper that maps the repository to a local folder")
    ap.add_argument("--ip", default="auto")
    ap.add_argument("--port-range", default=f"{DEFAULT_PORT_RANGE[0]}-{DEFAULT_PORT_RANGE[1]}",
                    help="range the game port is assigned from, like the panel does (default 28000-28100)")
    ap.add_argument("--port-increment", type=int, default=DEFAULT_PORT_INCREMENT, help="step between candidate game ports")
    ap.add_argument("--avoid-ports", default="", help="comma list of ports that are already assigned (the panel passes its database's)")
    ap.add_argument("--assigned-port", type=int, default=None, help="use exactly this game port (the panel's assignment)")
    ap.add_argument("--players", type=int, default=16)
    ap.add_argument("--launcher", choices=["auto", "screen", "direct"], default="auto")
    ap.add_argument("--startup-timeout", type=int, default=300)
    ap.add_argument("--ready-grace", type=int, default=45, help="seconds to wait for a query answer after ports open")
    ap.add_argument("--settle", type=int, default=30, help="seconds of resource sampling once up")
    ap.add_argument("--sample-interval", type=int, default=5)
    ap.add_argument("--poll", type=int, default=3)
    ap.add_argument("--term-timeout", type=int, default=30)
    ap.add_argument("--stop-wait", type=int, default=60, help="wait between stop and the 'everything gone' check")
    ap.add_argument("--final-wait", type=int, default=10)
    ap.add_argument("--install-timeout", type=int, default=7200)
    ap.add_argument("--install-retries", type=int, default=1)
    ap.add_argument("--validate", action="store_true", help="steamcmd 'validate'")
    ap.add_argument("--min-free-gb", type=float, default=10)
    ap.add_argument("--keep", action="store_true", help="do not uninstall")
    ap.add_argument("--force", action="store_true", help="re-run games that already have a final report")
    ap.add_argument("--dry-run", action="store_true", help="parse XML and show the plan only")
    ap.add_argument("--list", action="store_true", help="list games and whether they are testable on this OS")
    ap.add_argument("--progress-file", default=None, help="JSON progress file (for the panel button)")
    ap.add_argument("--no-autofix", dest="autofix", action="store_false",
                    help="do not try to fix simple blockers (EULA, wrong exe path, exec permission, port clash) and re-test")
    ap.add_argument("--autofix-rounds", type=int, default=2, help="how many fix-and-retest rounds per game")
    ap.add_argument("--purge-work", action="store_true", help="delete the work dir (steamcmd cache included) when finished; reports stay")
    ap.add_argument("--steam-cred-file", default=None,
                    help="file with the Steam account for apps that refuse anonymous logins: line 1 user, line 2 password, "
                         "line 3 optional Steam Guard code (or set GSE_STEAM_USER/GSE_STEAM_PASS/GSE_STEAM_GUARD)")
    ap.add_argument("--delete-steam-cred-file", action="store_true", help="delete the credential file as soon as it is read (the panel does this)")
    ap.add_argument("--steam-login", choices=["auto", "anonymous", "account"], default="auto",
                    help="auto: anonymous first, the account only when Steam refuses anonymous (default)")
    ap.add_argument("--allow-root", action="store_true")
    args = ap.parse_args(argv)
    load_steam_creds(args.steam_cred_file, args.delete_steam_cred_file)

    if not IS_WIN and os.geteuid() == 0 and not args.allow_root and not (args.list or args.dry_run):
        print("Refusing to run game servers as root. Use an unprivileged user or --allow-root.", file=sys.stderr)
        return 2
    files = [Path(x) for x in args.xml]
    if args.xml_dir:
        files += sorted(Path(args.xml_dir).glob("*.xml"))
    if not files:
        print("give --xml-dir or --xml", file=sys.stderr)
        return 2
    want = {g.strip().lower() for x in args.game for g in x.split(",") if g.strip()}
    skip = {g.strip().lower() for x in args.exclude for g in x.split(",") if g.strip()}
    files = [f for f in files if (not want or f.stem.lower() in want) and f.stem.lower() not in skip]

    if args.list:
        for f in files:
            try:
                p = load_plan(f, args.os)
                source = f" rsync={p['rsync_key']}" if p["installer"] == "rsync" else ""
                state = ("NO_OS_BLOCK" if p.get("os_missing") else "NO_INSTALLER" if not p["installer"]
                         else f"ok installer={p['installer']} app={(p['mod'] or {}).get('installer_name', '') or '-'} exe={p['exe']}{source}")
            except Exception as e:
                state = f"INVALID {e}"
            print(f"{f.stem:28} {state}")
        return 0

    work = Path(args.work_dir)
    report_root = Path(args.report_dir)
    work.mkdir(parents=True, exist_ok=True)
    report_root.mkdir(parents=True, exist_ok=True)
    fakehome = work / "fakehome"
    fakehome.mkdir(exist_ok=True)
    (work / "homes").mkdir(exist_ok=True)
    progress = Progress(args.progress_file)
    progress.update(total=len(files))
    sysinfo = system_info()
    write_json(report_root / "environment.json", sysinfo)
    try:
        pr_lo, pr_hi = (int(x) for x in args.port_range.split("-", 1))
        avoid = {int(x) for x in re.split(r"[,\s]+", args.avoid_ports) if x.strip().isdigit()}
    except ValueError:
        print("--port-range must look like 28000-28100", file=sys.stderr)
        return 2
    pool = PortAllocator(pr_lo, pr_hi, args.port_increment, avoid, args.assigned_port)
    reports = []

    def on_signal(signum, frame):
        raise KeyboardInterrupt()
    signal.signal(signal.SIGTERM, on_signal)
    try:
        for idx, f in enumerate(files, 1):
            r = test_game_autofix(f, args, progress, work, report_root, pool, sysinfo, fakehome, idx, len(files))
            reports.append(r)
            progress.state["results"][f.stem] = r["verdict"]
            progress.update()
            write_summary(report_root, reports)
            print(f"### {idx}/{len(files)} {f.stem}: {r['verdict']}", flush=True)
    except KeyboardInterrupt:
        progress.update(status="aborted")
        print("aborted", file=sys.stderr)
        write_summary(report_root, reports)
        return 130
    progress.update(status="finished", phase="done")
    write_summary(report_root, reports)
    if args.purge_work and not args.keep:
        shutil.rmtree(work, ignore_errors=True)
    bad = [r for r in reports if str(r["verdict"]).startswith("FAIL")]
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
