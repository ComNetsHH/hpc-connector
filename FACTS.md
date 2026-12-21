# Verified facts and findings

A curated trap list, not a lab notebook or changelog. An entry earns its place only if it is hard to
reconstruct and would burn real effort again if lost: non-obvious semantics, gotchas that fail
silently, or genuine open discrepancies left unresolved on purpose. Routine run completions and
anything trivially rederived by reading or running the code once belong in a commit message, not here.

Rules for this file:

- Do not add a fact you have not verified. Record the verification alongside it.
- Do not restate what the code says plainly, or what belongs in a commit message.
- When a finding is disproved, correct or delete the entry. Never append a contradiction.
- Whenever work touches an area an entry describes, check the entry is still true; fix or delete it
  on the spot if not.

Each entry says how it was verified. Job numbers, run tags, node names and records in the projects that
use the connector are not kept here but in the gitignored `FACTS.local.md` of a clone that has one
(see AGENTS.md); the entries hold without it.

---

## SSH and the Windows host

### Git Bash's ssh cannot use a ControlMaster, and `-O check` hides that

Under Git for Windows, `ssh -M` opens the master and `ssh -O check` reports "Master running", but every
session through it fails with `mm_send_fd: sendmsg(2): Connection reset by peer` (or
`mux_client_request_session: read from master failed`): MSYS cannot pass file descriptors over the
control socket. The client then falls back to normal authentication, which under `BatchMode=yes` is a
bare "Permission denied". So `-O check` is not proof the master is usable on Windows. `hpc.sh`
re-executes itself in WSL when started from Git Bash, where OpenSSH multiplexing works.
**Verified** by two consecutive failed `ssh ... true` calls while `-O check` returned 0 (OpenSSH
10.5p1, Git for Windows), and by the same tree working from WSL.

### Git for Windows prints `C:/...` paths, WSL needs `/mnt/c/...`

`git rev-parse --show-toplevel` under Git Bash returns `C:/Users/...`, not `/c/Users/...`. A path handed
from Git Bash to WSL must be converted in both forms, or the WSL side fails with
`cd: C:/Users/...: No such file or directory`. `hpc.sh` converts every argument of the form `/x/...` or
`X:/...` before it re-executes in WSL.
**Verified** by the first dry run through the cacc-sim stub, which failed this way before the conversion.

### `core.autocrlf` lives in the Windows system gitconfig only: WSL and the sandbox disagree

`core.autocrlf=true` came from `C:/Program Files/Git/etc/gitconfig`, which WSL git and the sandbox never
read. On the same working tree of cacc-sim, Windows git listed 21 changed files and WSL git 130, almost
all of them whole-file CRLF diffs. That silently fills `src.patch` and the dirty flag of every submit made
from WSL or the sandbox. Fix per clone: `git config core.autocrlf true` (in `.git/config`, which is not
versioned, so a fresh clone has the trap again). This repository avoids it for its own files with
`.gitattributes` (`eol=lf`), because its scripts run in Linux shells.
**Verified** with `git status --porcelain | wc -l` on both sides, before and after.

## Cluster policy

### TUHH SLURM rejects `--exclude`, and nodes carry no CPU feature tags

`sbatch --exclude=...` fails at submit with `sbatch: error: Please specify the ressources you need and
don't use 'excluded_nodes'` (a submit filter, by RZ policy). `sinfo -o '%f'` shows only rack and OS8/OS9
features, so `--constraint` cannot pick a CPU type either. Jobs land wherever the requested resources fit,
including the older Intel E5 `g` nodes. Do not add node steering; inflating resources so that only the
AMD `n` nodes fit would only work around the same policy.
**Verified** by two rejected submits and `sinfo`.

### OS8 nodes have gcc 8.5, too old for ns-3

ns-3's configure stops on OS8 nodes with `GNU 8.5.0 compiler is below the minimum required version
11.0.0`; OS9 nodes have gcc 11.5.0 and cmake 3.31.8 without loading a module. Without a constraint a
build lands on either. The ns3 adapter therefore defaults to `NS3_CONSTRAINT=OS9`, for the build and the
runs (the binaries link against the OS9 runtime).
**Verified:** a build job on an OS8 node failed configure; two build jobs on OS9 nodes built.

### Running MATLAB on the login node is not viable

A Simulink probe run on the login node with a 4-worker pool hung over 20 minutes in "Preparing Simulink
workspaces" (22 s on a compute node). Cause not found; the mode was removed from the client instead of
investigated further. The python adapter uses the login node only to build virtual
environments (`pip install`), not to run.

### sacct has no job steps here: no MaxRSS, no TotalCPU, and `squeue %m` is ambiguous

The TUHH slurmdbd stores no job steps (`sacct -j <id>` lists the job only, no `.batch`/`.extern`),
although `JobAcctGatherType=jobacct_gather/linux` is set. `MaxRSS` is empty and `TotalCPU` is
`00:00:00` for every job, so neither memory nor CPU efficiency can be read back from SLURM.
`slurm/memsample.sh` therefore samples the job's cgroup into `mem.tsv` (memory and CPU time), and the
dashboard takes both from there. Separately, `squeue -o %m` prints the per-CPU value for
`--mem-per-cpu` jobs and the per-node value for `--mem` jobs, both as plain `4000M`/`500M`;
`squeue -O tres-alloc` (`mem=`) gives the job's total, also while pending.
**Verified:** `sacct -j` on two jobs, `scontrol show config`; `squeue %m` against `scontrol show job`
(`MinMemoryCPU` vs `MinMemoryNode`) for an array and its finalize job.

## Runs

### A warm MATLAB session reproduces batch-job results, and is where the speed is

`adapters/matlab/hpc_session.m` resets between runs (bdclose, base workspace and `clear functions` on
client and every worker, work folder replaced by the run's snapshot; pool and on-disk Simulink cache
kept). Verified on a Simulink probe model, `Repeat = 3`: every leaf of the result from a batch job and
from three session runs (one cold, two warm) is identical; the only differing field is the stored
`RandStream` object. Same node, 4 workers: `parsim` took 283 s in a batch job and 29 s
in a warm session, so the batch cost is cold start, not simulation. If a change makes session results
diverge from batch results, suspect state the reset does not cover (persistent variables in class
definitions, globals, loaded libraries) before suspecting the model.
**Verified** with the client before it became this repository, and again with this connector: a batch
run against a session run of the same probe (both 4 workers), every leaf of the result file equal
except the three `RandStream` objects (leaf-by-leaf `isequaln` in host MATLAB).

### Session state is per checkout: a git worktree does not see a running session

`hpc.sh` keeps the session handle in `<checkout>/hpc_results/.session`, so a session started from the
main checkout is invisible from a `git worktree` or a second clone of the same repository: `session
exec` there reports "no session", and the natural reaction, `session start`, queues a second SLURM job
while the first one idles until its `--idle` stop. Seen with four parallel agents in worktrees: one
session was running while three of them got "no session" and each started another. Run all session work from one checkout, or `submit` batch jobs from the worktrees.

### A program that opens its output files after the run aborts at the very end if their folder is missing

An ns-3 scenario writes to a path relative to its working directory and opens
the files only after `Simulator::Run()`; a missing folder aborts the run (exit 134) after the full
simulation. A whole first array (420 tasks, 46.3 CPU-h) was lost this way. `slurm/job.sbatch` now
creates every `HPC_OUTPUT_DIRS` entry in the run folder before the program starts, which covers paths
listed there; a program that writes elsewhere must create its own folders. Prove the output path with
one short task before an array.
**Verified:** three lost SLURM arrays; the folder creation by `tests/run.sh` ("ns3 job:
program binary (not tests) ran in the run folder").

### Through the VPN the compression ratio decides the codec, not its speed

Results come back at about 2.3 to 5.2 MB/s. Measured on ns-3 CSV output on the login node (8 threads,
`nice`): `xz -3` ratio 10.8 at 102 MB/s, `zstd -9` 10.3 at 510 MB/s, `zstd -3` 8.9 at 1.8 GB/s,
`gzip -1` 6.1 at 144 MB/s; locally `xz -dc -T16` unpacks 570 to 680 MB/s if the stream was compressed
with `-T` (several blocks), 99 MB/s if not. In a pipe the slowest stage sets the rate, so `xz -3`
delivers about 54 MB/s of results and `zstd -3` only 44: summing the stage times (compress + transfer
+ decompress) picks `zstd -3`, which is wrong on this link. `xz -6` (ratio 14.9) is limited by its
25 MB/s compression. A plain `tar` stream of 63 GB took over 9 h and could not resume after a drop
at 6.5 h; `fetch` therefore moves verified batches and picks the codec by the slowest stage.
**Verified:** measured transfers through the VPN (link rates, plain stream), a codec run on the login
node on the output of an ns-3 array (codecs), a local run on the fetched copy of the same array
(decompression).

## OMNeT++ toolchain

### SUMO 1.29.0 starves Veins 5.4 of vehicles, and the run still succeeds

Veins discovers vehicles only through a vehicle-domain subscription to `ID_LIST` with an empty object
id. SUMO 1.29.0 accepts that subscription and then returns no results for it, while
`traci.vehicle.getIDList()` lists the vehicles; SUMO 1.28.0 returns them. With 1.29.0 a Veins or Plexe
simulation runs to its time limit without a single vehicle module, exits 0, and the only hint is
OMNeT++'s warning that the `*.node[*]` configuration entries had no effect (and results without any
`node[...]` scalars). Use SUMO 1.28.0 with Veins 5.4 until a Veins release handles 1.29. After any SUMO
or Veins version change, check that a short run produces `node[...]` results.
**Verified** with SUMO's Python TraCI client replicating Veins 5.4's subscriptions on the `veins_inet`
example scenario, against the `eclipse-sumo` wheels 1.29.0.1 and 1.28.0 (same TraCI API 22), and by a
`veins_inet` and a Plexe run with 1.29.0.1 that completed without vehicle modules.

### Plexe's configure drops the Veins flags for a Veins version it does not list

Plexe 3.2 lists Veins 5.1 to 5.3.1. For Veins 5.4 its configure prints "Unsupported Veins Version" and
continues, but it adds the Veins `-I`, `-L` and `-l` flags only for listed versions, so the build fails
later with `veins/modules/mobility/traci/TraCIScenarioManager.h: No such file or directory`.
`adapters/omnetpp/toolchain.sh` appends the configured Veins version to Plexe's list before configure.
**Verified** by a toolchain build that failed this way and the same build with the list extended.
