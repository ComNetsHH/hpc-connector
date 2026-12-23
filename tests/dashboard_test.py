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

"""Tests of dashboard/server.py and dashboard/askpass.sh. No cluster, no ssh: the connector is a stub
hpc.sh in a temp dir. Run: python3 tests/dashboard_test.py (tests/run.sh does)."""
import http.client
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from urllib.parse import urlencode

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "dashboard"))
import server  # noqa: E402

ASKPASS = os.path.join(ROOT, "dashboard", "askpass.sh")
TEST_PASSWORD = "dummy-test-password-123"

STUB = r'''#!/usr/bin/env bash
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$2; cmd=$3; shift 3
echo "$cmd $* ARGV:$*" >> "$here/calls.log"
case $cmd in
    overview)
        [[ -f $here/up ]] || { echo "[hpc] error: no SSH connection. Run: hpc/hpc.sh login"; exit 1; }
        if [[ ${1:-} == --history ]]; then cat "$here/history.json"; else cat "$here/overview.json"; fi ;;
    login)
        { env; echo "$*"; } > "$here/login_env.txt"
        pw=$("$SSH_ASKPASS" 'abc@host password: ') || { echo "[hpc] error: Permission denied"; exit 1; }
        [[ $pw == "$(cat "$here/expected")" ]] || { echo "[hpc] error: Permission denied (publickey,password)"; exit 1; }
        touch "$here/up"; echo "[hpc] master open" ;;
    logout) rm -f "$here/up"; echo "[hpc] master closed" ;;
    fetch)
        d=$root/hpc_results/$1
        printf 'pid=%s\nstarted=%s\nupdated=%s\ntotal=1000\nexpected_wire=400\nwire=100\ncompressed=yes\nratio=0.4\nrate_bps=50\nstate=running\n' \
            "$$" "$(date +%s)" "$(date +%s)" > "$d/.fetch_progress"
        sleep 3 ;;
    log)
        [[ -f $here/logfail ]] && { echo "[hpc] error: no open SSH master. Run 'hpc/hpc.sh login' first"; exit 1; }
        [[ -f $here/logslow ]] && sleep 3
        printf 'step 1\rstep 2\n<b>bold</b>\n' ;;
    cancel) echo "[hpc] canceled $*" ;;
esac
'''


def slurp(path):
    with open(path) as fh:
        return fh.read()


class Client:
    def __init__(self, port):
        self.port = port

    def req(self, method, path, headers=None, body=None, host=None):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=20)
        h = {"Host": host or "127.0.0.1:%d" % self.port}
        h.update(headers or {})
        data = json.dumps(body).encode() if body is not None else None
        conn.request(method, path, body=data, headers=h)
        r = conn.getresponse()
        raw = r.read()
        out = (r.status, dict(r.getheaders()), raw)
        conn.close()
        return out


def start_server(connector, project, data_dir, extra=()):
    proc = subprocess.Popen([sys.executable, os.path.join(ROOT, "dashboard", "server.py"),
                             "--connector", connector, "--project", project, "--port", "0",
                             "--no-open", "--data-dir", data_dir, *extra],
                            stdout=subprocess.PIPE, universal_newlines=True)
    line = proc.stdout.readline().strip()
    port = int(line.split("://127.0.0.1:")[1].split("/")[0])
    token = line.split("token=")[1]
    return proc, port, token


class ServerTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp(prefix="dashtest-")
        cls.conn = os.path.join(cls.tmp, "connector")
        os.makedirs(cls.conn)
        with open(os.path.join(cls.conn, "hpc.sh"), "w") as fh:
            fh.write(STUB)
        with open(os.path.join(cls.conn, "expected"), "w") as fh:
            fh.write(TEST_PASSWORD)
        cls.write("overview.json", json.dumps({"time": 1, "user": "abc1234", "runs": [], "nodes": []}))
        cls.set_history([{"jobid": "1", "state": "COMPLETED", "submit": 1000000}])
        cls.proj = os.path.join(cls.tmp, "proj")
        cls.tag = "20260101-000000_x"
        d = os.path.join(cls.proj, "hpc_results", cls.tag)
        os.makedirs(d)
        with open(os.path.join(d, "submit.json"), "w") as fh:
            json.dump({"tag": cls.tag, "kind": "batch", "adapter": "ns3", "target": "t",
                       "remote": "abc1234@hpc.example:/work/x", "submitted": "2026-01-01T00:00:00"}, fh)
        cls.data = os.path.join(cls.tmp, "data")
        cls.proc, cls.port, cls.token = start_server(cls.conn, cls.proj, cls.data)
        cls.c = Client(cls.port)
        cls.cookie = {"Cookie": "hpcdash=" + cls.token}
        cls.post = dict(cls.cookie, **{"X-HPC-Dash": "1"})

    @classmethod
    def tearDownClass(cls):
        cls.proc.terminate()
        cls.proc.wait()
        cls.proc.stdout.close()
        shutil.rmtree(cls.tmp, ignore_errors=True)

    @classmethod
    def write(cls, name, text):
        with open(os.path.join(cls.conn, name), "w") as fh:
            fh.write(text)

    @classmethod
    def set_history(cls, jobs):
        cls.write("history.json", json.dumps({"time": 2, "jobs": jobs}))

    def state(self):
        status, _, raw = self.c.req("GET", "/api/state", self.cookie)
        self.assertEqual(status, 200)
        return json.loads(raw)

    def wait_for(self, pred, what, timeout=15):
        end = time.time() + timeout
        while time.time() < end:
            if pred():
                return
            time.sleep(0.2)
        self.fail("timeout waiting for " + what)

    def test_token_required(self):
        self.assertEqual(self.c.req("GET", "/api/state")[0], 403)
        self.assertEqual(self.c.req("GET", "/api/state", {"Cookie": "hpcdash=wrong"})[0], 403)
        self.assertEqual(self.c.req("GET", "/?token=wrong")[0], 403)
        status, hdr, _ = self.c.req("GET", "/?token=" + self.token)
        self.assertEqual(status, 302)
        self.assertEqual(hdr["Location"], "/")
        self.assertIn("hpcdash=" + self.token, hdr["Set-Cookie"])
        self.assertIn("HttpOnly", hdr["Set-Cookie"])
        self.assertIn("SameSite=Strict", hdr["Set-Cookie"])
        self.assertEqual(self.c.req("GET", "/", self.cookie)[0], 200)

    def test_host_check(self):
        self.assertEqual(self.c.req("GET", "/api/state", self.cookie,
                                    host="evil.example:%d" % self.port)[0], 403)
        self.assertEqual(self.c.req("GET", "/?token=" + self.token,
                                    host="evil.example:%d" % self.port)[0], 403)
        self.assertEqual(self.c.req("GET", "/api/state", self.cookie,
                                    host="localhost:%d" % self.port)[0], 200)

    def test_csrf_header(self):
        self.assertEqual(self.c.req("POST", "/api/refresh", self.cookie, {})[0], 403)
        self.assertEqual(self.c.req("POST", "/api/refresh", {"X-HPC-Dash": "1"}, {})[0], 403)
        self.assertEqual(self.c.req("POST", "/api/refresh", self.post, {})[0], 200)

    def test_dot_tag_refused(self):
        name = self.state()["projects"][0]["name"]
        status, _, _ = self.c.req("POST", "/api/fetch", self.post, {"project": name, "tag": ".."})
        self.assertEqual(status, 400)

    def test_non_ascii_cookie_refused(self):
        self.assertEqual(self.c.req("GET", "/api/state", {"Cookie": "hpcdash=\u00e4\u00f6"}, None)[0], 403)

    def test_state_keys(self):
        self.assertEqual(sorted(self.state()), sorted(
            ["connected", "user", "host", "projects", "overview", "overview_age_s", "error",
             "fetches", "local_runs"]))

    def test_login_fifo_and_logout(self):
        status, _, raw = self.c.req("POST", "/api/login", self.post, {"password": "wrong-dummy"})
        res = json.loads(raw)
        self.assertFalse(res["ok"])
        self.assertNotIn("wrong-dummy", raw.decode())
        self.wait_for(lambda: self.state()["error"] is not None, "disconnected state")
        self.assertFalse(self.state()["connected"])
        status, _, raw = self.c.req("POST", "/api/login", self.post, {"password": TEST_PASSWORD})
        res = json.loads(raw)
        self.assertTrue(res["ok"], res)
        self.assertNotIn(TEST_PASSWORD, raw.decode())
        self.wait_for(lambda: self.state()["connected"], "connected state")
        self.assertEqual(self.state()["user"], "abc1234")
        rec = slurp(os.path.join(self.conn, "login_env.txt"))
        self.assertNotIn(TEST_PASSWORD, rec)
        self.assertNotIn(TEST_PASSWORD, slurp(os.path.join(self.conn, "calls.log")))
        self.assertFalse([n for n in os.listdir(tempfile.gettempdir()) if n.startswith("hpcdash-")])
        res = json.loads(self.c.req("POST", "/api/logout", self.post, {})[2])
        self.assertTrue(res["ok"])
        self.assertFalse(self.state()["connected"])

    def test_fetch_progress_via_api(self):
        status, _, raw = self.c.req("POST", "/api/fetch", self.post,
                                    {"project": "proj", "tag": self.tag, "exclude_large": True})
        self.assertEqual(status, 200, raw)
        self.wait_for(lambda: self.state()["fetches"], "fetch progress")
        f = self.state()["fetches"][0]
        self.assertEqual((f["project"], f["tag"]), ("proj", self.tag))
        self.assertEqual((f["total"], f["expected_wire"], f["wire"]), (1000, 400, 100))
        self.assertTrue(f["compressed"])
        self.assertEqual(f["eta_s"], 6)
        self.assertEqual(self.state()["local_runs"][0]["kind"], "batch")
        self.assertEqual(self.state()["host"], "hpc.example")
        self.assertIn("--exclude-large", slurp(os.path.join(self.conn, "calls.log")))
        self.assertEqual(self.c.req("POST", "/api/fetch", self.post,
                                    {"project": "proj", "tag": "../x"})[0], 400)

    def local_run(self, tag, **files):
        d = os.path.join(self.proj, "hpc_results", tag)
        os.makedirs(d, exist_ok=True)
        for name, text in files.items():
            with open(os.path.join(d, name.replace("__", ".")), "w", newline="") as fh:
                fh.write(text)

    def get_log(self, **query):
        query.setdefault("project", "proj")
        status, _, raw = self.c.req("GET", "/api/log?" + urlencode(query), self.cookie)
        return status, json.loads(raw)

    def calls(self, cmd=None):
        """The stub's recorded calls, all of them or those of one command."""
        try:
            lines = slurp(os.path.join(self.conn, "calls.log")).splitlines()
        except OSError:
            lines = []
        return "\n".join(lines) if cmd is None else [ln for ln in lines if ln.startswith(cmd + " ")]

    def test_log_gate_and_validation(self):
        self.local_run("20260102-000000_run")
        tag, before = "20260102-000000_run", len(self.calls("log"))
        self.assertEqual(self.c.req("GET", "/api/log?project=proj&tag=" + tag)[0], 403)
        for query, code in (({"tag": tag, "project": "other"}, 400), ({"tag": ".."}, 400),
                            ({"tag": "a/b"}, 400), ({"tag": "20260102-000000_none"}, 404),
                            ({"tag": tag, "task": "1;ls"}, 400), ({"tag": tag, "task": "-1"}, 400),
                            ({"tag": tag, "lines": "49"}, 400), ({"tag": tag, "lines": "2001"}, 400),
                            ({"tag": tag, "lines": "x"}, 400)):
            status, res = self.get_log(**query)
            self.assertEqual((status, res["ok"]), (code, False), query)
        self.assertEqual(len(self.calls("log")), before)

    def test_log_of_a_finished_run_from_the_local_copy(self):
        text = "".join("line %d\n" % i for i in range(400))
        self.local_run("20260102-000001_done", STATUS="COMPLETED 0\n", jobid="55\n", slurm__none="",
                       **{"slurm-55__out": text})
        status, res = self.get_log(tag="20260102-000001_done", lines="50")
        self.assertEqual((status, res["ok"], res["source"], res["truncated"]), (200, True, "local", False))
        self.assertEqual(res["text"], "".join("line %d\n" % i for i in range(350, 400)))
        self.local_run("20260102-000002_arr", STATUS="COMPLETED 0\n", jobid="56\n", finalize_jobid="57\n",
                       **{"slurm-56_1__out": "task one\n", "slurm-56_3__out": "task three\r!\n"})
        self.assertEqual(self.get_log(tag="20260102-000002_arr")[1]["text"], "task one\n")
        self.assertEqual(self.get_log(tag="20260102-000002_arr", task="3")[1]["text"], "task three\r!\n")
        self.local_run("20260102-000003_big", STATUS="COMPLETED 0\n", run__log=("x" * 999 + "\n") * 600)
        res = self.get_log(tag="20260102-000003_big", lines="2000")[1]
        self.assertTrue(res["truncated"])
        self.assertLessEqual(len(res["text"]), 256 * 1024)
        self.assertTrue(res["text"].startswith("x" * 999))

    def test_log_through_hpc_sh(self):
        self.local_run("20260102-000004_live", jobid="58\n", prepare_jobid="59\n",
                       submit__json='{"kind": "batch"}')
        tag = "20260102-000004_live"
        status, res = self.get_log(tag=tag)
        self.assertEqual((status, res["source"], res["text"]), (200, "cluster", "step 1\rstep 2\n<b>bold</b>\n"))
        self.assertIn("log %s --lines 300 ARGV" % tag, self.calls())
        self.get_log(tag=tag, task="7", lines="100")
        self.assertIn("log %s --lines 100 --task 7 ARGV" % tag, self.calls())
        self.get_log(tag=tag, prepare="1")
        self.assertIn("log %s --lines 300 --prepare ARGV" % tag, self.calls())
        # finished, but the log was not fetched: asked from the cluster
        self.local_run("20260102-000005_nolog", STATUS="FAILED 1\n", jobid="60\n")
        self.assertEqual(self.get_log(tag="20260102-000005_nolog")[1]["source"], "cluster")
        self.assertTrue([r for r in self.state()["local_runs"] if r["tag"] == tag][0]["prepare"])

    def test_log_not_connected(self):
        self.local_run("20260102-000006_off", jobid="61\n")
        logins = len(self.calls("login"))
        self.write("logfail", "")
        try:
            status, res = self.get_log(tag="20260102-000006_off")
        finally:
            os.remove(os.path.join(self.conn, "logfail"))
        self.assertEqual((status, res["ok"]), (200, False))
        self.assertIn("no open SSH master", res["message"])
        self.assertEqual(len(self.calls("login")), logins)

    def test_log_one_call_at_a_time(self):
        self.local_run("20260102-000007_slow", jobid="62\n")
        self.write("logslow", "")
        results = []
        try:
            first = threading.Thread(target=lambda: results.append(self.get_log(tag="20260102-000007_slow")[0]))
            first.start()
            self.wait_for(lambda: "log 20260102-000007_slow" in self.calls(), "the first call")
            self.assertEqual(self.get_log(tag="20260102-000007_slow")[0], 409)
            first.join()
        finally:
            os.remove(os.path.join(self.conn, "logslow"))
        self.assertEqual(results, [200])
        self.assertEqual(self.get_log(tag="20260102-000007_slow")[0], 200)

    def test_cancel(self):
        tag = "20260102-000008_cancel"
        self.local_run(tag, jobid="63\n")
        good = {"project": "proj", "tag": tag, "task": None, "confirm": tag}

        def post(**change):
            status, _, raw = self.c.req("POST", "/api/cancel", self.post, dict(good, **change))
            return status, json.loads(raw)

        self.assertEqual(self.c.req("POST", "/api/cancel", self.cookie, good)[0], 403)
        self.assertEqual(self.c.req("GET", "/api/cancel", self.cookie)[0], 404)
        for change in ({"confirm": "other"}, {"confirm": None}, {"project": "other"}, {"tag": "..", "confirm": ".."},
                       {"task": "3x"}, {"task": ""}, {"task": -1}, {"task": True}, {"task": 1.5}):
            status, res = post(**change)
            self.assertEqual((status, res["ok"]), (400, False), change)
        self.assertEqual(post(tag="20260102-000008_none", confirm="20260102-000008_none")[0], 404)
        self.assertEqual(self.calls("cancel"), [])
        self.assertEqual(post(), (200, {"ok": True, "message": "[hpc] canceled " + tag}))
        self.assertEqual(post(task=3)[1]["message"], "[hpc] canceled %s --task 3" % tag)
        self.assertEqual(len(self.calls("cancel")), 2)

    def test_history_merge_by_jobid(self):
        self.write("overview.json", json.dumps({"time": 1, "user": "abc1234", "runs": []}))
        open(os.path.join(self.conn, "up"), "w").close()
        self.set_history([{"jobid": "1", "state": "RUNNING", "submit": 1000000},
                          {"jobid": "2", "state": "COMPLETED", "submit": 1000100}])
        self.c.req("POST", "/api/refresh", self.post, {})
        self.wait_for(lambda: len(json.loads(self.c.req("GET", "/api/history", self.cookie)[2])["jobs"]) == 2,
                      "two history jobs")
        self.set_history([{"jobid": "1", "state": "COMPLETED", "submit": 1000000}])
        self.c.req("POST", "/api/refresh", self.post, {})
        self.wait_for(lambda: {j["jobid"]: j["state"] for j in json.loads(
            self.c.req("GET", "/api/history", self.cookie)[2])["jobs"]}.get("1") == "COMPLETED",
            "job 1 updated")
        jobs = json.loads(slurp(os.path.join(self.data, "history.json")))["jobs"]
        self.assertEqual(sorted(j["jobid"] for j in jobs), ["1", "2"])
        os.remove(os.path.join(self.conn, "up"))


class UnitTest(unittest.TestCase):
    def test_parse_progress(self):
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, ".fetch_progress")
            now = int(time.time())
            with open(p, "w") as fh:
                fh.write("pid=%d\nstarted=%d\nupdated=%d\ntotal=2000\nexpected_wire=1000\nwire=250\n"
                         "compressed=yes\nratio=0.5\nrate_bps=125\nstate=running\n"
                         % (os.getpid(), now - 10, now))
            r = server.parse_progress(p)
            self.assertEqual((r["total"], r["expected_wire"], r["wire"]), (2000, 1000, 250))
            self.assertEqual((r["ratio"], r["rate_bps"], r["eta_s"]), (0.5, 125, 6))
            self.assertTrue(r["active"])
            with open(p, "w") as fh:
                fh.write("pid=%d\nupdated=%d\ntotal=5\nexpected_wire=5\nwire=5\ncompressed=no\n"
                         "ratio=\nrate_bps=\nstate=done\n" % (os.getpid(), now - 100))
            r = server.parse_progress(p)
            self.assertFalse(r["active"])
            self.assertIsNone(r["ratio"])
            self.assertIsNone(r["eta_s"])
            with open(p, "w") as fh:
                fh.write("pid=%d\nupdated=%d\ntotal=5\nwire=5\nverified=yes\ncleaned=no\nstate=verifying\n"
                         % (os.getpid(), now - 600))
            r = server.parse_progress(p)
            self.assertTrue(r["active"])   # checksumming: no updates for minutes, pid alive
            self.assertEqual((r["verified"], r["cleaned"]), ("yes", "no"))
            for age, live in ((60, True), (1200, False)):   # another host: its pid means nothing here
                with open(p, "w") as fh:
                    fh.write("pid=1\nhost=other-host.invalid\nupdated=%d\nstate=deleting\n" % (now - age))
                self.assertEqual(server.parse_progress(p)["active"], live)
            self.assertIsNone(server.parse_progress(os.path.join(d, "missing")))

    def test_tag_epoch_and_mem_usage(self):
        self.assertEqual(server.tag_epoch("20261208-230323_v2v"),
                         int(time.mktime(time.strptime("20261208-230323", "%Y%m%d-%H%M%S"))))
        self.assertIsNone(server.tag_epoch("notatag"))
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "mem.tsv")
            with open(p, "w") as fh:
                fh.write("1\t100\t200\t300\tcgroup2\t1500000\n2\t400\t500\t600\tcgroup2\t2500000\n"
                         "3\t50\t60\t600\tps\t\n")
            self.assertEqual(server.mem_usage(p), (400, 2.5))
            self.assertEqual(server.mem_usage(os.path.join(d, "none")), (None, None))

    def test_merge_history(self):
        old = [{"jobid": "1", "state": "RUNNING"}, {"jobid": "2", "state": "X"}]
        new = [{"jobid": "1", "state": "COMPLETED"}, {"jobid": "3", "state": "Y"}]
        merged = {j["jobid"]: j["state"] for j in server.merge_history(old, new)}
        self.assertEqual(merged, {"1": "COMPLETED", "2": "X", "3": "Y"})


class AskpassTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="askpasstest-")
        self.fifo = os.path.join(self.tmp, "pw")
        os.mkfifo(self.fifo)
        self.env = dict(os.environ, HPC_DASH_FIFO=self.fifo)

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def feed(self):
        def run():
            fd = os.open(self.fifo, os.O_WRONLY)
            os.write(fd, (TEST_PASSWORD + "\n").encode())
            os.close(fd)
        t = threading.Thread(target=run, daemon=True)
        t.start()
        return t

    def ask(self, prompt):
        return subprocess.run(["bash", ASKPASS, prompt], env=self.env, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=10,
                              universal_newlines=True)

    def test_password_prompt_answered(self):
        self.feed()
        r = self.ask("abc@host's Password: ")
        self.assertEqual((r.returncode, r.stdout), (0, TEST_PASSWORD + "\n"))

    def test_non_password_prompt_refused(self):
        r = self.ask("Are you sure you want to continue connecting (yes/no)? ")
        self.assertEqual((r.returncode, r.stdout), (1, ""))
        r = self.ask("Enter passphrase for key '/home/x/.ssh/id': ")
        self.assertEqual((r.returncode, r.stdout), (1, ""))

    def test_second_call_refused(self):
        self.feed().join(0)
        self.assertEqual(self.ask("Password: ").returncode, 0)
        r = self.ask("Password: ")
        self.assertEqual((r.returncode, r.stdout), (1, ""))

    def test_no_fifo_refused(self):
        os.remove(self.fifo)
        self.assertEqual(self.ask("Password: ").returncode, 1)


class DemoTest(unittest.TestCase):
    def test_demo_serves_fixture_and_refuses_login(self):
        with tempfile.TemporaryDirectory() as d:
            fx = os.path.join(d, "demo.json")
            with open(fx, "w") as fh:
                json.dump({"state": {"connected": True, "user": "demo"},
                           "history": {"jobs": [{"jobid": "9"}]}, "log": "demo.log"}, fh)
            with open(os.path.join(d, "demo.log"), "w") as fh:
                fh.write("demo output\n")
            proc, port, token = start_server(d, d, os.path.join(d, "data"), ["--demo", fx])
            try:
                c = Client(port)
                ck = {"Cookie": "hpcdash=" + token, "X-HPC-Dash": "1"}
                self.assertEqual(json.loads(c.req("GET", "/api/state", ck)[2])["user"], "demo")
                self.assertEqual(json.loads(c.req("GET", "/api/history", ck)[2])["jobs"][0]["jobid"], "9")
                res = json.loads(c.req("POST", "/api/login", ck, {"password": "x"})[2])
                self.assertEqual(res, {"ok": False, "message": "demo mode"})
                res = json.loads(c.req("GET", "/api/log?project=p&tag=t", ck)[2])
                self.assertEqual((res["ok"], res["text"]), (True, "demo output\n"))
                status, _, raw = c.req("POST", "/api/cancel", ck, {"project": "p", "tag": "t", "confirm": "t"})
                self.assertEqual((status, json.loads(raw)["message"]), (400, "demo mode"))
            finally:
                proc.terminate()
                proc.wait()
                proc.stdout.close()


if __name__ == "__main__":
    unittest.main()
