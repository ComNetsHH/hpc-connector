#!/usr/bin/env python3
# hpc-connector: runs a project's code on the TUHH HPC cluster (SLURM)
# and copies the results back
# Copyright (C) 2026  Institute of Communication Networks (ComNets),
#                     Hamburg University of Technology (TUHH)
#           (C) 2026  Daniel Plöger
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program.  If not, see <https://www.gnu.org/licenses/>.

"""Local browser dashboard of hpc-connector (Python 3.7+, standard library only).

All cluster access goes through `hpc.sh` of the connector; this server never builds ssh commands.
It binds 127.0.0.1 only and needs the start-up token (cookie) for every request.
"""
import argparse
import hmac
import json
import os
import secrets
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import webbrowser
from http import cookies
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

HERE = os.path.dirname(os.path.abspath(__file__))
OVERVIEW_EVERY_S = 30
HISTORY_EVERY_S = 900
HISTORY_FIRST_DAYS = 90
IDLE_AFTER_S = 120
CALL_TIMEOUT_S = 60
LOGIN_TIMEOUT_S = 90
FETCH_ACTIVE_S = 30
FOREIGN_ALIVE_S = 600     # a fetch on another host counts as running while its progress is this fresh
LOG_LINES = 300
LOG_LINES_MIN, LOG_LINES_MAX = 50, 2000
LOG_MAX_BYTES = 256 * 1024
DIGITS = "0123456789"
TAG_RE = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-"
PLACEHOLDER = b"<!DOCTYPE html><title>hpc dashboard</title><p>dashboard/index.html is missing.\n"


def last_line(text):
    lines = [ln for ln in text.splitlines() if ln.strip()]
    return lines[-1].strip() if lines else ""


def parse_json_line(text):
    """The last stdout line that is a JSON object (the login profile may print before it)."""
    for ln in reversed(text.splitlines()):
        ln = ln.strip()
        if ln.startswith("{"):
            try:
                return json.loads(ln)
            except ValueError:
                return None
    return None


def is_number(text):
    return bool(text) and all(c in DIGITS for c in text)


def capped(data):
    """(text, cut) of the last LOG_MAX_BYTES of a log; a line cut at the start is dropped."""
    if len(data) <= LOG_MAX_BYTES:
        return data.decode("utf-8", "replace"), False
    data = data[-LOG_MAX_BYTES:]
    return data[data.find(b"\n") + 1:].decode("utf-8", "replace"), True


def tail_file(path, lines):
    """(text, cut) of the last lines of a file, None if it cannot be read."""
    try:
        with open(path, "rb") as fh:
            fh.seek(0, os.SEEK_END)
            fh.seek(max(0, fh.tell() - LOG_MAX_BYTES - 1))
            data = fh.read()
    except OSError:
        return None
    parts = data.split(b"\n")
    end = 1 if parts[-1] == b"" else 0
    if len(parts) - end > lines:
        data = b"\n".join(parts[-lines - end:])
    return capped(data)


def parse_progress(path):
    """Parse a fetch progress file (key=value lines); None if unreadable."""
    try:
        with open(path, encoding="utf-8") as fh:
            kv = dict(ln.rstrip("\n").split("=", 1) for ln in fh if "=" in ln)
    except OSError:
        return None

    def num(key, cast=int):
        try:
            return cast(float(kv.get(key, "")))
        except ValueError:
            return None

    total, expected, wire = num("total"), num("expected_wire"), num("wire")
    rate, started, updated, pid = num("rate_bps"), num("started"), num("updated"), num("pid")
    state = kv.get("state", "")
    eta = None
    if state == "running" and rate and rate > 0 and expected is not None and wire is not None:
        eta = max(0, int((expected - wire) / rate))
    alive = False
    host = kv.get("host", "")
    if host and host != socket.gethostname():
        # another host's process (WSL and the sandbox do not see each other's): alive while it writes
        alive = updated is not None and time.time() - updated < FOREIGN_ALIVE_S
    elif pid:
        try:
            os.kill(pid, 0)
            alive = True
        except PermissionError:
            alive = True
        except OSError:
            alive = False
    # Checksumming and deleting write no updates for minutes on a large run: the live pid suffices.
    active = bool(alive and (state in ("verifying", "deleting") or (
        state == "running" and updated is not None and time.time() - updated < FETCH_ACTIVE_S)))
    return {"total": total, "expected_wire": expected, "wire": wire,
            "compressed": kv.get("compressed") == "yes",
            "ratio": num("ratio", float), "rate_bps": rate, "eta_s": eta,
            "state": state, "active": active, "started": started, "updated": updated,
            "verified": kv.get("verified", ""), "cleaned": kv.get("cleaned", "")}


def tag_epoch(tag):
    """Submit time from a tag (<yyyymmdd-HHMMSS>_<name>, in the client's zone, HPC_TZ), or None."""
    try:
        return int(time.mktime(time.strptime(tag[:15], "%Y%m%d-%H%M%S")))
    except (ValueError, OverflowError):
        return None


def mem_usage(path):
    """(peak process memory in bytes, CPU seconds) from a run's mem.tsv, None where absent."""
    peak = cpu = None
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            for line in fh:
                f = line.rstrip("\n").split("\t")
                if len(f) > 1 and f[1].isdigit():
                    peak = max(peak or 0, int(f[1]))
                if len(f) > 5 and f[5].isdigit():
                    cpu = max(cpu or 0, int(f[5]) / 1e6)
    except OSError:
        return None, None
    return peak, cpu


def merge_history(old, new):
    """Merge job lists by jobid, entries of `new` win."""
    merged = {j["jobid"]: j for j in old if isinstance(j, dict) and "jobid" in j}
    for j in new:
        if isinstance(j, dict) and "jobid" in j:
            merged[j["jobid"]] = j
    return sorted(merged.values(), key=lambda j: (j.get("submit") or 0, str(j["jobid"])))


def dir_bytes(path):
    total = 0
    for root, _dirs, files in os.walk(path):
        for name in files:
            try:
                total += os.lstat(os.path.join(root, name)).st_size
            except OSError:
                pass
    return total


def read_json(path):
    try:
        with open(path, encoding="utf-8") as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return None


class Dashboard:
    def __init__(self, connector, projects, data_dir, demo=None):
        self.connector = connector
        self.projects = projects
        self.data_dir = data_dir
        self.demo = demo
        self.lock = threading.RLock()
        self.last_request = time.time()
        self.overview = None
        self.overview_time = None
        self.error = None
        self.connected = False
        self.history_file = os.path.join(data_dir, "history.json")
        self.usage_cache = {}
        self.history = self._load_history()
        self.history_pulled = 0.0
        self.refresh_now = threading.Event()
        self.login_lock = threading.Lock()
        self.fetch_procs = {}
        self.log_calls = set()
        self.demo_log = None
        self.size_cache = {}
        self.host = None

    # --- cluster calls, always through hpc.sh ---------------------------------------------

    def hpc_env(self):
        env = dict(os.environ)
        for k in ("SSH_ASKPASS", "SSH_ASKPASS_REQUIRE", "HPC_DASH_FIFO"):
            env.pop(k, None)
        return env

    def hpc_cmd(self, project, *args):
        return ["bash", os.path.join(self.connector, "hpc.sh"), "--project", project["root"], *args]

    def run_hpc(self, args, timeout=CALL_TIMEOUT_S, env=None, project=None, raw=False):
        """(exit code, output) of hpc.sh; raw keeps the bytes, with their carriage returns."""
        proc = subprocess.Popen(self.hpc_cmd(project or self.projects[0], *args),
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, env=env or self.hpc_env(),
                                start_new_session=True)
        code = None
        try:
            out, _ = proc.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            self.kill(proc)
            out, _ = proc.communicate()
            code, out = 124, (out or b"") + b"\ntimeout"
        out = out or b""
        return proc.returncode if code is None else code, out if raw else out.decode("utf-8", "replace")

    @staticmethod
    def kill(proc):
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except OSError:
            pass

    def pull_overview(self):
        rc, out = self.run_hpc(["overview"])
        data = parse_json_line(out) if rc == 0 else None
        with self.lock:
            if data is not None:
                self.overview, self.overview_time = data, time.time()
                self.error, self.connected = None, True
            else:
                self.error = last_line(out) or "overview failed (exit %d)" % rc
                self.connected = False

    def pull_history(self):
        with self.lock:
            seen = [j.get("submit") for j in self.history if j.get("submit")]
        since = (max(seen) - 86400) if seen else int(time.time() - HISTORY_FIRST_DAYS * 86400)
        rc, out = self.run_hpc(["overview", "--history", str(int(since))])
        data = parse_json_line(out) if rc == 0 else None
        if data is None or not isinstance(data.get("jobs"), list):
            return
        with self.lock:
            self.history = merge_history(self.history, data["jobs"])
            self._save_history()
            self.history_pulled = time.time()

    def poll_loop(self):
        next_ov = 0.0
        while True:
            self.refresh_now.wait(1)
            forced = self.refresh_now.is_set()
            self.refresh_now.clear()
            now = time.time()
            if not forced and now - self.last_request > IDLE_AFTER_S:
                continue
            if forced or now >= next_ov:
                self.pull_overview()
                next_ov = time.time() + OVERVIEW_EVERY_S
                with self.lock:
                    ok = self.connected
                if ok and (forced or time.time() - self.history_pulled > HISTORY_EVERY_S):
                    self.pull_history()

    # --- history store ---------------------------------------------------------------------

    def _load_history(self):
        data = read_json(self.history_file)
        return data.get("jobs", []) if isinstance(data, dict) else []

    def _save_history(self):
        os.makedirs(self.data_dir, exist_ok=True)
        fd, tmp = tempfile.mkstemp(dir=self.data_dir, prefix=".history.")
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump({"jobs": self.history}, fh)
        os.replace(tmp, self.history_file)

    # --- login / logout --------------------------------------------------------------------

    def login(self, password):
        if self.demo is not None:
            return {"ok": False, "message": "demo mode"}
        if not password or "\n" in password:
            return {"ok": False, "message": "no password given"}
        if not self.login_lock.acquire(blocking=False):
            return {"ok": False, "message": "login already running"}
        tmpdir = tempfile.mkdtemp(prefix="hpcdash-")
        fifo = os.path.join(tmpdir, "pw")
        try:
            os.chmod(tmpdir, 0o700)
            os.mkfifo(fifo, 0o600)
            # A private executable copy: the checkout's mode bits are unreliable on Windows drives.
            askpass = os.path.join(tmpdir, "askpass.sh")
            shutil.copyfile(os.path.join(HERE, "askpass.sh"), askpass)
            os.chmod(askpass, 0o700)
            env = self.hpc_env()
            env.update(SSH_ASKPASS=askpass,
                       SSH_ASKPASS_REQUIRE="force", HPC_DASH_FIFO=fifo)
            # Output to a file, not a pipe: the ssh master (-fN) may keep inherited descriptors
            # open, and reading a pipe to its end would then wait for the master to exit.
            outfile = open(os.path.join(tmpdir, "out"), "w+")
            proc = subprocess.Popen(self.hpc_cmd(self.projects[0], "login"),
                                    stdin=subprocess.DEVNULL, stdout=outfile,
                                    stderr=subprocess.STDOUT, env=env,
                                    start_new_session=True, universal_newlines=True)
            pw = [password.encode("utf-8") + b"\n"]
            password = None
            writer = threading.Thread(target=self._feed_fifo, args=(fifo, pw, proc), daemon=True)
            writer.start()
            timed_out = False
            try:
                proc.wait(timeout=LOGIN_TIMEOUT_S)
            except subprocess.TimeoutExpired:
                self.kill(proc)
                proc.wait()
                timed_out = True
            outfile.seek(0)
            out = outfile.read() + ("\nlogin timed out" if timed_out else "")
            outfile.close()
            writer.join(5)
            pw[0] = b""
            ok = proc.returncode == 0
            msg = last_line(out) or ("ok" if ok else "login failed")
        finally:
            shutil.rmtree(tmpdir, ignore_errors=True)
            self.login_lock.release()
        self.refresh_now.set()   # the page shows the outcome at once, also a failed login
        return {"ok": ok, "message": msg}

    @staticmethod
    def _feed_fifo(fifo, pw, proc):
        """Write the password once into the FIFO as soon as a reader (askpass.sh) has it open."""
        deadline = time.time() + LOGIN_TIMEOUT_S
        while proc.poll() is None and time.time() < deadline:
            try:
                fd = os.open(fifo, os.O_WRONLY | os.O_NONBLOCK)
            except OSError:
                time.sleep(0.05)
                continue
            try:
                os.write(fd, pw[0])
            finally:
                os.close(fd)
            break
        pw[0] = b""

    def logout(self):
        if self.demo is not None:
            return {"ok": False, "message": "demo mode"}
        rc, out = self.run_hpc(["logout"])
        with self.lock:
            self.connected = False
            self.overview = None
        return {"ok": rc == 0, "message": last_line(out)}

    # --- fetch -----------------------------------------------------------------------------

    def find_project(self, name):
        for p in self.projects:
            if p["name"] == name:
                return p
        return None

    @staticmethod
    def valid_tag(tag):
        return bool(tag) and not tag.startswith(".") and all(c in TAG_RE for c in tag)

    def local_run(self, name, tag):
        """(project, local run folder, None) of a request, or (None, None, (status, reply))."""
        proj = self.find_project(name)
        if proj is None or not self.valid_tag(tag):
            return None, None, (400, {"ok": False, "message": "unknown project or invalid tag"})
        local_dir = os.path.join(proj["root"], "hpc_results", tag)
        if not os.path.isdir(local_dir):
            return None, None, (404, {"ok": False, "message": "no such local run"})
        return proj, local_dir, None

    def start_fetch(self, name, tag, exclude_large):
        if self.demo is not None:
            return 400, {"ok": False, "message": "demo mode"}
        proj, local_dir, refused = self.local_run(name, tag)
        if refused:
            return refused
        key = (name, tag)
        with self.lock:
            old = self.fetch_procs.get(key)
            prog = parse_progress(os.path.join(local_dir, ".fetch_progress"))
            if (old is not None and old.poll() is None) or (prog and prog["active"]):
                return 409, {"ok": False, "message": "fetch already running"}
            args = ["fetch", tag] + (["--exclude-large"] if exclude_large else [])
            log = open(os.path.join(local_dir, ".fetch.log"), "wb")
            try:
                proc = subprocess.Popen(self.hpc_cmd(proj, *args), stdin=subprocess.DEVNULL,
                                        stdout=log, stderr=subprocess.STDOUT, env=self.hpc_env(),
                                        start_new_session=True)
            finally:
                log.close()
            self.fetch_procs[key] = proc
        threading.Thread(target=proc.wait, daemon=True).start()
        return 200, {"ok": True, "message": "fetch started"}

    # --- logs and cancel -------------------------------------------------------------------

    @staticmethod
    def local_log(local_dir, task, lines):
        """End of a finished run's log from its fetched files, None if it is not there."""
        def first_line(name):
            try:
                with open(os.path.join(local_dir, name), encoding="utf-8", errors="replace") as fh:
                    return fh.readline().strip()
            except OSError:
                return None

        if first_line("STATUS") is None:
            return None
        jobid = first_line("jobid")
        if jobid is None:
            name = "run.log"
        elif not is_number(jobid):
            return None
        elif os.path.isfile(os.path.join(local_dir, "finalize_jobid")):
            name = "slurm-%s_%s.out" % (jobid, task or "1")
        else:
            name = "slurm-%s.out" % jobid
        return tail_file(os.path.join(local_dir, name), lines)

    def run_log(self, name, tag, task, prepare, lines):
        if task and not is_number(task):
            return 400, {"ok": False, "message": "invalid task"}
        lines = lines or str(LOG_LINES)
        if not (is_number(lines) and LOG_LINES_MIN <= int(lines) <= LOG_LINES_MAX):
            return 400, {"ok": False, "message": "lines must be %d to %d" % (LOG_LINES_MIN, LOG_LINES_MAX)}
        if self.demo is not None:
            res = tail_file(self.demo_log, int(lines)) if self.demo_log and self.valid_tag(tag) else None
            if res is None:
                return 404, {"ok": False, "message": "no demo log"}
            return 200, {"ok": True, "text": res[0], "truncated": res[1], "source": "demo"}
        proj, local_dir, refused = self.local_run(name, tag)
        if refused:
            return refused
        res = None if prepare else self.local_log(local_dir, task, int(lines))
        if res is not None:
            return 200, {"ok": True, "text": res[0], "truncated": res[1], "source": "local"}
        key = (name, tag, task)
        with self.lock:
            if key in self.log_calls:
                return 409, {"ok": False, "message": "log request already running"}
            self.log_calls.add(key)
        try:
            args = ["log", tag, "--lines", lines]
            args += ["--task", task] if task else []
            args += ["--prepare"] if prepare else []
            rc, out = self.run_hpc(args, project=proj, raw=True)
        finally:
            with self.lock:
                self.log_calls.discard(key)
        if rc != 0:
            return 200, {"ok": False, "message": last_line(out.decode("utf-8", "replace")) or "log failed (exit %d)" % rc}
        text, cut = capped(out)
        return 200, {"ok": True, "text": text, "truncated": cut, "source": "cluster"}

    def cancel(self, name, tag, task, confirm):
        if self.demo is not None:
            return 400, {"ok": False, "message": "demo mode"}
        proj, _local_dir, refused = self.local_run(name, tag)
        if refused:
            return refused
        if task is not None:
            # a number or a string of digits; bool is an int in Python
            task = str(task) if type(task) in (int, str) else ""
            if not is_number(task):
                return 400, {"ok": False, "message": "invalid task"}
        if confirm != tag:
            return 400, {"ok": False, "message": "confirmation does not match the tag"}
        rc, out = self.run_hpc(["cancel", tag] + (["--task", task] if task is not None else []), project=proj)
        self.refresh_now.set()
        return 200, {"ok": rc == 0, "message": last_line(out) or "cancel failed (exit %d)" % rc}

    # --- local runs ------------------------------------------------------------------------

    def local_state(self):
        runs, fetches = [], []
        for proj in self.projects:
            base = os.path.join(proj["root"], "hpc_results")
            try:
                tags = sorted(os.listdir(base))
            except OSError:
                continue
            for tag in tags:
                d = os.path.join(base, tag)
                sub = read_json(os.path.join(d, "submit.json"))
                if not os.path.isdir(d) or not isinstance(sub, dict):
                    continue
                if self.host is None and ":" in str(sub.get("remote", "")) and "@" in sub["remote"]:
                    self.host = sub["remote"].split(":", 1)[0].split("@", 1)[1]
                status = None
                try:
                    with open(os.path.join(d, "STATUS"), encoding="utf-8") as fh:
                        status = fh.readline().strip()
                except OSError:
                    pass
                prog = parse_progress(os.path.join(d, ".fetch_progress"))
                if prog is not None:
                    fetches.append(dict(prog, project=proj["name"], tag=tag))
                try:
                    mtime = os.stat(d).st_mtime
                except OSError:
                    mtime = 0
                try:
                    finished = int(os.stat(os.path.join(d, "STATUS")).st_mtime)
                except OSError:
                    finished = None
                fetched_at = int(prog["updated"]) if prog and prog["state"] == "done" and prog["updated"] else None
                cached = self.size_cache.get((proj["name"], tag))
                if cached is None or cached[0] != mtime or (prog and prog["active"]):
                    cached = (mtime, dir_bytes(d))
                    self.size_cache[(proj["name"], tag)] = cached
                runs.append({"project": proj["name"], "tag": tag,
                             "kind": "array" if sub.get("array") else sub.get("kind"),
                             "status": status, "target": sub.get("target"),
                             "adapter": sub.get("adapter"), "submitted": tag_epoch(tag),
                             "finished": finished, "fetched_at": fetched_at,
                             "prepare": os.path.isfile(os.path.join(d, "prepare_jobid")),
                             "bytes": cached[1], "fetched": status is not None and (prog is None or prog["state"] == "done")})
        return runs, fetches

    # --- API payloads ----------------------------------------------------------------------

    def state(self):
        if self.demo is not None:
            return self.demo.get("state", {})
        runs, fetches = self.local_state()
        with self.lock:
            ov, ts = self.overview, self.overview_time
            return {"connected": self.connected,
                    "user": ov.get("user") if ov else None,
                    "host": self.host,
                    "projects": [{"name": p["name"], "root": p["root"]} for p in self.projects],
                    "overview": ov,
                    "overview_age_s": int(time.time() - ts) if ts else None,
                    "error": self.error,
                    "fetches": fetches, "local_runs": runs}

    def history_jobs(self, days):
        if self.demo is not None:
            h = self.demo.get("history", {})
            jobs = h.get("jobs", []) if isinstance(h, dict) else h
        else:
            with self.lock:
                jobs = list(self.history)
        if days:
            cut = time.time() - days * 86400
            jobs = [j for j in jobs
                    if (j.get("submit") or j.get("start") or j.get("end") or cut) >= cut]
        if self.demo is None:
            jobs = [self.with_local_usage(j) for j in jobs]
        return {"jobs": jobs}

    def with_local_usage(self, job):
        """sacct on the TUHH cluster stores no job steps, so MaxRSS and TotalCPU are empty there;
        a fetched run's mem.tsv (out/mem.tsv, or out/task-<n>/mem.tsv of an array task) has both."""
        if job.get("max_rss_bytes") and job.get("total_cpu_s"):
            return job
        proj = self.find_project(job.get("project") or "")
        tag = job.get("tag") or ""
        if proj is None or not tag or tag.startswith(".") or "/" in tag:
            return job
        jid = str(job.get("jobid", ""))
        sub = os.path.join("task-" + jid.split("_", 1)[1]) if "_" in jid else ""
        path = os.path.join(proj["root"], "hpc_results", tag, "out", sub, "mem.tsv")
        try:
            key = (path, os.stat(path).st_mtime)
        except OSError:
            return job
        if key not in self.usage_cache:
            self.usage_cache[key] = mem_usage(path)
        peak, cpu = self.usage_cache[key]
        job = dict(job)
        if not job.get("max_rss_bytes") and peak:
            job["max_rss_bytes"] = peak
            job["usage_source"] = "mem.tsv"
        if not job.get("total_cpu_s") and cpu:
            job["total_cpu_s"] = cpu
            job["usage_source"] = "mem.tsv"
        return job


class Handler(BaseHTTPRequestHandler):
    server_version = "hpcdash"
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    # helpers
    def reply(self, code, body, ctype="application/json", extra=()):
        if not isinstance(body, bytes):
            body = json.dumps(body).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        for k, v in extra:
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def host_ok(self):
        port = self.server.server_address[1]
        return self.headers.get("Host", "") in ("127.0.0.1:%d" % port, "localhost:%d" % port)

    def cookie_ok(self):
        jar = cookies.SimpleCookie()
        try:
            jar.load(self.headers.get("Cookie", ""))
        except cookies.CookieError:
            return False
        morsel = jar.get("hpcdash")
        return morsel is not None and hmac.compare_digest(
            morsel.value.encode("utf-8", "replace"), self.server.token.encode())

    def deny(self, code=403):
        self.reply(code, b"forbidden\n", "text/plain")

    def gate(self, post):
        """True if the request may proceed; otherwise the rejection has been sent."""
        if not self.host_ok():
            self.deny()
            return False
        if not self.cookie_ok():
            self.deny()
            return False
        if post and self.headers.get("X-HPC-Dash") != "1":
            self.deny()
            return False
        self.server.dash.last_request = time.time()
        return True

    # routes
    def do_GET(self):
        url = urlparse(self.path)
        dash = self.server.dash
        if url.path == "/" and "token" in parse_qs(url.query):
            if not self.host_ok():
                return self.deny()
            tok = parse_qs(url.query)["token"][0]
            if not hmac.compare_digest(tok.encode("utf-8", "replace"), self.server.token.encode()):
                return self.deny()
            return self.reply(302, b"", "text/plain", [
                ("Set-Cookie", "hpcdash=%s; HttpOnly; SameSite=Strict; Path=/" % self.server.token),
                ("Location", "/")])
        if not self.gate(False):
            return None
        if url.path == "/":
            try:
                with open(os.path.join(HERE, "index.html"), "rb") as fh:
                    body = fh.read()
            except OSError:
                body = PLACEHOLDER
            return self.reply(200, body, "text/html; charset=utf-8")
        if url.path == "/api/state":
            return self.reply(200, dash.state())
        if url.path == "/api/history":
            try:
                days = int(parse_qs(url.query).get("days", ["0"])[0])
            except ValueError:
                days = 0
            return self.reply(200, dash.history_jobs(days))
        if url.path == "/api/log":
            q = {k: v[0] for k, v in parse_qs(url.query).items()}
            code, res = dash.run_log(q.get("project", ""), q.get("tag", ""), q.get("task", ""),
                                     q.get("prepare", "") not in ("", "0"), q.get("lines", ""))
            return self.reply(code, res)
        if url.path == "/fixture" and dash.demo is not None:
            return self.reply(200, dash.demo)
        return self.reply(404, b"not found\n", "text/plain")

    def do_POST(self):
        if not self.gate(True):
            return None
        dash = self.server.dash
        try:
            n = int(self.headers.get("Content-Length", "0"))
            if not 0 <= n <= 65536:
                raise ValueError
            raw = self.rfile.read(n)
            body = json.loads(raw) if raw else {}
            if not isinstance(body, dict):
                raise ValueError
        except ValueError:
            return self.reply(400, {"ok": False, "message": "bad request body"})
        path = urlparse(self.path).path
        if path == "/api/login":
            pw = body.get("password")
            body = None
            return self.reply(200, dash.login(pw if isinstance(pw, str) else ""))
        if path == "/api/logout":
            return self.reply(200, dash.logout())
        if path == "/api/fetch":
            code, res = dash.start_fetch(str(body.get("project", "")), str(body.get("tag", "")),
                                         bool(body.get("exclude_large")))
            return self.reply(code, res)
        if path == "/api/cancel":
            code, res = dash.cancel(str(body.get("project", "")), str(body.get("tag", "")),
                                    body.get("task"), body.get("confirm"))
            return self.reply(code, res)
        if path == "/api/refresh":
            if dash.demo is None:
                dash.refresh_now.set()
            return self.reply(200, {"ok": True})
        return self.reply(404, {"ok": False, "message": "not found"})


def make_server(dash, port):
    srv = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    srv.daemon_threads = True
    srv.dash = dash
    srv.token = secrets.token_urlsafe(24)
    return srv


def main(argv=None):
    ap = argparse.ArgumentParser(description="hpc-connector local dashboard")
    ap.add_argument("--connector", required=True)
    ap.add_argument("--project", action="append", default=[])
    ap.add_argument("--port", type=int, default=8765)
    ap.add_argument("--no-open", action="store_true")
    ap.add_argument("--demo", metavar="FILE")
    ap.add_argument("--data-dir", default=os.path.join(HERE, "data"))
    args = ap.parse_args(argv)
    if not args.project:
        ap.error("at least one --project is required")
    projects, seen = [], set()
    for root in args.project:
        root = os.path.realpath(root)
        if root not in seen:
            seen.add(root)
            projects.append({"name": os.path.basename(root), "root": root})
    demo = None
    if args.demo:
        with open(args.demo, encoding="utf-8") as fh:
            demo = json.load(fh)
    dash = Dashboard(os.path.realpath(args.connector), projects, args.data_dir, demo)
    if demo is not None and demo.get("log"):   # path relative to the demo file
        dash.demo_log = os.path.join(os.path.dirname(os.path.abspath(args.demo)), demo["log"])
    srv = make_server(dash, args.port)
    port = srv.server_address[1]
    url = "http://127.0.0.1:%d/?token=%s" % (port, srv.token)
    print(url, flush=True)
    if demo is None:
        threading.Thread(target=dash.poll_loop, daemon=True).start()
    if not args.no_open:
        try:
            webbrowser.open(url)
        except Exception:
            pass
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
