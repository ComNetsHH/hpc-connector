# hpc-connector

Bash client and SLURM scripts that run a project's code (MATLAB/Simulink, ns-3, OMNeT++, Python) on the TUHH HPC
cluster and copy the results back. GPLv3, TUHH ComNets. Used by cacc-sim, ns-3 and other research
repositories through a stub `hpc/hpc.sh` in each of them.

This file instructs AI coding agents (Claude Code, GitHub Copilot, Cursor, and others) working on this
repository. Read it before generating code, commits, or merge requests. The policy behind it, written
for the humans who contribute, is in [CONTRIBUTING.md](CONTRIBUTING.md). How the client is used is in
[README.md](README.md).

@FACTS.md

Verified facts and findings live in `FACTS.md`. Read it before starting work and prefer it over
re-deriving. Add to it only when a run or probe settles something the code does not state plainly and
the entry meets the bar in the file's header.

`FACTS.local.md` (gitignored, optional) holds what this public repository does not: job numbers, run
tags, node names, and records in the projects that use the connector. If it exists, read it too. A new
fact goes into `FACTS.md` with a general verification line ("a build job on an OS9 node"), and its job
numbers and tags into `FACTS.local.md`; without the local file, leave them out. Never commit them, nor
anything about the cluster's security or resource limits beyond what the RZ publishes.

## Contribution policy

### What the agent must always do

- Follow [CONTRIBUTING.md](CONTRIBUTING.md) and every section of this file.
- Tell the contributor, before acting, when a requested action would break a rule here or in
  `CONTRIBUTING.md`. Name the rule and what to do instead. Do not proceed silently.
- Add an `Assisted-by: AGENT_NAME:MODEL_VERSION` trailer to every commit with AI-assisted content, and a
  `Tested:` trailer to every commit touching code (`*.sh`, `*.sbatch`, `*.m`, `*.py`); see [Commits](#commits).
- Keep each change to one concern; warn when a change grows past ~5 files or ~400 changed lines and
  propose a split.
- Keep the client language-agnostic: anything specific to MATLAB, ns-3, OMNeT++ or Python belongs in
  `adapters/<name>/`, anything specific to one project in that project's `hpc/project.conf`.
- Keep the stub interface stable (`templates/hpc.sh`: `--project`, `--stub-dir`, then the command). Every
  project carries a copy; a change there means updating every copy, so it needs the maintainer.
- Keep [README.md](README.md), "Verification status", true: a feature that has not run on the cluster
  is listed as not verified there.

### What the agent must never do

- Push, open merge requests, or post review comments on its own. A human reviews and triggers each of
  these.
- Type, store or ask for a password or other credential. `hpc.sh login` is run by the human; if the
  connection is down, stop and ask.
- Submit cluster jobs beyond what the task needs, or delete anything on the cluster (`clean`,
  `rm` under `$WORK`) without being asked.
- Claim a run, a cluster result, or a test outcome that did not happen.

## Code quality and cleanup

The committer reviews the full diff; a change the committer cannot explain line by line is not
committed. These rules apply to hand-written code equally.

- Remove before committing: dead code, debug `echo`/`set -x`, commented-out blocks, hardcoded personal
  paths or user names, unrelated reformatting.
- Comments say what code does and why, never the process ("changed X", "fixed per review", dates,
  agent names). Match the comment density of the surrounding file.
- Bash: `set -euo pipefail` in the client; quote every expansion; values that reach a remote shell go
  through `printf %q` (`q()`), values that reach MATLAB are validated against a plain character set.
  Run `bash -n` on every changed script; `shellcheck` where available.
- Whatever runs on the cluster must work with the cluster's bash and coreutils (RHEL 8/9 class); do not
  rely on tools that are only in WSL or the sandbox.
- Reuse: a new adapter follows the function interface in README.md, "A new adapter"; shared logic goes
  into `hpc.sh` or `slurm/job.sbatch`, not into each adapter.

## Executed, not just written

- Every code change passes `bash tests/run.sh` (WSL, the sandbox or Linux; no cluster needed), and
  new behavior comes with a check there.
- A change to what runs on the cluster (`slurm/`, `adapters/*/job.sh`, `build.sh`, `session.sbatch`,
  the `.m` files) is also run on the cluster before it is called done: a short submit with `--wait`
  through a project's stub, named by its tag in the `Tested:` trailer. Without a cluster run, write
  `Tested: local: tests/run.sh` and say in the body that the cluster run is open.

## Workflow

1. Read this file, `FACTS.md` and, if present, `FACTS.local.md`. State the scope of the change in one sentence.
2. Make a minimal diff. Reuse existing code.
3. Run a cleanup pass against [Code quality and cleanup](#code-quality-and-cleanup).
4. Run `bash tests/run.sh`; for cluster-side changes also a short cluster run.
5. Update README.md (commands, settings, verification status) and `FACTS.md` where the change touches
   them (run tags and job numbers into `FACTS.local.md`), and every project copy of the stub if `templates/hpc.sh` changed.
6. Commit in the format below, one concern per commit.
7. Hand the commit to the contributor for review. The contributor pushes.

## Commits

[Conventional Commits](https://www.conventionalcommits.org), subject in the imperative:

```
<type>(<scope>): <short description>

[optional body: why, not what]

Tested: <local: tests/run.sh | hpc <TAG>: <what ran> | none>
Assisted-by: AGENT_NAME:MODEL_VERSION
```

Types: `feat`, `fix`, `refactor`, `perf`, `test`, `docs`, `chore`, `build`.
Scopes: `client`, `slurm`, `matlab`, `ns3`, `omnetpp`, `python`, `templates`, `tests`, `docs`.

- `Tested:` is required when code files are staged and may appear more than once. `none` is a
  legitimate value; a claimed run that did not happen is not.
- `Assisted-by:` replaces `Co-Authored-By:` for AI tools, e.g. `Assisted-by: ClaudeCode:claude-opus-5-5`,
  with the model the session actually runs. A commit an agent makes always carries it.
- For Claude Code the trailer is added by `.githooks/prepare-commit-msg`, with the model read from the
  session transcript (the subagent's own for a subagent commit); the agent writes nothing for it. The empty
  `"attribution"` in `.claude/settings.json` only switches off Claude Code's `Co-Authored-By:` line and PR
  footer, which this project forbids, and does not conflict with the trailer. Other agents write the trailer
  themselves. `commit-msg` rejects a commit made from an agent session (`CLAUDECODE` or `AI_AGENT` set)
  without one; if it does for Claude Code, add the trailer by hand as its message says.

`.githooks/commit-msg` checks the trailers, `.githooks/prepare-commit-msg` adds `Assisted-by:` for Claude
Code. Enable both once per clone with the relative path
`git config core.hooksPath .githooks` (an absolute WSL path disables it for Windows git).

## Layout

- `hpc.sh`: the client. `hpc.conf.example`: defaults; `hpc.local.conf`: personal (gitignored).
- `slurm/`: generic job and array finalize scripts. `adapters/<name>/`: language-specific parts.
- `templates/`: the stub and `project.conf` a project copies. `tests/run.sh`: local tests.
- `docs/new-adapter.md`: interface, checklist and known traps for writing an adapter; read it before
  adding or changing one.

## Never touch

- `hpc.local.conf` of the contributor (personal settings) and any project's `hpc_results/`.
- Results, builds and environments on the cluster (`$WORK/<project>/...`), unless asked.
