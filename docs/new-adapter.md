# Writing a new adapter

How to add support for another language or simulator (`adapters/<name>/`), for humans and agents.
The python adapter is the smallest example, ns3 shows a cached build, omnetpp a shared toolchain plus
a per-project build. Read `AGENTS.md` and `FACTS.md` first; this file holds what is specific to
adapters.

## Interface

Client side, `adapters/<name>/adapter.sh`, sourced by `hpc.sh` after the configuration files:

| Function | Called | Does |
|---|---|---|
| settings `: "${X:=default}"` | on load | defaults; `project.conf` and `hpc.local.conf` set them before, so they win over the environment |
| `adapter_usage` | `help` | targets, options, typical sizes |
| `adapter_supports <feature>` | submit, session | `array`, `session` |
| `adapter_check_target <mode>` | submit | validate `HPC_TARGET`, consume `ADAPTER_OPTS`, set `HPC_TARGET_KIND`, `HPC_RUN_NAME`; `die` on anything wrong. Runs before anything is shipped |
| `adapter_vars` | submit | names of the variables the job needs; written to `request.env` |
| `adapter_summary` | submit | one line for `submit.json` and the dry-run message |
| `adapter_constraint` | submit, probe | `sbatch --constraint` |
| `adapter_source_dir <root>` | submit | where the snapshot goes: `<root>/jobs/$TAG/src`, or a shared build folder keyed by `content_key` |
| `adapter_prepare <root> <jobdir> <srcdir>` | submit, after upload | login-node work and build jobs; prints the job id the run depends on, or nothing |
| `adapter_probe_command` | probe | shell command printing tool versions on a node |

Node side, `adapters/<name>/job.sh`, sourced by `slurm/job.sbatch` (`set -uo pipefail`, cwd `$run_dir`):
`adapter_job_prepare` (environment, copy of `$src`, may append to `HPC_ARGS`), `adapter_job_run`
(runs in a background subshell, ends in `exec`), optionally `adapter_job_diag <dir>` (failed runs) and
`adapter_job_collect <out>` (every exit; stop helpers here, copy extra records).

Also: map the target's file extension in `choose_adapter` (`hpc.sh`) if it has one, document the adapter
in README.md ("Adapters", "Files", "Verification status"), add a commented example to
`templates/project.conf.example`.

## Checklist

1. Read the closest existing adapter end to end, and `submit` in `hpc.sh` (the order: check target,
   snapshot, `adapter_source_dir`, upload, `write_request`, `adapter_prepare`, sbatch).
2. Find out what the cluster has before designing: `hpc/hpc.sh probe --adapter <name>` with a probe
   command for the tools you need, and a look at the login node (OS, internet access, tools). Compute
   nodes may have no internet; the login node has.
3. Write the client side, then dry runs (`submit ... --dry-run`) on a throwaway project in the scratch
   area, never inside this repository. Read `request.txt` and `request.env` of the dry run.
4. Add checks to `tests/run.sh`: client dry runs (target accepted/rejected, request content, keys) and
   node-side emulation with fake tools (see the ns3 and omnetpp blocks). `bash tests/run.sh` must pass.
5. On the cluster: `:build` (or equivalent) first, then one short run, then a 2-task array, each with
   `--wait` and small resources. Record the tags in `FACTS.local.md`, update "Verification status".

## Traps already met

- **`adapter_source_dir` runs in a command substitution.** Variables it sets are lost. Compute values
  the job needs in `adapter_check_target` (which runs in the main shell) or record them on the cluster
  in `adapter_prepare` (omnetpp writes the toolchain path to `<srcdir>/.hpc_toolchain`).
- **Only `adapter_vars` reach the job.** `HPC_PROJECT`, `PROJECT_ROOT` and other client variables are
  not in `request.env`; resolve defaults that depend on them on the client (omnetpp: `OPP_LIB`).
- **`adapter_prepare`'s stdout is the job id** (`| tail -n 1`). Everything else goes to stderr.
- **Concurrent submits.** Two submits can prepare the same build. Use the `.hpc_building` marker with
  the job id, check it with `squeue`, and take `flock` around downloads on the login node.
- **Build markers.** `.hpc_built` on success, `.hpc_build_failed` on failure (EXIT trap), `.hpc_building`
  holds the job id. The dashboard (`slurm/overview.py`) shows a job as a build when its folder's
  `.hpc_building` names it, and shows the last line of `build-<jobid>.out`; keep these names.
- **Cache keys.** Include every setting that changes the build, and the hash of the build script itself,
  so a changed recipe does not reuse an old build.
- **`$WORK` is purged** (up to 8 weeks). A marker can outlive the files it vouches for; list the files a
  run needs and check them before reuse (omnetpp `files.txt`).
- **Builds on compute nodes, with the run's constraint.** `$HOME` and `$PERM` are read-only there, and
  binaries depend on the OS (OS8 vs OS9) they were built on. The login node is for downloads only.
- **Third-party environment scripts under `set -u`.** OMNeT++'s `setenv` and similar read unset
  variables; wrap them (`set +u; source ...; set -u`).
- **Ports.** Several tasks share a node; a helper that listens on a fixed port collides. Pick a free port
  per task and pass it to the program. Wait for the listener through `/proc/net/tcp`, not by
  connecting, which a server may count as a client.
- **Background helpers** started in `adapter_job_prepare` must be stopped in `adapter_job_collect`;
  `finish` only stops the program itself.
- **Tests.** `project.conf` overrides the environment (`:=` defaults), so test a setting through the
  fixture's `hpc/hpc.local.conf`, not `VAR=x stub ...`. `pgrep -f "<path>"` inside `bash -c "..."`
  matches its own shell; use `[x]`-style patterns.
- **Waiting from an agent.** Killing a waiting client (`timeout`) does not cancel its job: check
  `squeue` and cancel what you orphaned. Do not pipe `--wait` output through `tail` in a background
  task you need to read early; it prints nothing until the end.
