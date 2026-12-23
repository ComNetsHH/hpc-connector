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

# Duplicates the run grouping and progress semantics of progress.sh; keep both in step.
# JSON overview of the user's runs, the nodes, the queue and the quota, read on the login node:
#   python3 - <user> [--history <since_epoch>] < overview.py     (hpc.sh overview pipes it over SSH)
# Read-only. The last line of stdout is one JSON document; what cannot be read is null.
# Runs under Python 3.6 (RHEL 8 login node): standard library only, no f-string '=', no walrus.
import calendar
import glob
import json
import os
import re
import subprocess
import sys
import time

NOW = int(time.time())
SEGMENT = re.compile(r'[\n\r\b]')
PCT = re.compile(r'[0-9]+(?:\.[0-9]+)?%')
# OMNeT++ event line: '** Event #9  t=607.8  Elapsed: 40.0s (0m 40s)  91% completed'
NUM = r'[0-9]+(?:\.[0-9]+)?(?:[eE][-+]?[0-9]+)?'
SIM_T = re.compile(r'(?:^|[ \t])t=(%s)' % NUM)
SIM_ELAPSED = re.compile(r'Elapsed: (%s)s' % NUM)
SIM_PCT = re.compile(r'([0-9]+)% completed')
MAX_TASKS = 300


def run(cmd):
    """stdout of a command, None when it cannot run or fails."""
    try:
        # bytes, decoded here: Python 3.6 reads text in the locale, which may be ASCII on the cluster
        p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        out = p.communicate()[0].decode('utf-8', 'replace')
    except (OSError, ValueError):
        return None
    return out if p.returncode == 0 else None


def rows_of(text):
    return [l.split('|') for l in (text or '').splitlines() if l.strip()]


def secs(t):
    """SLURM time ([D-][HH:]MM:SS) to seconds, None when not a time."""
    try:
        t = t.strip()
        d = 0
        if '-' in t:
            d, t = t.split('-', 1)
        p = [float(x) for x in t.split(':')]
        s = 0.0
        for x in p:
            s = s * 60 + x
        return int(float(d) * 86400 + s)
    except ValueError:
        return None


def to_int(x):
    try:
        return int(x)
    except (TypeError, ValueError):
        return None


def mb_of(s, cpus=None):
    """SLURM memory ('16000M', '4G', '4000Mc' per CPU, '16Gn' per node) to MB."""
    m = re.match(r'^([0-9.]+)([KMGT]?)([cn]?)$', (s or '').strip())
    if not m:
        return None
    f = {'K': 1.0 / 1024, 'M': 1, 'G': 1024, 'T': 1024 * 1024, '': 1}[m.group(2)]
    v = float(m.group(1)) * f
    if m.group(3) == 'c' and cpus:
        v *= cpus
    return int(v)


def bytes_of(s):
    m = re.match(r'^([0-9.]+)([KMGT]?)$', (s or '').strip())
    if not m:
        return None
    return int(float(m.group(1)) * {'': 1, 'K': 1024, 'M': 1024 ** 2, 'G': 1024 ** 3, 'T': 1024 ** 4}[m.group(2)])


def pattern_of(d):
    f = os.path.join(d, 'request.env')
    if not os.path.isfile(f):
        return ''
    out = run(['bash', '-c', 'source "$1" 2>/dev/null; printf %s "${HPC_PROGRESS_PATTERN:-}"', '_', f])
    return out or ''


def tail_bytes(path, n):
    try:
        with open(path, 'rb') as fh:
            fh.seek(0, os.SEEK_END)
            size = fh.tell()
            fh.seek(max(0, size - n))
            data = fh.read()
            if size > n:   # the first line after the seek is cut
                data = data[data.find(b'\n') + 1:]
            return data.decode('utf-8', 'replace')
    except OSError:
        return None


def sim_of(segments, age):
    """(share of the run time in percent, seconds left, sim dict) of a log with OMNeT++ event lines,
    None for other logs. Their percentage is simulated time, which says little about the run time when
    parts of the simulation run at different speeds: the time left follows from the recent rate."""
    samples = []
    for s in segments:
        m = (SIM_T.search(s), SIM_ELAPSED.search(s), SIM_PCT.search(s))
        if not all(m):
            continue
        t, el, p = float(m[0].group(1)), float(m[1].group(1)), int(m[2].group(1))
        if samples and (t < samples[-1][0] or el < samples[-1][1]):
            samples = []   # a further run in the same log
        samples.append((t, el, p))
    if not samples:
        return None
    t, elapsed, p = samples[-1]
    # The percentage is truncated: each sample puts the simulated end into (100t/(p+1), 100t/p].
    limit = t if p >= 100 else None
    bounds = [(100 * x[0] / (x[2] + 1), 100 * x[0] / x[2]) for x in samples if x[2] > 0]
    if limit is None and bounds:
        limit = (max(b[0] for b in bounds) + min(b[1] for b in bounds)) / 2
    # simulated seconds per wall second over the second half of the elapsed time, past the warm-up
    recent = [x for x in samples if x[1] >= elapsed / 2]
    rate = None
    if len(recent) >= 2 and elapsed > recent[0][1] and t > recent[0][0]:
        rate = (t - recent[0][0]) / (elapsed - recent[0][1])
    left = share = None
    if p >= 100:
        left = 0.0
    elif limit is not None and rate is not None:
        left = max((limit - t) / rate - age, 0.0)
    if left is not None:
        total = elapsed + age + left
        share = min(100 * (elapsed + age) / total, 99.0) if total > 0 else 99.0
    return share, left, {'t': t, 'limit': limit, 'rate': rate, 'pct': p}


def progress_of(log, pattern):
    """{'line', 'pct', 'log_age_s', 'eta_s', 'sim'} of a log, None without the log. Same rules as
    progress.sh. With OMNeT++ event lines, pct and eta_s are estimates of the run time (None while
    there is none) and sim holds the simulated time; else eta_s and sim are None."""
    text = tail_bytes(log, 16384)
    if text is None:
        return None
    seg = [s for s in SEGMENT.split(text) if s.strip()]
    hit = None
    if pattern and seg:
        try:
            rx = re.compile(pattern)
            for s in seg:
                if rx.search(s):
                    hit = s
        except re.error:
            hit = None
    if hit is None and seg:
        hit = seg[-1]
    line = hit.rstrip()[:200] if hit else ''
    m = PCT.search(line)
    try:
        age = max(0, NOW - int(os.stat(log).st_mtime))
    except OSError:
        age = None
    res = {'line': line, 'pct': float(m.group(0)[:-1]) if m else None, 'log_age_s': age,
           'eta_s': None, 'sim': None}
    sim = sim_of(seg, age or 0)
    if sim:
        share, left, res['sim'] = sim
        res['pct'] = None if share is None else round(share, 1)
        res['eta_s'] = None if left is None else int(left)
    return res


def read_mem(path):
    """(current, peak, series) from a mem.tsv (epoch, anon, usage, peak, source), None if unreadable.
    Current and peak are both process memory (anon): the cgroup's own peak includes the page cache."""
    text = tail_bytes(path, 2 * 1024 * 1024)
    if not text:
        return None
    samples = []
    for l in text.splitlines():
        f = l.split('\t')
        if len(f) < 3 or to_int(f[0]) is None or to_int(f[1]) is None:
            continue
        peak = to_int(f[3]) if len(f) > 3 else None
        samples.append((int(f[0]), int(f[1]), peak, f[4] if len(f) > 4 else None))
    if not samples:
        return None
    peak = max(s[1] for s in samples)
    return {'current': samples[-1][1], 'peak': peak, 'source': samples[-1][3] or 'cgroup',
            'series': [[s[0], s[1]] for s in samples[-240:]]}


def sstat_peak(step):
    out = run(['sstat', '-n', '-P', '-j', step, '-o', 'MaxRSS'])
    for l in (out or '').splitlines():
        b = bytes_of(l)
        if b is not None:
            return b
    return None


def mem_none():
    return {'current_bytes': None, 'peak_bytes': None, 'source': 'none', 'series': []}


def mem_batch(path, jobid, state):
    m = read_mem(path)
    if m:
        return {'current_bytes': m['current'], 'peak_bytes': m['peak'], 'source': m['source'],
                'series': m['series']}
    if state == 'RUNNING':
        p = sstat_peak(jobid + '.batch')
        if p is not None:
            return {'current_bytes': None, 'peak_bytes': p, 'source': 'sstat', 'series': []}
    return mem_none()


def started_ended(jobjson):
    """Epoch of 'started' and 'ended' in a task's job.json (ISO 8601 with offset)."""
    try:
        with open(jobjson, encoding='utf-8', errors='replace') as fh:
            text = fh.read()
    except OSError:
        return None
    res = []
    for key in ('started', 'ended'):
        m = re.search(r'"%s": "([^"]*)"' % key, text)
        if not m:
            return None
        s = m.group(1)
        mm = re.match(r'^(\d{4}-\d\d-\d\d)[T ](\d\d:\d\d:\d\d)(?:\.\d+)?(Z|[+-]\d\d:?\d\d)?$', s)
        if not mm:
            return None
        tm = time.strptime(mm.group(1) + ' ' + mm.group(2), '%Y-%m-%d %H:%M:%S')
        off = mm.group(3)
        if off:
            t = calendar.timegm(tm)
            if off != 'Z':
                digits = off[1:].replace(':', '')
                t -= (1 if off[0] == '+' else -1) * (int(digits[:2]) * 3600 + int(digits[2:]) * 60)
        else:
            t = time.mktime(tm)
        res.append(t)
    return res


def project_tag(d):
    """project and tag from .../<project>/jobs/<tag> or .../<project>/sessions/<name>."""
    p = d.rstrip('/')
    parent = os.path.dirname(p)
    if os.path.basename(parent) in ('jobs', 'sessions'):
        return os.path.basename(os.path.dirname(parent)), os.path.basename(p)
    return None, None


def build_of(d, aid):
    """(project, label) of a build job: its folder holds .hpc_building with its job id. A project build
    sits in .../<project>/builds/<key>, a shared toolchain in .../toolchains/<adapter>/<key>."""
    try:
        with open(os.path.join(d, '.hpc_building'), encoding='utf-8') as fh:
            if fh.read().strip() != aid:
                return None
    except OSError:
        return None
    p = d.rstrip('/')
    parent = os.path.dirname(p)
    if os.path.basename(os.path.dirname(parent)) == 'toolchains':
        return 'toolchain', '%s %s' % (os.path.basename(parent), os.path.basename(p))
    if os.path.basename(parent) == 'builds':
        return os.path.basename(os.path.dirname(parent)), 'build ' + os.path.basename(p)
    return None, 'build ' + os.path.basename(p)


def array_info(d, aid, rows, pattern):
    """Task counts, mean time, ETA and spread of a run folder with tasks.txt; rows = squeue rows
    (array id, task, state, elapsed, ...) of its tasks. Returns (tasks dict, mem dict)."""
    args = []
    try:
        with open(os.path.join(d, 'tasks.txt'), encoding='utf-8', errors='replace') as fh:
            args = [l.strip() for l in fh if l.strip()]
    except OSError:
        pass
    total = len(args)
    done = failed = 0
    dur = []
    ended = {}   # task: (state, seconds it took or None)
    for rc in glob.glob(os.path.join(d, 'out', 'task-*', 'rc')):
        done += 1
        state = 'COMPLETED'
        try:
            with open(rc) as fh:
                if fh.read().strip() != '0':
                    failed += 1
                    state = 'FAILED'
        except OSError:
            pass
        se = started_ended(os.path.join(os.path.dirname(rc), 'job.json'))
        if se:
            dur.append(se[1] - se[0])
        ended[os.path.basename(os.path.dirname(rc))[len('task-'):]] = (state, int(se[1] - se[0]) if se else None)
    live = {}   # task: the fields of a queued task that the list shows
    mean = int(sum(dur) / len(dur)) if dur else 0
    run_n = pend = 0
    elsum = nsim = 0
    remsum = nrem = maxrem = projsum = nproj = 0
    lo = hi = None
    mems = []
    for r in rows:
        task, state = r[1], r[2]
        live[task] = {'state': 'PENDING' if state == 'PENDING' else 'RUNNING', 'elapsed_s': secs(r[3])}
        if state == 'PENDING':
            pend += 1
            continue
        if state != 'RUNNING':
            continue
        run_n += 1
        el = secs(r[3]) or 0
        elsum += el
        pr = progress_of(os.path.join(d, 'slurm-%s_%s.out' % (aid, task)), pattern)
        pct = pr['pct'] if pr else None
        rem = None
        if pr and pr['sim']:
            rem = pr['eta_s']
            nsim += 1
        elif pct is not None and pct >= 1:
            rem = int(el * (100 - pct) / pct)
        if pr:
            live[task].update(pct=pct, eta_s=rem, sim=pr['sim'], line=pr['line'], log_age_s=pr['log_age_s'])
        if rem is not None:
            projsum += el + rem
            nproj += 1
        elif mean > 0:
            rem = max(mean - el, 0)
        if rem is not None:
            remsum += rem
            nrem += 1
            maxrem = max(maxrem, rem)
        if pct is not None:
            if lo is None or pct < lo:
                lo = pct
            if hi is None or pct > hi:
                hi = pct
        m = read_mem(os.path.join(d, 'out', 'task-%s' % task, 'mem.tsv'))
        mems.append((pct if pct is not None else -1, task, m))
    per = mean
    if per == 0 and nproj > 0:
        per = projsum // nproj
    eta = None
    if run_n > 0 and nrem == run_n and (pend == 0 or per > 0):
        eta = max((remsum + pend * per) // run_n, maxrem)
    tasks = {'total': total, 'done': done, 'failed': failed, 'running': run_n, 'pending': pend,
             'mean_s': mean if dur else None, 'eta_epoch': NOW + eta if eta is not None else None,
             'least_pct': lo, 'most_pct': hi,
             # whole array: finished tasks count 100 %, running ones their percentage, the rest 0
             # (with simulated time, see below)
             'overall_pct': round((done * 100.0 + sum(x[0] for x in mems if x[0] >= 0)) / total, 1) if total else None}
    # With run-time estimates the tasks are weighted by their time: one long task may be most of the work.
    if nsim and eta is not None:
        spent, left = sum(dur) + elsum, remsum + pend * per
        if spent + left > 0:
            tasks['overall_pct'] = round(min(100.0 * spent / (spent + left), 99.0), 1)
    listed = []
    for n in range(1, total + 1):
        item = {'task': n, 'state': 'UNKNOWN', 'args': args[n - 1][:200], 'elapsed_s': None, 'pct': None,
                'eta_s': None, 'sim': None, 'line': None, 'log_age_s': None}
        if str(n) in live:
            item.update(live[str(n)])
        elif str(n) in ended:
            item['state'], item['elapsed_s'] = ended[str(n)]
            item['pct'] = 100.0 if item['state'] == 'COMPLETED' else None
        listed.append(item)
    listed.sort(key=lambda x: (x['state'] != 'RUNNING', x['task']))
    tasks['list'] = listed[:MAX_TASKS]
    tasks['list_truncated'] = len(listed) > MAX_TASKS
    have = [x for x in mems if x[2]]
    if have:
        best = max(have, key=lambda x: x[0])[2]
        # current_bytes: all running tasks together; task_*: per task, as the request is
        mem = {'current_bytes': sum(x[2]['current'] for x in have),
               'task_current_max_bytes': max(x[2]['current'] for x in have),
               'peak_bytes': max(x[2]['peak'] for x in have),
               'tasks_sampled': len(have),
               'source': best['source'], 'series': best['series']}
    else:
        mem = mem_none()
        peaks = []
        for r in [x for x in rows if x[2] == 'RUNNING'][:20]:
            p = sstat_peak('%s_%s.batch' % (aid, r[1]))
            if p is not None:
                peaks.append(p)
        if peaks:
            mem = {'current_bytes': None, 'peak_bytes': max(peaks), 'source': 'sstat', 'series': []}
    return tasks, mem


def session_run(d):
    """Job folder of the run a session executes now, from running/<tag>.req (jobdir=...)."""
    for req in sorted(glob.glob(os.path.join(d, 'running', '*.req'))):
        try:
            with open(req, encoding='utf-8', errors='replace') as fh:
                for l in fh:
                    if l.startswith('jobdir='):
                        return l[len('jobdir='):].strip()
        except OSError:
            pass
    return None


def tres_mem():
    """{(array job id, task): requested MB}: the memory of tres-alloc, the job's total. squeue's %m
    is per CPU for --mem-per-cpu jobs and per node otherwise, without saying which."""
    out = run(['squeue', '-u', USER, '-h', '-r', '-O', 'ArrayJobID:24,ArrayTaskID:16,tres-alloc:200'])
    res = {}
    for line in (out or '').splitlines():
        f = line.split()
        if len(f) < 3:
            continue
        m = re.search(r'(?:^|,)mem=([0-9.]+[KMGT]?)(?:,|$)', f[2])
        if m:
            res[(f[0], f[1])] = mb_of(m.group(1))
    return res


def runs():
    out = run(['squeue', '-u', USER, '-h', '-r', '-o', '%F|%K|%T|%M|%l|%Z|%C|%m|%N|%r|%j'])
    if out is None:
        return None
    rows = rows_of(out)
    req = tres_mem()
    result = []
    seen = set()
    for r in rows:
        if len(r) < 10:
            continue
        aid, task, state, el, lim, d, cpus, mem, node, reason = r[:10]
        name = r[10] if len(r) > 10 else None
        if not d or d in seen:
            continue
        group = [x for x in rows if len(x) >= 10 and x[5] == d]
        has_tasks = os.path.isfile(os.path.join(d, 'tasks.txt'))
        # An array's finalize job shares its folder: report the array, or the finalize job once alone.
        if has_tasks and task == 'N/A' and any(x[1] != 'N/A' for x in group):
            continue
        seen.add(d)
        ncpu = to_int(cpus)
        project, tag = project_tag(d)
        entry = {'jobid': aid, 'kind': 'foreign', 'project': None, 'tag': None, 'dir': d,
                 'state': state, 'elapsed_s': secs(el), 'limit_s': secs(lim), 'cpus': ncpu,
                 'req_mem_mb': req.get((aid, task), mb_of(mem, ncpu)), 'node': node if state == 'RUNNING' and node else None,
                 'reason': reason if state == 'PENDING' else None, 'progress': None,
                 'mem': mem_none()}
        pattern = pattern_of(d)
        if os.path.isdir(os.path.join(d, 'inbox')) and os.path.isdir(os.path.join(d, 'running')):
            entry.update(kind='session', project=project, tag=tag)
            jd = session_run(d)
            entry['session_run'] = os.path.basename(jd) if jd else None
            if jd:
                entry['progress'] = progress_of(os.path.join(jd, 'run.log'), pattern_of(jd))
            entry['mem'] = mem_batch(os.path.join(d, 'mem.tsv'), aid, state)
        elif os.path.isfile(os.path.join(d, 'request.env')) and has_tasks and task != 'N/A':
            trows = [x for x in group if x[1] != 'N/A']
            run_rows = [x for x in trows if x[2] == 'RUNNING']
            entry.update(kind='array', project=project, tag=tag)
            entry['state'] = 'RUNNING' if run_rows else state
            entry['elapsed_s'] = max([secs(x[3]) or 0 for x in run_rows] or [0]) if run_rows else None
            entry['node'] = ','.join(sorted(set(x[8] for x in run_rows if x[8]))) or None
            entry['tasks'], entry['mem'] = array_info(d, aid, trows, pattern)
            pend = [x for x in trows if x[2] == 'PENDING']
            entry['reason'] = pend[0][9] if pend and not run_rows else None
        elif has_tasks:
            entry.update(kind='array', project=project, tag=tag)
            entry['tasks'], entry['mem'] = array_info(d, aid, [], pattern)
        elif os.path.isfile(os.path.join(d, 'request.env')):
            entry.update(kind='batch', project=project, tag=tag)
            if state == 'RUNNING':
                entry['progress'] = progress_of(os.path.join(d, 'slurm-%s.out' % aid), pattern)
            entry['mem'] = mem_batch(os.path.join(d, 'out', 'mem.tsv'), aid, state)
        else:
            build = build_of(d, aid)
            if build:
                entry.update(kind='build', project=build[0], tag=build[1])
                if state == 'RUNNING':
                    entry['progress'] = progress_of(os.path.join(d, 'build-%s.out' % aid), None)
            elif name == 'probe':
                entry.update(kind='probe', tag='probe')
            else:
                entry['tag'] = name
            if state == 'RUNNING':
                entry['mem'] = mem_batch('', aid, state)
        result.append(entry)
    return result


def nodes():
    out = run(['sinfo', '-N', '-h', '-o', '%N|%T|%C|%m|%e|%P|%f'])
    if out is None:
        return None
    by = {}
    order = []
    for r in rows_of(out):
        if len(r) < 7:
            continue
        name = r[0]
        part = r[5].rstrip('*')
        if name in by:
            if part not in by[name]['partitions'].split(','):
                by[name]['partitions'] += ',' + part
            continue
        c = [to_int(x) for x in r[2].split('/')]
        c = c if len(c) == 4 else [None] * 4
        by[name] = {'name': name, 'state': r[1], 'cpus_alloc': c[0], 'cpus_idle': c[1],
                    'cpus_other': c[2], 'cpus_total': c[3], 'mem_mb': to_int(r[3]),
                    'free_mem_mb': to_int(r[4]), 'partitions': part,
                    'features': r[6] if r[6] != '(null)' else None}
        order.append(name)
    return [by[n] for n in order]


def queue():
    out = run(['squeue', '-h', '-t', 'RUNNING,PENDING', '-o', '%T'])
    if out is None:
        return None
    st = [l.strip() for l in out.splitlines()]
    return {'running_jobs': st.count('RUNNING'), 'pending_jobs': st.count('PENDING')}


def quota():
    work = os.environ.get('WORK')
    if not work:
        return None
    out = run(['lfs', 'quota', '-q', '-u', USER, work])
    # lfs wraps a long path onto its own line, so read the tokens, not the first line
    tok = (out or '').split()
    if len(tok) < 4:
        return None
    used = to_int(re.sub(r'[^0-9]', '', tok[1]))
    limit = to_int(re.sub(r'[^0-9]', '', tok[3]))
    return {'used_kb': used, 'limit_kb': limit, 'path': work}


def stamp(s):
    """sacct timestamp (cluster local time) to epoch, None for Unknown."""
    try:
        return int(time.mktime(time.strptime(s, '%Y-%m-%dT%H:%M:%S')))
    except (ValueError, OverflowError):
        return None


def history(since):
    fmt = ','.join(['JobID', 'JobName', 'State', 'Submit', 'Start', 'End', 'ElapsedRaw', 'AllocCPUS',
                    'TotalCPU', 'ReqMem', 'NodeList', 'WorkDir', 'ExitCode', 'MaxRSS'])
    out = run(['sacct', '-u', USER, '-P', '-n', '-S', time.strftime('%Y-%m-%dT%H:%M:%S', time.localtime(since)),
               '-o', fmt])
    if out is None:
        return None
    jobs = []
    index = {}
    rss = {}
    for r in rows_of(out):
        if len(r) < 14:
            continue
        jid = r[0]
        if '.' in jid:
            base, step = jid.split('.', 1)
            if step == 'batch':
                rss[base] = bytes_of(r[13])
            continue
        ncpu = to_int(r[7])
        project, tag = project_tag(r[11]) if r[11] else (None, None)
        job = {'jobid': jid, 'name': r[1], 'state': r[2].split()[0] if r[2] else None,
               'submit': stamp(r[3]), 'start': stamp(r[4]), 'end': stamp(r[5]),
               'elapsed_s': to_int(r[6]), 'alloc_cpus': ncpu, 'total_cpu_s': secs(r[8]),
               'max_rss_bytes': None, 'req_mem_mb': mb_of(r[9], ncpu), 'node': r[10] or None,
               'workdir': r[11] or None, 'project': project, 'tag': tag, 'exit_code': r[12] or None}
        index[jid] = job
        jobs.append(job)
    for jid, b in rss.items():
        if jid in index:
            index[jid]['max_rss_bytes'] = b
    return jobs


if __name__ == '__main__':
    args = sys.argv[1:]
    if not args:
        sys.exit('usage: overview.py <user> [--history <since_epoch>]')
    USER = args[0]
    if len(args) >= 3 and args[1] == '--history':
        doc = {'time': NOW, 'jobs': history(int(float(args[2])))}
    else:
        doc = {'time': NOW, 'user': USER, 'runs': runs(), 'nodes': nodes(), 'queue': queue(),
               'quota': quota()}
    sys.stdout.write('\n' + json.dumps(doc) + '\n')
