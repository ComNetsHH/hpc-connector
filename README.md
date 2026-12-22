# hpc-connector

Runs a project's code on the TUHH HPC cluster (SLURM) and copies the results back into the
project's working copy. One client script ships your code, starts the run, waits, and fetches the
results. It works for MATLAB/Simulink, ns-3, OMNeT++ (with INET, optionally Veins, Plexe and SUMO) and
Python projects, from Windows (Git Bash or
PowerShell, through WSL), from Linux, and from the Docker sandbox container.

Your working tree is shipped as it is. Nothing has to be committed first, and every run still
records exactly which code it ran (see [Provenance](#provenance)).

Contents: [Where to run what](#where-to-run-what) ·
[Prerequisites](#prerequisites) · [One-time setup](#one-time-setup) ·
[Connect a project](#connect-a-project) · [Quick start](#quick-start) ·
[Batch jobs](#batch-jobs) · [Arrays](#arrays) · [Warm session](#warm-session-matlab) ·
[Adapters](#adapters) · [Results](#results) · [Provenance](#provenance) ·
[Sizing a request](#sizing-a-request) · [Dashboard](#dashboard) ·
[Use from scripts and agents](#use-from-scripts-and-agents) ·
[Docker sandbox](#docker-sandbox) · [Good to know about the cluster](#good-to-know-about-the-cluster) ·
[Verification status](#verification-status) · [Files](#files)

## Where to run what

| | MATLAB/Simulink | ns-3, OMNeT++, Python, anything else |
|---|---|---|
| in the Docker sandbox | **always on the HPC** (the sandbox has no MATLAB) | very short runs and tests locally; longer runs and sweeps on the HPC |
| on a workstation | very short runs and tests locally; longer runs, sweeps and full test suites on the HPC | same |

"Very short" means seconds to a few minutes on one core: a smoke test, a unit test, one short
simulation to check that a change does what it should. Anything you would otherwise leave
running, any parameter sweep and any run that produces results for a paper goes to the cluster,
where it is recorded with its code (see [Provenance](#provenance)).

## Prerequisites

- **HPC account.** Request it with the RZ user application at
  <https://accountantrag.rz.tuhh.de/de/user/>, ticking "HPC". Background:
  <https://www.tuhh.de/rzt/services/hpc/zugang-und-erste-schritte>.
- **TUHH network or VPN.** The login node `hpclogin.rz.tuhh.de` is only reachable from inside.
- **Windows:** Git Bash and WSL (any Debian/Ubuntu with `ssh`, `git`, `tar`). The client re-runs
  itself inside WSL automatically, see [FACTS.md](FACTS.md). **Linux:** `bash`, `ssh`, `git`, `tar`.
- Nothing to install on the cluster. MATLAB comes from the module system; ns-3 and the OMNeT++
  toolchain are built on a compute node; Python environments are built on the login node.

## One-time setup

1. Clone this repository next to the projects that use it, so a project finds it as
   `../hpc-connector`:

   ```bash
   git clone https://github.com/ComNetsHH/hpc-connector.git
   ```

   A project elsewhere (e.g. ns-3 inside WSL) is pointed at it once per clone:
   `git -C <project> config hpc.connector /mnt/c/Users/<you>/Documents/hpc-connector`. The
   environment variable `HPC_CONNECTOR` overrides both.
2. Create `hpc.local.conf` in this folder (gitignored) with your personal values:

   ```bash
   HPC_USER=abc1234            # your HPC user name
   HPC_MAIL=first.last@tuhh.de # optional: SLURM mails on END/FAIL, TUHH addresses only
   ```

   Every other setting has a default in [hpc.conf.example](hpc.conf.example). Overrides for one
   project only go into `<project>/hpc/hpc.local.conf` (gitignored there).
3. On a Windows clone of a project, set `git config core.autocrlf true` in that clone (see
   [FACTS.md](FACTS.md)); without it, a run started from WSL records hundreds of spurious
   line-ending changes.
4. The cluster's SSH host certificate authority is bundled in `ssh_known_hosts`. No host-key prompt
   should appear. If one does, stop and check with the RZ.

## Connect a project

A project needs two files in a folder `hpc/` at its root:

```bash
mkdir -p <project>/hpc
cp templates/hpc.sh <project>/hpc/hpc.sh          # the stub: finds the connector and calls it
cp templates/project.conf.example <project>/hpc/project.conf
chmod +x <project>/hpc/hpc.sh
```

Edit `project.conf`: the folder name on the cluster, the adapters, what not to ship, which folders
come back, which outputs are large. The settings of each adapter are listed at the top of
`adapters/<name>/adapter.sh`. Add `hpc_results/` and `hpc/hpc.local.conf` to the project's
`.gitignore`. `submit` stops before packing anything if the files to ship exceed `HPC_SHIP_MAX_MB`
(500, uncompressed) and names the largest untracked folders: an untracked data folder (a release, a
local copy of results) would otherwise be uploaded with every run. A project may define `project_check_target` in `project.conf` to reject a target
before anything is shipped (cacc-sim checks that a scenario exists).

The project's agent instructions (`AGENTS.md`, `CLAUDE.md`) should say where its code runs (see
[Where to run what](#where-to-run-what)) and name `hpc/hpc.sh`; the details stay here.

## Quick start

```bash
hpc/hpc.sh login                                   # once per VPN connection, asks for your password
hpc/hpc.sh submit <target> --cpus 4 --time 00:30:00 --wait   # ship, run as a batch job, wait, fetch
hpc/hpc.sh list                                    # all runs and their state
hpc/hpc.sh help                                    # all commands, the project's adapters and their targets
```

Results land in `<project>/hpc_results/<tag>/out/`, with `<tag>` = `<yyyymmdd-HHMMSS>_<name>`.
`--wait` ends with a `SUCCESS` or `FAILURE` line and exit code 0 or 1. From PowerShell, prefix with
`wsl`: `wsl hpc/hpc.sh login`.

## Batch jobs

```bash
hpc/hpc.sh submit <target> [--cpus 8] [--mem-per-cpu 4000] [--time 04:00:00] [--time-min 01:00:00] \
                           [--adapter NAME] [--wait] [--dry-run] [-- args]
hpc/hpc.sh wait   [tag|jobid]   # if you submitted without --wait
hpc/hpc.sh status [tag|jobid]   # without argument: your queue, with the progress of every run
hpc/hpc.sh log    [tag|jobid] [-f]    # last 50 lines (--lines N); --prepare: the build the run waited for
hpc/hpc.sh cancel [tag|jobid] [--task N]
```

What a target is depends on the adapter (see [Adapters](#adapters)); by default the adapter follows
the target's extension (`.m`, `.py`, `.ini`), else the project's first adapter.

Each job copies the code to the node-local `$SCRATCH`, runs the target there, and copies the
project's output folders back on every exit: success, error, `scancel`, and the time limit (SLURM
signals the job 5 minutes before it, so partial results survive). A failed run also keeps a process
list and the adapter's logs in `out/diag/`.

`--dry-run` builds the snapshot and provenance files locally and shows what would be submitted,
without contacting the cluster.

### Progress

`status` reads the logs of the runs in your queue on the login node and prints, per run, the last
progress line its program printed and how old the log is (a log that stopped growing points to a
hang). Any program works that prints progress to stdout; lines it rewrites in place (`\r`, or `\b`
runs as MATLAB's `fprintf` uses) count as separate lines, so the newest state is shown. When the
program prints other output in between, set `HPC_PROGRESS_PATTERN` in `project.conf` (extended regex,
recorded in the run's `request.env` at submit) and the last matching line is shown; while nothing
matches yet, the last line is. For an array: tasks done, failed, running and pending, the mean time of
the finished tasks, the least and the most advanced running task (by the first `<number>%` of their
progress line) and a rough finish time: the remaining work, from each running task's percentage or
the mean task time, spread over the tasks running now, and never before the slowest running task
ends. For a warm session: the progress line of the run it executes. `status <tag>` shows that run
only. Runs of every project in your queue are shown, each with its own pattern.

**Simulated time.** OMNeT++ event lines (`t=...  Elapsed: ...s  85% completed`) are recognized in any
log, without a setting. Their percentage is simulated time, which says little about the run time when
parts of the simulation run at different speeds (a warm-up of road traffic passes in seconds). `status`
and the dashboard instead estimate the share of the run time: the simulated end follows from the
truncated percentages of the samples in the last 16 kB of the log, the rate from those samples in the
second half of the elapsed time, and the time left is (end - t) / rate, less the age of the log. They
show `about 43 % of the run time, 1:12:00 left (simulated 612 of 647 s, 0.012 s/s)`, or `no estimate
yet` while there are not two such samples, typically during and shortly after the warm-up. The estimate
assumes that the recent rate holds; it is too optimistic for a simulation that slows down, and rough
right after a change of speed. The dashboard's overall bar of such an array weights the tasks by their
run time.

## Arrays

```bash
hpc/hpc.sh submit <target> --array tasks.txt [--throttle 50] [--cpus 1] [-- common args]
```

One SLURM array task per non-empty line of `tasks.txt`; the line's words are appended to the common
arguments. Each task writes into `out/task-<n>/` with its own `job.json` and exit code. A small
finalize job after the last task writes `tasks.tsv` (task, exit code, node, start, end) and the
run's `STATUS`: `COMPLETED 0` if every task exited 0, else `FAILED <number of failed tasks>`.
`wait` waits for that job. Arrays are offered by the ns3, omnetpp and python adapters; MATLAB
parallelizes inside one run instead.

## Warm session (MATLAB)

```bash
hpc/hpc.sh session start [--cpus 8] [--time 04:00:00] [--idle 30]   # returns when the pool is up
hpc/hpc.sh session run <name> [--<key> value]                       # repeat as often as needed
hpc/hpc.sh session exec <script.m>                                  # a script instead of a named target
hpc/hpc.sh session status
hpc/hpc.sh session stop                                             # ends after the current run
```

| | `submit` (batch job) | `session` (warm MATLAB) |
|---|---|---|
| MATLAB, pool and model load | every run | once per session |
| Queue wait | every run | once per session |
| Good for | real runs, sweeps, anything long | many short test runs in a row |
| Limits | resources you request | session wall time, idle timeout |

Start a session at the beginning of a block of test-and-fix work, use batch jobs for everything you
want to leave running. Both give the same results ([FACTS.md](FACTS.md)).

One SLURM job keeps MATLAB and the process pool alive and serves runs one at a time. Each run ships
its own snapshot like a batch job. Before each run the session closes all models, clears functions
and base workspaces on the client and every worker, and replaces the code with the run's snapshot.
Only the pool and the on-disk Simulink cache carry over. The session ends by itself after `--idle`
minutes without a request, or at its wall time, so it does not hold cores for nothing.

A run keeps its results in the node-local work folder until it finishes, and that folder is deleted
when the session ends. If the session ends during a run (wall time, `scancel`), the partial results
are copied to the run's job directory first and the run is marked `FAILED 143`. SLURM signals the
session 10 minutes before its wall time for this, so a session gives up its last 10 minutes.

Only one session per working copy at a time; the session handle lives in
`<project>/hpc_results/.session`, so a git worktree or second clone does not see it ([FACTS.md](FACTS.md)).

## Adapters

### matlab

| Target | Runs |
|---|---|
| `<name>` | `MATLAB_CALL` with `{target}` = name and `{key}` = the value of `--<key> value` or `--set key=value` (keys in `MATLAB_OPTIONS`, defaults in `MATLAB_DEFAULTS`) |
| `<path>.m` | the script, from the project root, after `MATLAB_SETUP` |

Settings: `MATLAB_MODULE` (e.g. `matlab/2025b`), `MATLAB_CALL`, `MATLAB_OPTIONS`, `MATLAB_DEFAULTS`,
`MATLAB_SETUP`, `MATLAB_POOL` (`yes`: a process pool with one worker per allocated core),
`MATLAB_CONSTRAINT`. Values substituted into the call may only contain letters, digits and `_ . , : / + -`.
`out/matlab_ver.txt` records the MATLAB and toolbox versions on the node.

### ns3

| Target | Runs |
|---|---|
| `<program> [-- args]` | the program's binary (`build/.../ns3*-<program>-<profile>`) in an empty run folder |
| `:build` | only the build, plus `NS3_POST_BUILD` (e.g. test suites) |

The tree is uploaded and built once per content: the build folder is
`$WORK/<project>/builds/<key>/`, where `<key>` hashes the commit, the uncommitted diff, the untracked
files and the build settings. The first run with a new key submits a build job (16 cores, about
2 minutes for a reduced module set) and depends on it; later runs and other array tasks reuse the
build, or wait for the build job already under way. A failed build cancels its runs; the build log is
`build-<jobid>.out` in the build folder.

The program runs in an empty run folder, so output paths relative to the working directory land
there; list them in `HPC_OUTPUT_DIRS` (e.g. `scratch/<sim>/sim-results`), and create the folder in
the program if it does not exist ([FACTS.md](FACTS.md)). `out/time.txt` holds GNU time's wall time
and peak memory. ns-3 is single-threaded: `--cpus 1` per task.

Settings: `NS3_CONFIGURE_ARGS`, `NS3_BUILD_TARGETS`, `NS3_POST_BUILD`, `NS3_MODULES`,
`NS3_CONSTRAINT` (default `OS9`: the OS8 nodes' gcc 8.5 is too old), `NS3_BUILD_CPUS`,
`NS3_BUILD_MEM_PER_CPU`, `NS3_BUILD_TIME`.

### omnetpp

| Target | Runs |
|---|---|
| `<path>.ini [-- opp_run args]` | `opp_run -u Cmdenv` with the toolchain's and the project's libraries and NED folders, from the folder of the `.ini`, in a copy of the project, e.g. `-- -c <config> -r <run>` |
| `:build` | only the toolchain and the project build |

Two builds, both on a compute node (`OPP_CONSTRAINT`, default `OS9`) and cached on the cluster:

- **Toolchain:** OMNeT++ (core, no GUI) and INET always; Veins with `veins_inet`, Plexe, Simu5G and SUMO
  when `OPP_VEINS`, `OPP_PLEXE`, `OPP_SIMU5G`, `OPP_SUMO` name a version (Simu5G 1.9.0 needs INET 4.7.0). One per set of versions in
  `$WORK/toolchains/omnetpp/<key>/` (`OPP_TOOLCHAIN_ROOT`), shared by every project. The sources (and the
  `eclipse-sumo` wheel from PyPI, which carries the SUMO binaries) are downloaded on the login node at the
  first submit; the build job (16 cores) follows. The toolchain is reused while every file in its
  `files.txt` exists, so a toolchain thinned out by the `$WORK` purge is rebuilt; built components are
  skipped. Log: `build-<jobid>.out` in the toolchain folder.
- **Project:** the C++ code in `OPP_SRC` (default `src`) becomes `lib<OPP_LIB>.so` (default: the
  project name) through `opp_makemake --deep --make-so` against the toolchain, once per content key, like
  ns3 builds. `OPP_BUILD` replaces this with the project's own command (the toolchain's flags are in
  `$OPP_MAKEMAKE_FLAGS`); then name the libraries in `OPP_LIBS`. A project without C++ code has no build.

The run works in a copy of the project and starts from the `.ini`'s folder, so `result-dir` and paths
in the `.ini` resolve as on a workstation; list the result folders in `HPC_OUTPUT_DIRS` (e.g.
`simulations/results`). An array has one run per line, e.g. `seq 0 9 | sed 's/^/-r /' > tasks.txt`.
SUMO is on `PATH` with `SUMO_HOME` set. A Veins scenario that uses `TraCIScenarioManagerForker` (Plexe)
starts SUMO on a free port by itself; one that uses `TraCIScenarioManagerLaunchd` (the `veins_inet`
example) needs `--sumo-launchd yes` (or `OPP_SUMO_LAUNCHD=yes`): each run then starts its own
`veins_launchd` on a free port and passes it as `--*.manager.port` (`OPP_LAUNCHD_PORT_PARAM`), so tasks
sharing a node do not collide on port 9999. **With Veins 5.4 use SUMO 1.28.0:** with 1.29.0 no
vehicle ever reaches the simulation and the run still succeeds ([FACTS.md](FACTS.md)). `out/time.txt` holds wall time and peak memory,
`out/omnetpp_versions.txt` the toolchain. A simulation is single-threaded: `--cpus 1` per task.

The two build scripts also work outside the cluster, e.g. in a container image, so a workstation runs the
same toolchain: `fetch.sh` with the versions in the environment, then `toolchain.sh` with `HPC_TC_DIR` and an
`HPC_JOB_DIR` that holds a `request.env` with the versions; `OPP_QTENV=yes` there adds the Qtenv GUI.

Settings: `OPP_VERSION`, `OPP_INET`, `OPP_VEINS`, `OPP_PLEXE`, `OPP_SIMU5G`, `OPP_SUMO`, `OPP_TOOLCHAIN_ROOT`,
`OPP_SRC`, `OPP_LIB`, `OPP_BUILD`, `OPP_LIBS`, `OPP_NED_PATH`, `OPP_SUMO_LAUNCHD`,
`OPP_LAUNCHD_PORT_PARAM`, `OPP_MODULES`, `OPP_CONSTRAINT`, `OPP_BUILD_CPUS`, `OPP_BUILD_MEM_PER_CPU`,
`OPP_TOOLCHAIN_TIME`, `OPP_BUILD_TIME`.

### python

| Target | Runs |
|---|---|
| `<path>.py [-- args]` | `python3 <path>.py args` from the project root |

With `PY_REQUIREMENTS` set, the script runs in a virtual environment built from that file on the
login node (compute nodes may have no internet access) and kept as `$WORK/<project>/venvs/<key>/`
for every later run with the same requirements. `out/pip_freeze.txt` records the installed versions.

Settings: `PY_MODULE`, `PY_INTERPRETER`, `PY_REQUIREMENTS`, `PY_CONSTRAINT`.

### A new adapter

`adapters/<name>/adapter.sh` (client side) defines `adapter_usage`, `adapter_supports`,
`adapter_check_target`, `adapter_vars`, `adapter_summary`, `adapter_constraint`,
`adapter_source_dir`, `adapter_prepare`, `adapter_probe_command`; `adapters/<name>/job.sh`
(node side) defines `adapter_job_prepare` and `adapter_job_run` (ending in `exec`), optionally
`adapter_job_diag` and `adapter_job_collect`. The python adapter is the smallest example. Add
its checks to `tests/run.sh`. [docs/new-adapter.md](docs/new-adapter.md) is the checklist for writing
one, with the traps met so far.

## Results

```
<project>/hpc_results/<tag>/
  kind              batch | session-run (a session itself is listed as session)
  submit.json       target, adapter and settings, resources, git commit, dirty flag, snapshot sha256,
                    content key, connector commit, remote path
  request.env       the run's variables as the job sees them (request.txt: the same, plain)
  git_status.txt    git status --porcelain at submit time
  src.patch         git diff HEAD --binary at submit time
  untracked.tar.gz  untracked (not ignored) files that were shipped
  jobid             SLURM job id (batch runs; finalize_jobid and tasks.txt for arrays)
  job.json          node, cpus, start/end, exit code, state (written by the run)
  STATUS            "COMPLETED 0" or "FAILED <code>" (written last)
  slurm-<id>.out    log of a batch run (slurm-<id>_<task>.out per array task, run.log for a session run)
  out/              the project's HPC_OUTPUT_DIRS, or out/task-<n>/ per array task
  out/mem.tsv       memory samples: epoch, process memory, usage with cache, peak (bytes), source,
                    CPU time (µs); out/task-<n>/mem.tsv per array task, mem.tsv in a session's folder
  .fetch_progress   state of the last fetch; .fetch_verified the files verified so far (size, mtime, path)
```

`hpc/hpc.sh fetch [tag] [--exclude-large] [--keep]` (also what `wait` and `session run` do, and the
dashboard's fetch button):

- **Batches and resume.** The cluster lists the run's files (size, mtime); files an earlier fetch
  already verified are skipped, the rest go in batches of about `HPC_FETCH_BATCH_MB` (2048), each
  retried up to `HPC_FETCH_RETRIES` (3) times. A dropped connection costs one batch: after
  `hpc/hpc.sh login`, the same `fetch` continues where it stopped.
- **Checksums.** Each batch is one tar stream. The login node computes its sha256 in a parallel
  connection, the client computes it between decompression and `tar -x`; both must match, and `tar`
  must succeed. The local copy is not read back (reads from a Windows drive through WSL run at about
  30 MB/s). Verified files are recorded in `<tag>/.fetch_verified`.
- **Compression.** With `HPC_FETCH_COMPRESS=auto`, each codec in `HPC_FETCH_CODECS` (`xz zstd gzip`)
  present on both sides compresses a 64 MiB sample on the login node (`HPC_FETCH_THREADS` threads,
  `nice`). The pipe overlaps compressing, transfer and decompressing, so the codec with the least
  `max(S/c, r·S/B, S/d)` is picked (size `S`, ratio `r`, speeds `c`, `d`, link rate `B` from the last
  fetch, else `HPC_FETCH_RATE_MBIT`). It is used if even the sum `S/c + r·S/B + S/d` beats `S/B`.
  `yes`/`no` force it; below `HPC_FETCH_COMPRESS_MIN_MB` (64) nothing is compressed. On ns-3 CSV
  output (login node, 8 threads): `xz -3` ratio 10.8 at 102 MB/s, `zstd -9` 10.3 at 510 MB/s,
  `zstd -3` 8.9 at 1.8 GB/s, `gzip -1` 6.1 at 144 MB/s; through a 5 MB/s link `xz -3` and `zstd -9`
  deliver about 54 and 51 MB/s of results, `zstd -3` 44, `gzip -1` 31.
- **Progress.** `<tag>/.fetch_progress` holds bytes on the wire, rate, expected total, batch and
  state; a terminal shows a progress line.
- **Remove on the cluster.** If the run had finished before the fetch (`STATUS` written, jobs left
  the queue) and every file is verified, exactly those files are deleted on the cluster (list kept
  in `.fetched/` there). `STATUS`, the SLURM logs, `src/` and `connector/` stay. One fetch per run at
  a time (`<tag>/.fetch.lock`). `--exclude-large` leaves the large files for a later fetch. `--keep`,
  or `HPC_FETCH_DELETE=no`, keeps everything (with `HPC_FETCH_DELETE=no`, a full fetch still deletes
  only the large files).

What is not fetched stays under `$WORK/<project>/jobs/<tag>/` until `$WORK` is purged (up to 8 weeks):

- `submit` and `session start` delete the large files of runs older than `HPC_KEEP_LARGE_DAYS` (14).
- `submit`, `session start` and `session run` refuse to start when the `$WORK` quota is fuller than
  `HPC_QUOTA_MAX_PCT` (90 %), and warn from 10 points below.
- `hpc/hpc.sh clean [--days N] [--dry-run]` does the same cleanup on demand; `--days 0` removes every
  large file on the cluster.

A large file deleted on the cluster and not fetched is gone. ns-3 builds and Python environments
are not cleaned automatically; remove `$WORK/<project>/builds/<key>` by hand when no longer needed.

`hpc/hpc.sh probe [--adapter NAME] [--cpus N --mem-per-cpu MB]` submits a tiny job that prints the
adapter's tool versions on a node and records the queue wait in `hpc_results/probes.tsv`.

## Provenance

To rebuild the exact code of a run:

```bash
git worktree add ../<project>-<tag> <git_commit from submit.json>
cd ../<project>-<tag>
git apply ../<project>/hpc_results/<tag>/src.patch
tar -xzf ../<project>/hpc_results/<tag>/untracked.tar.gz
```

The rebuilt tree, minus the project's `HPC_SHIP_EXCLUDE`, is what the run executed. The shipped tree
also carries `HPC_PROVENANCE_FILE` (tag, commit, dirty flag, snapshot hash, content key, connector
commit), so code running on the cluster can record its own provenance without `.git`. Name the tag
(and the commit, if clean) wherever a result is used: in a commit's `Tested:` trailer, a plot caption,
a paper's data note.

## Sizing a request

Measure, then size: run a short representative case, read its wall time and peak memory
(`job.json`, `out/mem.tsv`, `sacct -j <id> -o Elapsed,MaxRSS`, ns3's `out/time.txt`), and scale. Record the
measurements where the project's users will find them (cacc-sim: `hpc/README.md`, "Sizing a request").
General rules from the measurements so far:

- **Add a margin of at least 30 %.** The node type is not selectable, and the older Intel `g` nodes
  are slower than the AMD `n` nodes.
- **Several long runs belong in separate batch jobs (or an array), not one session.** They then run in
  parallel on different nodes; a session serves them one after the other.
- **Request the memory a run needs**, even where the limit is not enforced, so that SLURM does not pack
  other jobs onto the same memory.
- **Queue wait** ranged from seconds to about 1.5 h for 8 to 16 cores in October 2026. A generous
  `--time` is not rejected, but it can wait longer for a free slot.

## Dashboard

```bash
hpc/hpc.sh dashboard [--port 8765] [--no-open] [more project roots...]
```

A local web page on `127.0.0.1` with the state of every connected project: running runs (progress
with ETA, start time, total CPUs in use, slowest versus fastest task of an array, log age, memory
with a curve; the tasks of an array; output and cancel per run and task; build jobs of ns-3 and OMNeT++ projects and toolchains as `build` with their last log
line, probes as `probe`), downloads (bytes, rate, start and ETA or finish time, compression, checksum and
cleanup phase) with a fetch button, local runs (submitted, finished and fetched times), cluster
quota, nodes (those running your jobs are ringed) and queue, and the history of finished jobs (from
`sacct`, kept in `dashboard/data/history.json`) with wall time, CPU efficiency and peak memory
against the request, each chart with a short explanation. Python 3 standard library only; the page
loads nothing from outside.

![Running runs and downloads (demo data)](docs/dashboard-runs.png)

![Cluster nodes, quota and job history (demo data)](docs/dashboard-cluster.png)

Both screenshots show `dashboard/demo.json`, fictitious data.

- The command prints a URL with a one-time token; open it (VS Code forwards the port from the Docker
  sandbox). Other local users and other sites cannot use the server: it checks the token cookie,
  the `Host` header and a CSRF header. A port forward must keep the port number (VS Code does by
  default), or the `Host` check refuses the page.
- **Login.** When no SSH master is open, the page asks for the cluster password and opens the same
  master as `hpc/hpc.sh login` (through `SSH_ASKPASS` and a one-shot FIFO; the password is never
  written to disk, a log, a command line or the environment). The CLI and the page share that
  connection, in both directions.
- The page polls the cluster every 30 s only while it is open, with one SSH call
  (`hpc/hpc.sh overview`, JSON from `slurm/overview.py` on the login node).
- Downloads and local runs come from the `hpc_results/` of the projects the server was started with:
  the one whose stub started it, plus `HPC_DASHBOARD_PROJECTS` in `hpc.local.conf` or the arguments.
  A fetch made in another project does not appear. Running jobs, nodes and history cover all of the
  user's jobs.
- **Memory** comes from `mem.tsv`, which every job writes every `HPC_MEM_INTERVAL` seconds (30; `0`:
  off) from its cgroup (process memory without page cache, usage, peak), or from the RSS of its
  process tree where no cgroup is readable; else `sstat` gives the peak only. Current and peak shown
  are process memory; the cgroup peak (with cache) stays in column 4 of `mem.tsv`. On a run card,
  "requested" is the per-task limit for an array, "largest task now" and "highest peak" are per task,
  and "all N running tasks together" is the current sum. The curve follows the task furthest along.
- **Times.** A run's start is derived from its elapsed time (for an array, the longest-running task).
  The ETA of an array comes from the tasks' progress and the mean time of finished ones. "Finished" of
  a local run is the mtime of its `STATUS` file, "Fetched" the end of its last completed fetch.
- **Tasks.** An array card expands to its tasks (at most 300, running ones first), each with state,
  arguments, progress, time left and its own output and cancel buttons.
- **Output** shows the end of a run's or task's log in a terminal-style window and, for a run that had a
  preparation job, its build log. A running one is read again every 5 s (one `hpc.sh log` call each) while
  the window is open, visible and scrolled to the end. A finished run that was fetched is read from
  `hpc_results/`.
- **Cancel** (queued or running batch and array runs with a local record, and their tasks) asks for
  confirmation and calls `hpc.sh cancel`; the page shows "cancel requested" until the job has left the queue.
- **CPU efficiency** is `TotalCPU / (elapsed × CPUs)` from `mem.tsv`; the overall figure weights each
  job by its reserved core-hours.
- `python3 dashboard/server.py --demo dashboard/demo.json --connector . --project .` shows fictitious
  data without a cluster; the output window shows `dashboard/demo.log`, and cancel is refused.

## Use from scripts and agents

- Every command fails fast instead of prompting: no open SSH connection gives
  `run 'hpc/hpc.sh login' first`, never a password prompt that hangs.
- `submit --wait`, `wait` and `session run` exit `0` on success, `1` on failure, and `3` if the
  connection is lost while waiting (then `login` and `wait <tag>` again). Run them in the background
  and react to the exit.
- Without a tag argument, commands use the most recent run.
- Agents never type a password. If the connection is down, they stop and ask the human to run
  `hpc/hpc.sh login`.

## Docker sandbox

The sandbox mounts this repository at the same path as on the host
(`/mnt/c/Users/<you>/Documents/hpc-connector`), so a project's stub finds it there. The firewall
allows `hpclogin.rz.tuhh.de`; if it was added after the container started, refresh it inside the
container with `sudo init-firewall.sh`. Then, with the VPN up on the host, run `hpc/hpc.sh login` in a
VS Code terminal inside the container and type your password. The agent then uses that connection
without ever seeing a credential; it expires on its own.

## Good to know about the cluster

- **`$HOME` and `$PERM` are read-only on compute nodes.** Runs work in `$SCRATCH` (node-local) and
  store results on `$WORK`. Do not point `HPC_REMOTE_ROOT` at `$HOME`.
- **`$SCRATCH` (`/usertemp`) is a local disk of each compute node** and cannot be seen from the login
  node. To copy files out of a running job by hand, run a step inside it from the login node:
  `srun --jobid=<jobid> --overlap -n1 -c1 --mem=2G cp -a <run dir>/<folder> <dest on $WORK>`. The run
  dir is printed in the first `[job]` line of the job's log.
- **Node selection by exclusion is rejected**, and nodes carry no CPU feature tags; only `OS8`/`OS9`
  can be requested ([FACTS.md](FACTS.md)).
- **The login node is not for runs** ([FACTS.md](FACTS.md)).
- **SLURM mail goes to TUHH addresses only.**
- **A VPN drop closes the SSH connection.** Run `hpc/hpc.sh login` again. Runs on the cluster are not
  affected; `hpc/hpc.sh wait <tag>` picks them up again.

## Verification status

What has run on the cluster and what has not, so nobody mistakes the one for the other:

Run tags, job numbers and node names of these checks are kept in the gitignored `FACTS.local.md`
of a clone that has one (see AGENTS.md), not here.

- **matlab adapter**, verified: a batch job (4 workers, 8.7 min) and a warm session (ready after
  108 s) with `session exec` and `session run`. Batch and session `-result.mat` agree in every leaf
  except the stored `RandStream` objects ([FACTS.md](FACTS.md)).
- **ns3 adapter**, verified: a `:build` job (gcc 11.5.0, cmake 3.31.8, configure 16 s, build 115 s,
  test suites PASS); a program run reused that build (no upload, no build job) and returned its
  output files. Arrays verified with the python adapter at first, later with ns-3 arrays (below).
- **python adapter**, verified without a virtual environment: a 2-task array (cluster `python3`
  3.9.25), finalize job wrote `COMPLETED 0`; both tasks' output equals the local output byte for
  byte. Building a virtual environment (`PY_REQUIREMENTS`) is not verified.

- **omnetpp adapter**, verified with OMNeT++ 6.5.0, INET 4.7.0, Veins 5.4 (`veins_inet`), Plexe 3.2 and
  SUMO 1.28.0, all on OS9 nodes: a toolchain build (3 min on an AMD `n` node, about 6 min on an Intel `g`
  node, 2.8 GB) and its reuse by later runs, the project build of a C++ module against INET, a run of that
  module, the `veins_inet` example with `--sumo-launchd yes` (3 vehicles), the Plexe platooning example
  (8 vehicles) and a 2-task Plexe array. A run that attached to a project build already queued by another
  submit, and the rebuild of only the missing parts of a toolchain, ran too. Not verified: `OPP_BUILD`,
  `OPP_LIBS`, `OPP_MODULES`, a toolchain without Veins, a toolchain rebuilt after a `$WORK` purge, and
  arrays with `--sumo-launchd yes` on a shared node.
  Simu5G 1.9.0 (`OPP_SIMU5G`) and the shared download step `fetch.sh`: a toolchain build with it, and the project
  build and arrays of 4 to 50 tasks of a project that uses INET, Veins, Plexe and Simu5G together, with SUMO
  started by Veins. `log --prepare` and the build errors shown for a failed run were used on real failures.

- **`status` progress**, verified against the live queue: a 100-task ns-3 array (`\r` progress
  lines, no pattern recorded) and MATLAB batch jobs (pattern, `\b` progress lines). Sessions only in
  `tests/run.sh`.
- **Progress of simulated time** (OMNeT++ event lines), **task lists, output window, cancel from the
  dashboard and `log --lines`**: `status`, the server's overview and its run, task and build logs ran against
  the live queue with OMNeT++ arrays of up to 10 tasks and several hours. The progress rule was compared with two
  logs of finished runs cut at earlier points. The page itself ran only with the demo data, and cancel from
  the dashboard only in tests with a fake `hpc.sh` (`hpc.sh cancel --task` ran on the cluster).

- **Dashboard, memory sampler, batched fetch, compression and verified cleanup**, verified through
  ns-3 and MATLAB projects, all jobs on OS9 nodes:
  - an 8-task ns-3 array: the live array card, the cgroup v2 `mem.tsv` with CPU time, an
    xz-compressed fetch (181 MiB tree, 17.6 MiB on the wire, sample ratio 0.092), cleanup on the
    cluster, and history usage filled from `mem.tsv`.
  - further ns-3 runs: uncompressed batched fetch and cleanup, and the final fetch code (remote
    `pipefail`, size check, finished check, symbolic links).
  - a MATLAB batch job (4 workers): ship guard, `mem.tsv` (peak 11.1 GiB process memory), fetch and
    cleanup.
  - the Fetch button of the page.
  - `slurm/overview.py` on the login node (nodes, queue, quota, `sacct` history).

  Not verified on the cluster: build and probe jobs named in the overview (only in `tests/run.sh`),
  the memory source on OS8 nodes, a session's `mem.tsv`, the browser
  login through `SSH_ASKPASS`, a fetch large enough to record `.fetch_rate` (over 50 MiB on the
  wire), and gzip or zstd chosen on real results.

Update this section as each one is verified; record the run's tag in `FACTS.local.md`.

## Files

| File | Role |
|---|---|
| `hpc.sh` | the client: everything a project's stub calls |
| `hpc.conf.example` | shared defaults; personal values go into `hpc.local.conf` |
| `slurm/job.sbatch` | SLURM script of one run or array task, for every adapter |
| `slurm/finalize.sh` | STATUS and `tasks.tsv` of an array run |
| `slurm/progress.sh` | progress of the queued runs, run on the login node by `status` |
| `slurm/overview.py` | JSON of runs, memory, nodes, queue, quota and job history, run on the login node by `overview` |
| `slurm/memsample.sh` | memory sampler of a job (`mem.tsv`), sourced by the job and session scripts |
| `dashboard/server.py`, `askpass.sh`, `index.html` | the local dashboard: server, login helper, page |
| `dashboard/demo.json`, `demo.log` | fictitious data for `server.py --demo` |
| `docs/dashboard-*.png` | screenshots of the page with the demo data |
| `adapters/<name>/adapter.sh` | client side of an adapter: targets, settings, preparation |
| `adapters/<name>/job.sh` | node side of an adapter: prepare and run inside the job |
| `adapters/matlab/hpc_entry.m`, `hpc_session.m`, `session.sbatch` | MATLAB batch entry point and warm session |
| `adapters/ns3/build.sh` | build job of an ns-3 tree |
| `adapters/omnetpp/fetch.sh` | downloads the toolchain's sources and SUMO (login node, or a container build) |
| `adapters/omnetpp/toolchain.sh`, `build.sh` | build jobs of the shared OMNeT++ toolchain and of a project |
| `docs/new-adapter.md` | how to write an adapter: interface, checklist, traps |
| `templates/hpc.sh`, `templates/project.conf.example` | what a project copies into its `hpc/` folder |
| `ssh_known_hosts` | RZ SSH host certificate authority |
| `tests/run.sh` | local tests: client dry runs, emulated jobs, fetch through a fake ssh, overview, dashboard (`tests/dashboard_test.py`); no cluster needed |

Rules for changing this repository: [CONTRIBUTING.md](CONTRIBUTING.md) (policy) and
[AGENTS.md](AGENTS.md) (operational rules, also for AI agents). Traps that already cost effort:
[FACTS.md](FACTS.md).
