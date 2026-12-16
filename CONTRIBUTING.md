# Contributing to hpc-connector

hpc-connector runs the simulations behind papers and theses at TUHH ComNets. Its records (what code ran,
where, with which settings) are part of those results' provenance, so a change here has to keep every
run traceable. Contributors are the maintainer, co-authors, and students whose projects use it.

This document is the policy, written for people. The operational rules that implement it (commit
format, code quality, workflow) are in [AGENTS.md](AGENTS.md). They apply to hand-written changes as
much as to AI-assisted ones; read both before your first commit.

## AI-assisted contributions

### Disclosure

Every commit containing AI-assisted code, documentation, or tests carries an `Assisted-by:` trailer
naming the tool and model:

```
Assisted-by: ClaudeCode:claude-opus-5-5
Assisted-by: Copilot:gpt-4o
```

Editors, linters and shellcheck are not listed. A merge request containing AI-assisted content says so
in its description, along with how the tool was used. `Co-Authored-By:` is not used for AI tools:
authorship implies accountability, and that stays with the human.

### Author accountability

You are the author of every line you commit, whoever typed it. You must be able to explain, defend, and
modify it. For a tool that decides what runs on a shared cluster and what is recorded about it, that
includes knowing what each command does on the cluster and what it costs.

### No autonomous actions

Agents do not push, open merge requests, post review comments, enter credentials, or delete results,
builds or environments on the cluster on their own. A human reviews and triggers each of these.

### Shared resources

The cluster is shared with the whole university. Request what a run needs (measured, plus a margin),
do not keep sessions or jobs alive without work, and do not work around RZ policy (see `FACTS.md`).

### Licensing

The code base is GPLv3 ([COPYING](COPYING)). Do not commit code whose license is unknown or incompatible.

### Code quality

Output of AI tools is cleaned up before it is committed: dead code, process comments, duplicated logic,
unrelated changes, and code that was never executed. The checklist is in
[AGENTS.md](AGENTS.md#code-quality-and-cleanup). A change whose diff does not match its commit message
is not acceptable.

### Maintainer discretion

The maintainer may reject any contribution, AI-assisted or not, that costs more review time than it
returns, or whose provenance cannot be established.

## Before your first commit

- Enable the commit-message hook once per clone: `git config core.hooksPath .githooks`.
- Read `FACTS.md`. Most of it describes traps that already cost real effort.
- Run the tests once to check your setup: `bash tests/run.sh` (from WSL on Windows).
