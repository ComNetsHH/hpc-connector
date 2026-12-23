#!/usr/bin/env bash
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

# hpc-connector: runs a project's code on the TUHH HPC cluster (SLURM) and copies the results back.
# Called through a project's stub (`hpc/hpc.sh` in the project), which passes --project and --stub-dir.
# `hpc/hpc.sh help` for usage; README.md for setup and the workflow.
#
# Every run ships a snapshot of the project's working tree as it is (tracked + untracked files, no
# commit needed) and keeps what is needed to rebuild it locally: HEAD commit, `git diff HEAD`, and a
# tarball of the untracked files. Results come back to <project>/hpc_results/<tag>/.
#
# Language-specific parts live in adapters/<name>/ (matlab, ns3, python). The project chooses its
# adapters and their settings in <project>/hpc/project.conf.
set -euo pipefail

CONNECTOR_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# Git Bash's ssh cannot hand file descriptors to a ControlMaster (mm_send_fd fails), so on the Windows
# host the client re-runs itself inside WSL, where multiplexing works. Drive paths become /mnt/<drive>.
if [[ $OSTYPE == msys* || $OSTYPE == cygwin* ]]; then
    to_wsl() { sed -E 's#^/([a-zA-Z])/#/mnt/\L\1/#; s#^([a-zA-Z]):/#/mnt/\L\1/#' <<< "$1"; }
    args=()
    for a in "$@"; do args+=("$(to_wsl "$a")"); done
    MSYS_NO_PATHCONV=1 exec wsl.exe -e bash "$(to_wsl "$CONNECTOR_DIR")/hpc.sh" "${args[@]}"
fi

die() { echo "[hpc] error: $*" >&2; exit 1; }
log() { echo "[hpc] $*"; }

# --- project and settings ----------------------------------------------------------------

PROJECT_ROOT='' STUB_DIR=''
while (($#)); do
    case $1 in
        --project) PROJECT_ROOT=$2; shift 2 ;;
        --stub-dir) STUB_DIR=$2; shift 2 ;;
        *) break ;;
    esac
done
[[ -n $PROJECT_ROOT ]] || PROJECT_ROOT=$(git rev-parse --show-toplevel 2>/dev/null) \
    || die "not inside a git repository; call the project's stub (hpc/hpc.sh) or pass --project <dir>"
PROJECT_ROOT=$(cd "$PROJECT_ROOT" && pwd)
STUB_DIR=${STUB_DIR:-$PROJECT_ROOT/hpc}
[[ -f $STUB_DIR/project.conf ]] || die "no $STUB_DIR/project.conf. Set the project up first (README.md, 'Connect a project')."

# Defaults, personal values, project, personal per-project overrides: later files win.
# shellcheck source=hpc.conf.example
source "$CONNECTOR_DIR/hpc.conf.example"
[[ -f $CONNECTOR_DIR/hpc.local.conf ]] && source "$CONNECTOR_DIR/hpc.local.conf"
# shellcheck disable=SC1091
source "$STUB_DIR/project.conf"
[[ -f $STUB_DIR/hpc.local.conf ]] && source "$STUB_DIR/hpc.local.conf"

[[ -n $HPC_PROJECT ]] || HPC_PROJECT=$(basename "$PROJECT_ROOT")
[[ $HPC_PROJECT =~ ^[A-Za-z0-9_.-]+$ ]] || die "invalid HPC_PROJECT: $HPC_PROJECT"
[[ -n $HPC_ADAPTERS ]] || die "HPC_ADAPTERS is empty in $STUB_DIR/project.conf"
for a in $HPC_ADAPTERS; do
    [[ -f $CONNECTOR_DIR/adapters/$a/adapter.sh ]] || die "unknown adapter '$a' in HPC_ADAPTERS"
done

case ${1:-help} in
    help|-h|--help) ;;
    *) [[ -n $HPC_USER ]] || die "HPC_USER is not set. Put it into $CONNECTOR_DIR/hpc.local.conf (see hpc.conf.example)." ;;
esac

# One zone for tags and the list column, whatever shell (host, WSL, sandbox) runs the script.
[[ -n ${HPC_TZ:-} ]] && export TZ=$HPC_TZ
LOCAL_ROOT=$PROJECT_ROOT/hpc_results
SESSION_FILE=$LOCAL_ROOT/.session
TERMINAL_STATES=' COMPLETED FAILED CANCELLED TIMEOUT OUT_OF_MEMORY NODE_FAIL PREEMPTED BOOT_FAIL DEADLINE '
TARGET=$HPC_USER@$HPC_HOST
CM_DIR=$HOME/.ssh/cm
SSH_OPTS=(-o "UserKnownHostsFile=$CONNECTOR_DIR/ssh_known_hosts $HOME/.ssh/known_hosts"
          -o ServerAliveInterval=60 -o ConnectTimeout=20)
if [[ $HPC_CONTROLMASTER == yes ]]; then
    SSH_OPTS+=(-o "ControlPath=$CM_DIR/%C")
fi

# Loads adapters/<name>/adapter.sh, which defines the adapter_* functions used below.
ADAPTER=''
load_adapter() {
    ADAPTER=$1
    # shellcheck disable=SC1090
    source "$CONNECTOR_DIR/adapters/$ADAPTER/adapter.sh"
}

# Picks the adapter for a target: --adapter wins, then the target's extension, then the first adapter.
choose_adapter() {
    local forced=$1 target=$2 a
    if [[ -n $forced ]]; then
        [[ " $HPC_ADAPTERS " == *" $forced "* ]] || die "adapter '$forced' is not enabled in HPC_ADAPTERS ($HPC_ADAPTERS)"
        load_adapter "$forced"; return
    fi
    for a in $HPC_ADAPTERS; do
        case $a:$target in
            matlab:*.m|python:*.py|omnetpp:*.ini) load_adapter "$a"; return ;;
        esac
    done
    load_adapter "${HPC_ADAPTERS%% *}"
}

# --- ssh -----------------------------------------------------------------------------------

# Non-interactive ssh: fails fast instead of prompting, so background runs never hang.
remote() { ssh -o BatchMode=yes "${SSH_OPTS[@]}" "$TARGET" "$@"; }
# Runs a bash script read from stdin as a remote login shell ($WORK and `module` are set up there).
remote_script() { remote "TERM=dumb bash -l -s -- $(printf '%q ' "$@")"; }   # TERM: profile calls tput
q() { printf '%q' "$1"; }

require_connection() {
    if [[ $HPC_CONTROLMASTER == yes ]] && ! ssh "${SSH_OPTS[@]}" -O check "$TARGET" 2>/dev/null; then
        die "no open SSH master to $HPC_HOST. Run 'hpc/hpc.sh login' first (TUHH VPN must be up)."
    fi
}

REMOTE_ROOT_CACHE=''
remote_root() {
    if [[ -n $HPC_REMOTE_ROOT ]]; then
        echo "$HPC_REMOTE_ROOT/$HPC_PROJECT"; return
    fi
    if [[ -z $REMOTE_ROOT_CACHE ]]; then
        REMOTE_ROOT_CACHE=$(remote_script "$HPC_PROJECT" <<'EOF' | tail -n 1
[[ -n ${WORK:-} ]] || { echo "WORK is not set on the login node" >&2; exit 1; }
echo "$WORK/$1"
EOF
        )
    fi
    echo "$REMOTE_ROOT_CACHE"
}

job_state() {
    remote_script "$1" <<'EOF' | tail -n 1
state=$(sacct -j "$1" -X -n -P -o State 2>/dev/null | head -n 1 | awk '{print $1}')
[[ -n $state ]] || state=$(squeue -h -j "$1" -o %T 2>/dev/null | head -n 1)
echo "${state:-UNKNOWN}"
EOF
}

# --- local run records -----------------------------------------------------------------------

# Accepts a tag, a SLURM job id, or nothing / "last" for the most recent run.
resolve_tag() {
    local arg=${1:-last} d
    if [[ $arg == last ]]; then
        d=$(ls -1d "$LOCAL_ROOT"/*/ 2>/dev/null | sort | tail -n 1)
        [[ -n $d ]] || die "no runs in $LOCAL_ROOT"
        basename "$d"; return
    fi
    [[ -d $LOCAL_ROOT/$arg ]] && { echo "$arg"; return; }
    for d in "$LOCAL_ROOT"/*/; do
        [[ -f $d/jobid && $(<"$d/jobid") == "$arg" ]] && { basename "$d"; return; }
    done
    die "unknown tag or job id: $arg"
}

# SLURM job id of a batch run; session runs have none of their own.
jobid_of() {
    [[ -f $LOCAL_ROOT/$1/jobid ]] || die "$1 is a $(cat "$LOCAL_ROOT/$1/kind" 2>/dev/null || echo '?') run, it has no SLURM job of its own"
    cat "$LOCAL_ROOT/$1/jobid"
}

# The job whose end means "run finished": the finalize job of an array, else the run's own job.
wait_jobid_of() {
    if [[ -f $LOCAL_ROOT/$1/finalize_jobid ]]; then cat "$LOCAL_ROOT/$1/finalize_jobid"; else jobid_of "$1"; fi
}

# --- snapshot and provenance -------------------------------------------------------------

ship_filter() { if [[ -n $HPC_SHIP_EXCLUDE ]]; then grep -zvE "$HPC_SHIP_EXCLUDE" || true; else cat; fi; }

# Untracked files to ship, NUL-separated. git lists a nested repository (a worktree, a clone) as one
# "dir/" entry; it is left out: packed, it would bring its builds along, hashed, it fails as a
# directory, and the provenance record (HEAD, diff, untracked files) cannot describe it anyway.
ship_untracked() { git ls-files -o --exclude-standard -z | ship_filter | { grep -zv '/$' || true; }; }

# What the shipped diff refers to: HEAD, or the empty tree in a repository without a commit, where the
# diff and the untracked files hold the complete tree.
snap_base() { git rev-parse --verify -q HEAD || git hash-object -t tree /dev/null; }

# Content key of the working tree: equal for equal content, whatever the file times. Used for the
# provenance record and as the cache key of builds (ns3) and environments.
content_key() {
    local extra=${1:-}
    {
        snap_base
        git diff "$(snap_base)" --binary
        ship_untracked | sort -z | xargs -0 -r sha256sum
        printf '%s' "$extra"
    } | sha256sum | awk '{print $1}'
}

# ship_guard: stops before anything is packed when the files to ship exceed HPC_SHIP_MAX_MB
# (uncompressed; 0: no limit), naming the largest untracked folders. An untracked data folder
# (a release, a local results copy) is otherwise packed, hashed and uploaded with every run.
ship_guard() {
    ((HPC_SHIP_MAX_MB > 0)) || return 0
    local mb
    mb=$({ git ls-files -c -z | ship_filter; ship_untracked; } | xargs -0 -r stat -c %s -- 2>/dev/null \
        | awk '{ s += $1 } END { printf "%d", s / 1048576 }')
    ((mb <= HPC_SHIP_MAX_MB)) && return 0
    echo "[hpc] error: the snapshot would ship $mb MB (HPC_SHIP_MAX_MB=$HPC_SHIP_MAX_MB). Largest untracked folders:" >&2
    ship_untracked | xargs -0 -r stat -c $'%s\t%n' -- 2>/dev/null \
        | awk -F'\t' '{ n = split($2, p, "/"); k = (n > 2 ? p[1] "/" p[2] : (n == 2 ? p[1] : $2)); s[k] += $1 }
               END { for (k in s) printf "%10.0f MB  %s\n", s[k] / 1048576, k }' | sort -rn | head -n 5 >&2
    die "add them to HPC_SHIP_EXCLUDE in hpc/project.conf (or .gitignore), or raise HPC_SHIP_MAX_MB if the code needs them"
}

# Creates hpc_results/<tag>/ with the provenance files and $tmp/src.tar.gz.
# Sets TAG, LOCAL_DIR, SNAP_COMMIT, SNAP_DIRTY, SNAP_SHA, SNAP_KEY, CONN_COMMIT, CONN_DIRTY.
make_snapshot() {
    local name=$1 kind=$2 nested
    (cd "$PROJECT_ROOT" && ship_guard)
    TAG=$(date +%Y%m%d-%H%M%S)_$name
    LOCAL_DIR=$LOCAL_ROOT/$TAG
    mkdir -p "$LOCAL_DIR"
    echo "$kind" > "$LOCAL_DIR/kind"
    tmp=$(mktemp -d)    # global: the EXIT trap runs after the caller's locals are gone
    trap 'rm -rf "$tmp"' EXIT

    # Provenance: HEAD + diff + untracked files rebuild the shipped tree exactly.
    cd "$PROJECT_ROOT"
    export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.safecrlf GIT_CONFIG_VALUE_0=false  # no CRLF warnings
    SNAP_COMMIT=$(git rev-parse --verify -q HEAD || echo none)
    SNAP_DIRTY=false
    git status --porcelain > "$LOCAL_DIR/git_status.txt"
    [[ -s $LOCAL_DIR/git_status.txt ]] && SNAP_DIRTY=true
    git diff "$(snap_base)" --binary > "$LOCAL_DIR/src.patch"
    nested=$(git ls-files -o --exclude-standard -z | ship_filter | { grep -z '/$' || true; } | tr '\0' ' ')
    [[ -n $nested ]] && log "not shipped (nested git repositories): $nested"
    ship_untracked | tar -czf "$LOCAL_DIR/untracked.tar.gz" --null -T -
    SNAP_KEY=$(content_key)

    # The connector's own version, so a run also records which client and job scripts it used.
    CONN_COMMIT=$(git -C "$CONNECTOR_DIR" rev-parse --verify -q HEAD || echo none)
    CONN_DIRTY=false
    [[ -n $(git -C "$CONNECTOR_DIR" status --porcelain 2>/dev/null) ]] && CONN_DIRTY=true

    # Snapshot: existing tracked + untracked files, plus empty directory skeletons the code expects.
    local f d size
    {
        git ls-files -co --exclude-standard -z | ship_filter \
            | while IFS= read -r -d '' f; do [[ -e $f ]] && printf '%s\0' "$f"; done
        for d in $HPC_SHIP_SKELETON; do find "$d" -type d -print0 2>/dev/null; done
    } > "$tmp/files"
    tar -czf "$tmp/src.tar.gz" --no-recursion --null -T "$tmp/files"
    SNAP_SHA=$(sha256sum "$tmp/src.tar.gz" | awk '{print $1}')
    size=$(du -k "$tmp/src.tar.gz" | awk '{print $1}')
    log "snapshot $TAG: $(tr -cd '\0' < "$tmp/files" | wc -c) entries, ${size} KiB, commit ${SNAP_COMMIT:0:10}, dirty=$SNAP_DIRTY"

    # The connector part a job needs on the node: SLURM scripts and the adapter's job side.
    tar -czf "$tmp/connector.tar.gz" -C "$CONNECTOR_DIR" slurm adapters
}

provenance_json() {
    printf '{"hpcTag": "%s", "gitCommit": "%s", "gitDirty": %s, "srcSha256": "%s", "srcContentKey": "%s", "connectorCommit": "%s", "connectorDirty": %s}\n' \
        "$TAG" "$SNAP_COMMIT" "$SNAP_DIRTY" "$SNAP_SHA" "$SNAP_KEY" "$CONN_COMMIT" "$CONN_DIRTY"
}

# upload_snapshot <jobdir> [srcdir]: unpacks the snapshot to <srcdir> (default <jobdir>/src) and the
# connector to <jobdir>/connector, strips CRLF from shell scripts, writes the provenance file
# (the snapshot has no .git). A srcdir other than <jobdir>/src is linked as <jobdir>/src.
upload_snapshot() {
    local jobdir=$1 srcdir=${2:-$1/src} qj qs
    qj=$(q "$jobdir"); qs=$(q "$srcdir")
    if [[ $srcdir == "$jobdir/src" ]] || ! remote "test -f $qs/.hpc_uploaded"; then
        remote "mkdir -p $qs && tar -xzf - -C $qs && \
            find $qs -type f \( -name '*.sh' -o -name '*.sbatch' \) -exec sed -i 's/\r$//' {} + && \
            printf '%s' $(q "$(provenance_json)") > $qs/$(q "$HPC_PROVENANCE_FILE") && touch $qs/.hpc_uploaded" \
            < "$tmp/src.tar.gz"
    else
        log "source $(basename "$srcdir") already on the cluster, not uploaded again"
    fi
    local link=''
    [[ $srcdir == "$jobdir/src" ]] || link=" && ln -sfn $qs $qj/src"
    remote "mkdir -p $qj/connector && tar -xzf - -C $qj/connector && find $qj/connector -type f -exec sed -i 's/\r$//' {} +$link" \
        < "$tmp/connector.tar.gz"
    echo "$jobdir" > "$LOCAL_DIR/remote_dir"
}

# write_request: the run's variables and the adapter's settings, in two forms: request.env (%q-quoted,
# sourced by the job scripts) and request.txt (plain key=value, read by MATLAB). Values hold no newline.
write_request() {
    local v
    {
        echo "# written by hpc-connector for $TAG"
        for v in HPC_ADAPTER_NAME HPC_RUN_NAME HPC_TARGET HPC_TARGET_KIND HPC_OUTPUT_DIRS HPC_LARGE_FILES HPC_PROVENANCE_FILE HPC_PROGRESS_PATTERN HPC_MEM_INTERVAL $(adapter_vars); do
            [[ ${!v-} != *$'\n'* ]] || die "$v contains a newline"
            printf '%s=%q\n' "$v" "${!v-}"
        done
        printf 'HPC_ARGS=(%s)\n' "$( ((${#HPC_ARGS[@]})) && printf '%q ' "${HPC_ARGS[@]}")"
    } > "$LOCAL_DIR/request.env"
    for v in HPC_ADAPTER_NAME HPC_RUN_NAME HPC_TARGET HPC_TARGET_KIND HPC_OUTPUT_DIRS HPC_LARGE_FILES HPC_PROVENANCE_FILE HPC_PROGRESS_PATTERN HPC_MEM_INTERVAL $(adapter_vars); do
        printf '%s=%s\n' "$v" "${!v-}"
    done > "$LOCAL_DIR/request.txt"
}

upload_request() {
    tar -C "$LOCAL_DIR" -czf - request.env request.txt | remote "tar -xzf - -C $(q "$1")"
}

json_esc() { sed 's/\\/\\\\/g; s/"/\\"/g' <<< "$1"; }

# write_submit_json <kind> <jobid> <jobdir> <cpus> <mem> <time> <tmin> [array]
write_submit_json() {
    local args_json='' a
    for a in ${HPC_ARGS[@]+"${HPC_ARGS[@]}"}; do args_json+="\"$(json_esc "$a")\", "; done
    args_json=${args_json%, }
    cat > "$LOCAL_DIR/submit.json" <<EOF
{
  "tag": "$TAG",
  "kind": "$1",
  "project": "$HPC_PROJECT",
  "adapter": "$HPC_ADAPTER_NAME",
  "jobid": "$2",
  "target": "$(json_esc "$HPC_TARGET")",
  "target_kind": "$HPC_TARGET_KIND",
  "args": [$args_json],
  "array": "${8:-}",
  "git_commit": "$SNAP_COMMIT",
  "git_dirty": $SNAP_DIRTY,
  "src_sha256": "$SNAP_SHA",
  "src_content_key": "$SNAP_KEY",
  "connector_commit": "$CONN_COMMIT",
  "connector_dirty": $CONN_DIRTY,
  "remote": "$TARGET:$3",
  "adapter_settings": "$(json_esc "$(adapter_summary)")",
  "cpus": "$4",
  "mem_per_cpu_mb": "$5",
  "time": "$6",
  "time_min": "$7",
  "submitted": "$(date -Iseconds)"
}
EOF
}

# --- commands --------------------------------------------------------------------------------

usage() {
    local a
    cat <<EOF
Usage: hpc/hpc.sh <command> [args]          project: $HPC_PROJECT ($PROJECT_ROOT), adapters: $HPC_ADAPTERS

Runs this project's code on the TUHH HPC cluster. Every run ships the working tree as it is (no
commit needed) and returns its results to hpc_results/<tag>/, tag = <yyyymmdd-HHMMSS>_<name>.
TUHH network or VPN required.

Connection
  login                    Open the shared SSH connection (asks for the password once).
                           Needed again after a VPN drop.
  logout                   Close it

Batch jobs: one SLURM job per run (or one array of jobs)
  submit <target> [opts] [-- args]
        --adapter NAME       adapter for this run (default: by the target's extension, else the first)
        --cpus N             cores requested                      (default: $HPC_CPUS)
        --mem-per-cpu MB                                          (default: $HPC_MEM_PER_CPU)
        --time HH:MM:SS      wall time limit                      (default: $HPC_TIME)
        --time-min HH:MM:SS  allow an earlier start with less time (default: none)
        --array FILE         one task per non-empty line of FILE; the line's words are appended to
                             the run's arguments (adapters ns3, python and omnetpp)
        --throttle K         at most K array tasks at once        (default: $HPC_ARRAY_THROTTLE)
        --wait               Block until the job ends, then fetch (same as 'wait')
        --dry-run            Build snapshot and provenance locally only, submit nothing
  wait   [tag|jobid]       Poll until the run ends, fetch, exit 0 only on success
  status [tag|jobid]       Job state (without argument: your whole queue)
  cancel [tag|jobid] [--task N]  scancel a batch job (and its array), or one task of it

Warm session (adapters that support it: matlab)
  session start [--cpus N --mem-per-cpu MB --time HH:MM:SS --idle MIN]
                           Start the session; returns once it is ready (default time $HPC_SESSION_TIME,
                           idle stop after $HPC_SESSION_IDLE_MIN min)
  session run <name> [opts]  Run a named target in the session, wait, fetch
  session exec <script>    Run a script (repo-relative) in the session instead
  session status | stop

Any run
  fetch  [tag|jobid] [--exclude-large] [--keep]
                           (Re)copy results; --exclude-large skips $HPC_LARGE_FILES. A finished run's
                           fetched files are then checked (sha256) and deleted on the cluster, unless --keep
  clean  [--days N] [--dry-run]         Delete large files older than N days on the cluster
                                        (default $HPC_KEEP_LARGE_DAYS) and check the \$WORK quota
  overview [--history SINCE]  JSON of runs, nodes, queue and quota (SINCE: epoch, history of finished jobs)
  log    [tag|jobid] [-f] [--task N] [--lines N]
                           Last N lines of the run log (default 50), -f to follow;
                             --prepare: end (default 40 lines) and errors of the build the run waited for
  list   [--hours N|--all]  Recent runs with live state and whether they were fetched
  probe  [--cpus N --mem-per-cpu MB --time HH:MM:SS]
                           Tiny job: queue wait for these resources and the adapter's tool versions
  dashboard [--port N] [--no-open] [project roots...]
                           Local browser dashboard (127.0.0.1, token URL printed); extra roots also
                           from HPC_DASHBOARD_PROJECTS

Without a tag, commands use the most recent run. Exit codes of submit --wait, wait and session run:
0 success, 1 run failed, 3 connection lost while waiting (login, then wait <tag>).
EOF
    for a in $HPC_ADAPTERS; do
        ( load_adapter "$a"; echo; adapter_usage )
    done
    cat <<EOF

Settings: $CONNECTOR_DIR/hpc.conf.example (defaults), hpc.local.conf there (personal),
$STUB_DIR/project.conf (project). More: $CONNECTOR_DIR/README.md
EOF
}

cmd_login() {
    if [[ $HPC_CONTROLMASTER != yes ]]; then
        ssh "${SSH_OPTS[@]}" "$TARGET" true && log "connection ok (no ControlMaster, every call authenticates)"
        return
    fi
    mkdir -p "$CM_DIR" && chmod 700 "$CM_DIR"
    if ssh "${SSH_OPTS[@]}" -O check "$TARGET" 2>/dev/null; then
        log "master already open"; return
    fi
    # A dead master leaves its socket behind; ssh then refuses to create a new one.
    local sock
    sock=$(ssh "${SSH_OPTS[@]}" -G "$TARGET" | awk '$1 == "controlpath" {print $2}')
    [[ -S $sock ]] && rm -f "$sock"
    # From the dashboard (askpass, answers once): one password try, not three empty ones after it.
    local prompts=()
    [[ ${SSH_ASKPASS_REQUIRE:-} == force ]] && prompts=(-o NumberOfPasswordPrompts=1)
    ssh "${SSH_OPTS[@]}" ${prompts[@]+"${prompts[@]}"} -o ControlMaster=yes -o "ControlPersist=$HPC_CONTROL_PERSIST" -fN "$TARGET"
    ssh "${SSH_OPTS[@]}" -O check "$TARGET" || die "master did not come up"
    log "master open for $HPC_CONTROL_PERSIST of idle time"
}

cmd_logout() {
    ssh "${SSH_OPTS[@]}" -O exit "$TARGET" 2>/dev/null && log "master closed" || log "no master open"
}

# parse_run_args <mode> "$@": common option parsing of submit and session run/exec.
# Sets HPC_TARGET, HPC_ARGS, RES_* and RUN_* variables, loads the adapter and lets it check the target.
parse_run_args() {
    local mode=$1; shift
    local forced='' target=''
    RES_CPUS=$HPC_CPUS RES_MEM=$HPC_MEM_PER_CPU RES_TIME=$HPC_TIME RES_TMIN=$HPC_TIME_MIN
    RUN_WAIT=0 RUN_DRY=0 RUN_ARRAY='' RUN_THROTTLE=$HPC_ARRAY_THROTTLE
    HPC_ARGS=() ADAPTER_OPTS=()
    while (($#)); do
        case $1 in
            --adapter) forced=$2; shift 2 ;;
            --cpus) RES_CPUS=$2; shift 2 ;;
            --mem-per-cpu) RES_MEM=$2; shift 2 ;;
            --time) RES_TIME=$2; shift 2 ;;
            --time-min) RES_TMIN=$2; shift 2 ;;
            --array) RUN_ARRAY=$2; shift 2 ;;
            --throttle) RUN_THROTTLE=$2; shift 2 ;;
            --wait) RUN_WAIT=1; shift ;;
            --dry-run) RUN_DRY=1; shift ;;
            --) shift; HPC_ARGS=("$@"); break ;;
            --*=*) ADAPTER_OPTS+=("$1"); shift ;;
            --*) ADAPTER_OPTS+=("$1" "${2-}"); shift 2 || die "option $1 needs a value" ;;
            *) [[ -z $target ]] || die "only one target per run (arguments go after --)"; target=$1; shift ;;
        esac
    done
    [[ -n $target ]] || die "target required (see 'hpc/hpc.sh help')"
    [[ $RES_CPUS =~ ^[0-9]+$ && $RES_MEM =~ ^[0-9]+$ ]] || die "--cpus and --mem-per-cpu take whole numbers"
    [[ $RUN_THROTTLE =~ ^[0-9]+$ ]] || die "--throttle takes a whole number"
    choose_adapter "$forced" "$target"
    HPC_ADAPTER_NAME=$ADAPTER
    HPC_TARGET=$target
    # Sets HPC_TARGET_KIND and HPC_RUN_NAME, may consume ADAPTER_OPTS, dies on a bad target.
    adapter_check_target "$mode"
    if declare -F project_check_target >/dev/null; then
        project_check_target "$ADAPTER" "$HPC_TARGET_KIND" "$HPC_TARGET"
    fi
    [[ $HPC_RUN_NAME =~ ^[A-Za-z0-9_.-]+$ ]] || die "invalid run name: $HPC_RUN_NAME"
    if [[ -n $RUN_ARRAY ]]; then
        adapter_supports array || die "adapter $ADAPTER does not run arrays"
        [[ -f $RUN_ARRAY ]] || die "array file not found: $RUN_ARRAY"
        RUN_ARRAY_N=$(grep -c '[^[:space:]]' "$RUN_ARRAY" || true)
        ((RUN_ARRAY_N > 0)) || die "array file has no tasks: $RUN_ARRAY"
    fi
}

cmd_submit() {
    parse_run_args batch "$@"
    if ! ((RUN_DRY)); then
        require_connection
        housekeeping full
    fi
    make_snapshot "$HPC_RUN_NAME" batch
    local array_spec=''
    if [[ -n $RUN_ARRAY ]]; then
        array_spec=1-$RUN_ARRAY_N
        ((RUN_THROTTLE > 0)) && array_spec+="%$RUN_THROTTLE"
        cp "$RUN_ARRAY" "$LOCAL_DIR/tasks.txt"
    fi

    local root jobdir jobid='' srcdir prep_job=''
    if ((RUN_DRY)); then
        jobdir="\$WORK/$HPC_PROJECT/jobs/$TAG"
        cp "$tmp/src.tar.gz" "$LOCAL_DIR/src.tar.gz"
        write_request
        log "dry run: would upload to $TARGET:$jobdir and sbatch with cpus=$RES_CPUS mem-per-cpu=$RES_MEM" \
            "time=$RES_TIME time-min=${RES_TMIN:-none} adapter=$ADAPTER array=${array_spec:-none} ($(adapter_summary))"
        write_submit_json batch '' "$jobdir" "$RES_CPUS" "$RES_MEM" "$RES_TIME" "$RES_TMIN" "$array_spec"
        log "dry run done: $LOCAL_DIR"
        return
    fi
    root=$(remote_root)
    jobdir=$root/jobs/$TAG
    srcdir=$(adapter_source_dir "$root")
    upload_snapshot "$jobdir" "$srcdir"
    write_request
    upload_request "$jobdir"
    [[ -n $RUN_ARRAY ]] && remote "cat > $(q "$jobdir/tasks.txt")" < "$RUN_ARRAY"
    # Optional preparation (ns3: build, python: environment). Prints a job id to depend on, or nothing.
    prep_job=$(adapter_prepare "$root" "$jobdir" "$srcdir")
    echo "$prep_job" > "$LOCAL_DIR/prepare_jobid"
    [[ -n $prep_job ]] || rm -f "$LOCAL_DIR/prepare_jobid"

    local -a sb=(--parsable --job-name="${HPC_PROJECT}_$HPC_RUN_NAME" --chdir="$jobdir"
        --nodes=1 --ntasks=1 --cpus-per-task="$RES_CPUS" --mem-per-cpu="$RES_MEM" --time="$RES_TIME"
        --signal=B:TERM@300)
    [[ -n $RES_TMIN ]] && sb+=(--time-min="$RES_TMIN")
    [[ -n $HPC_MAIL ]] && sb+=(--mail-user="$HPC_MAIL" --mail-type="$HPC_MAIL_TYPE")
    [[ -n $HPC_PARTITION ]] && sb+=(--partition="$HPC_PARTITION")
    local constraint
    constraint=$(adapter_constraint)
    [[ -n $constraint ]] && sb+=(--constraint="$constraint")
    [[ -n $prep_job ]] && sb+=(--dependency="afterok:$prep_job" --kill-on-invalid-dep=yes)
    if [[ -n $array_spec ]]; then
        sb+=(--array="$array_spec" --output="$jobdir/slurm-%A_%a.out")
    else
        sb+=(--output="$jobdir/slurm-%j.out")
    fi
    jobid=$(remote_script "$jobdir" "${sb[@]}" <<'EOF' | tail -n 1
set -euo pipefail
jobdir=$1; shift
cd "$jobdir"
sbatch "$@" --export=ALL,HPC_JOB_DIR="$jobdir" connector/slurm/job.sbatch | cut -d';' -f1
EOF
    )
    [[ $jobid =~ ^[0-9]+$ ]] || die "sbatch did not return a job id: $jobid"
    echo "$jobid" > "$LOCAL_DIR/jobid"
    if [[ -n $array_spec ]]; then
        # One small job after the whole array writes the run's STATUS from the tasks' exit codes.
        local fin
        fin=$(remote_script "$jobdir" "$jobid" "$HPC_PARTITION" <<'EOF' | tail -n 1
set -euo pipefail
jobdir=$1 arr=$2 part=$3
extra=(); [[ -n $part ]] && extra+=(--partition="$part")
sbatch --parsable --job-name=finalize --chdir="$jobdir" --output="$jobdir/finalize-%j.out" \
    --nodes=1 --ntasks=1 --cpus-per-task=1 --mem=500 --time=00:10:00 "${extra[@]}" \
    --dependency="afterany:$arr" --export=ALL,HPC_JOB_DIR="$jobdir" connector/slurm/finalize.sh | cut -d';' -f1
EOF
        )
        [[ $fin =~ ^[0-9]+$ ]] || die "finalize job not submitted: $fin (array $jobid runs anyway)"
        echo "$fin" > "$LOCAL_DIR/finalize_jobid"
    fi
    write_submit_json batch "$jobid" "$jobdir" "$RES_CPUS" "$RES_MEM" "$RES_TIME" "$RES_TMIN" "$array_spec"
    log "submitted job $jobid${array_spec:+ (array $array_spec)}${prep_job:+ after preparation job $prep_job} ($TAG)"
    if ((RUN_WAIT)); then
        cmd_wait "$TAG"
    fi
}

# --- fetch ---------------------------------------------------------------------------------
# A fetch lists the run's files on the cluster (size, mtime), skips those an earlier fetch already
# verified, and moves the rest in batches of about HPC_FETCH_BATCH_MB, so a dropped connection costs
# one batch, not the whole transfer. Each batch is a tar stream, compressed on the login node when a
# sample says it pays off, and checked by the sha256 of the uncompressed stream on both sides; the
# local copy is never read back (reads from a Windows drive through WSL run at about 30 MB/s). Only
# when every file of a finished run is verified are exactly those files deleted on the cluster.

# Compression candidates: <name> <compress on the cluster, %T = threads> <decompress locally>.
fetch_codec() {
    case $1 in
        xz)   echo "nice -n 19 xz -3 -T%T|xz -dc -T0" ;;
        zstd) echo "nice -n 19 zstd -q -9 -T%T|zstd -q -dc" ;;
        gzip) echo "nice -n 19 gzip -1|gzip -dc" ;;
    esac
}

# fetch_plan <jobdir> <bytes to transfer>: prints "<codec|no> <ratio|-> <expected bytes on the wire>".
# Each candidate in HPC_FETCH_CODECS that exists on both sides compresses a 64 MiB sample (8 MiB of
# each of the 8 largest files) on the login node, giving ratio r and speeds c and d. With link rate B
# (the last measured fetch rate, else HPC_FETCH_RATE_MBIT): the pipe overlaps compression, transfer and
# decompression, so a codec takes about max(S/c, r*S/B, S/d), and the one with the least is picked
# (on a slow link the ratio decides: zstd -3 compresses 20 times faster than xz -3 but is slower
# through a 5 MB/s link). It is used if even the sum S/c + r*S/B + S/d beats S/B, or always with
# HPC_FETCH_COMPRESS=yes.
fetch_plan() {
    local jobdir=$1 size=$2 c avail=() b
    if [[ $HPC_FETCH_COMPRESS == no ]] || { [[ $HPC_FETCH_COMPRESS != yes ]] && ((size < HPC_FETCH_COMPRESS_MIN_MB * 1048576)); }; then
        echo "no - $size"; return
    fi
    for c in $HPC_FETCH_CODECS; do
        [[ -n $(fetch_codec "$c") ]] && command -v "$c" >/dev/null && avail+=("$c")
    done
    ((${#avail[@]})) || { echo "no - $size"; return; }
    local samples
    b=$(fetch_rate)
    samples=$(remote_script "$jobdir" "$HPC_FETCH_THREADS" "${avail[@]}" <<'EOF' | grep '^sample '

cd "$1" || exit 1
threads=$2; shift 2
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT
find . -mindepth 1 \( -path ./src -o -path ./connector -o -path ./.fetched \) -prune -o -type f -printf '%s\t%p\n' \
    | sort -rn | head -n 8 | cut -f2- | while IFS= read -r f; do head -c 8388608 "$f"; done > "$tmp/s"
n=$(stat -c %s "$tmp/s")
for c in "$@"; do
    command -v "$c" >/dev/null || continue
    case $c in
        xz) z=(xz -3 -T"$threads"); u=(xz -dc -T0) ;;
        zstd) z=(zstd -q -9 -T"$threads"); u=(zstd -q -dc) ;;
        gzip) z=(gzip -1); u=(gzip -dc) ;;
    esac
    t0=$(date +%s%N); "${z[@]}" < "$tmp/s" > "$tmp/z"; t1=$(date +%s%N); "${u[@]}" < "$tmp/z" > /dev/null; t2=$(date +%s%N)
    echo "sample $c $n $(stat -c %s "$tmp/z") $((t1 - t0)) $((t2 - t1))"
done
EOF
    ) || true
    awk -v s="$size" -v b="$b" -v force="$HPC_FETCH_COMPRESS" '
        { if ($3 > 0 && $5 > 0 && $6 > 0) {
              r = $4 / $3; tc = s / ($3 / ($5 / 1e9)); tw = r * s / b; td = s / ($3 / ($6 / 1e9))
              t = tc; if (tw > t) t = tw; if (td > t) t = td
              if (best == "" || t < bt) { best = $2; bt = t; br = r; bsum = tc + tw + td } } }
        END {
            if (best != "" && (force == "yes" || bsum < s / b)) printf "%s %.3f %d\n", best, br, s * br
            else printf "no %s %d\n", (best == "" ? "-" : sprintf("%.3f", br)), s
        }' <<< "$samples"
}

# fetch_rate: link rate in bytes/s for the plan: the mean rate of the last fetch of this project
# (hpc_results/.fetch_rate) if it is less than 7 days old, else HPC_FETCH_RATE_MBIT.
fetch_rate() {
    local r t
    if [[ -f $LOCAL_ROOT/.fetch_rate ]] && read -r r t < "$LOCAL_ROOT/.fetch_rate" \
        && [[ $r =~ ^[0-9]+$ && $t =~ ^[0-9]+$ ]] && ((r > 0 && $(date +%s) - t < 7 * 86400)); then
        echo "$r"
    else
        echo $((HPC_FETCH_RATE_MBIT * 125000))
    fi
}

# fetch_write <file> <fixed fields "k=v ..."> <bytes on the wire> <rate bytes/s> <state>:
# rewrites .fetch_progress in one step (dashboard and other readers never see half a file).
fetch_write() {
    local kv
    {
        for kv in $2; do echo "$kv"; done
        printf 'updated=%s\nwire=%s\nrate_bps=%s\nstate=%s\n' "$(date +%s)" "${3:-0}" "${4:-0}" "$5"
    } > "$1.tmp" && mv -f "$1.tmp" "$1"
}

# fetch_meter <file> <fixed fields> <expected bytes> <bytes before this batch> <rate so far>: reads
# dd's status=progress output (updates separated by \r) and writes the progress file at most every
# 2 s, with the rate smoothed over the updates; on a terminal it also shows one line. Prints the
# batch's byte count and the rate on stdout at the end.
fetch_meter() {
    set +e   # a chunk without a byte count (dd starts with \r) must not end the meter, or dd dies of SIGPIPE
    local chunk line bytes=0 last_t=0 last_b=0 rate=${5:-0} now inst eta tty='' all
    [[ -t 2 ]] && tty=1
    while IFS= read -r -d $'\r' chunk || [[ -n $chunk ]]; do
        grep -av -e 'copied' -e 'records in' -e 'records out' -e '^$' <<< "$chunk" >&2   # dd's own errors
        line=$(grep -a 'copied' <<< "$chunk" | tail -n 1)
        [[ $line =~ ^([0-9]+)\ bytes ]] || continue
        bytes=${BASH_REMATCH[1]}
        now=$(date +%s)
        ((now - last_t >= 2)) || continue
        if ((last_t > 0)); then
            inst=$(((bytes - last_b) / (now - last_t)))
            rate=$(((rate * 7 + inst * 3) / 10))
        fi
        last_t=$now last_b=$bytes all=$(($4 + bytes))
        fetch_write "$1" "$2" "$all" "$rate" running
        if [[ -n $tty ]]; then
            eta=-; ((rate > 0 && $3 > all)) && eta=$(printf '%d:%02d:%02d' $((($3 - all) / rate / 3600)) $((($3 - all) / rate % 3600 / 60)) $((($3 - all) / rate % 60)))
            printf '\r[hpc] %d of %d MiB, %d.%d Mbit/s, eta %s   ' $((all / 1048576)) $(($3 / 1048576)) $((rate * 8 / 1000000)) $((rate * 8 / 100000 % 10)) "$eta" >&2
        fi
    done
    fetch_write "$1" "$2" "$(($4 + bytes))" "$rate" running
    [[ -n $tty ]] && echo >&2
    echo "$bytes $rate"
}

# fetch_lock <local dir> <tag>: one fetch per run at a time (the dashboard and a waiting CLI could
# otherwise fetch the same run together, and one could delete on the cluster while the other writes).
# A lock whose process is gone is taken over. A lock from another host (WSL and the sandbox do not see
# each other's processes) counts as held while its progress file was updated in the last 10 minutes.
# Released by the EXIT trap, with the fetch's temp folder.
FETCH_LOCK='' FETCH_TMP=''

# fetch_sizes_ok <local dir> <records (size, mtime, path; NUL-separated)>: every file arrived whole.
fetch_sizes_ok() {
    local rec
    while IFS= read -r -d '' rec; do
        [[ $(stat -c %s -- "$1/${rec#*$'\t'*$'\t'}" 2>/dev/null) == "${rec%%$'\t'*}" ]] || return 1
    done < "$2"
}
fetch_lock() {
    local lock=$1/.fetch.lock pid='' host='' updated
    if ! mkdir "$lock" 2>/dev/null; then
        read -r pid host < "$lock/pid" 2>/dev/null || true
        if [[ -n $host && $host != "$HOSTNAME" ]]; then
            updated=$(sed -n 's/^updated=//p' "$1/.fetch_progress" 2>/dev/null)
            ((${updated:-0} > $(date +%s) - 600)) && die "a fetch of $2 is already running (pid $pid on $host)"
        elif [[ -n $pid ]] && kill -0 "$pid" 2>/dev/null; then
            die "a fetch of $2 is already running (pid $pid)"
        fi
        rm -rf "$lock"; mkdir "$lock" || die "cannot lock $lock"
    fi
    echo "$$ $HOSTNAME" > "$lock/pid"
    FETCH_LOCK=$lock
    FETCH_TMP=$(mktemp -d)
    trap 'rm -rf "${tmp:-}" "${FETCH_LOCK:-}" "${FETCH_TMP:-}"' EXIT
}

# fetch_batch <jobdir> <local dir> <list (NUL-separated paths)> <codec|no> <progress> <fixed> <expected>
# <wire so far> <rate>: one tar stream of the listed files. The cluster hashes the same uncompressed
# stream in a second, parallel connection; the local hash is taken between decompression and tar.
# Returns 0 if tar succeeded and both hashes match; prints "<wire bytes> <rate>".
fetch_batch() {
    local jobdir=$1 local_dir=$2 list=$3 codec=$4 zip=cat unzip=cat spec rc=0 hpid meter_fd meter_pid hash_fd hash_pid
    if [[ $codec != no ]]; then
        spec=$(fetch_codec "$codec"); zip=${spec%%|*}; zip=${zip//%T/$HPC_FETCH_THREADS}; unzip=${spec#*|}
    fi
    # pipefail: a file tar cannot read is left out of both streams alike, so only tar's status shows it
    local cd_tar="set -o pipefail; cd $(q "$jobdir") && tar -cf - --null --verbatim-files-from -T -"
    remote "$cd_tar | sha256sum" < "$list" > "$FETCH_TMP/remote.sha" 2>/dev/null &
    hpid=$!
    exec {meter_fd}> >(fetch_meter "$5" "$6" "$7" "$8" "$9" > "$FETCH_TMP/meter.out")
    meter_pid=$!
    exec {hash_fd}> >(sha256sum > "$FETCH_TMP/local.sha")
    hash_pid=$!
    # shellcheck disable=SC2086  # $unzip is a command with its options
    remote "$cd_tar | $zip" < "$list" | LC_ALL=C dd bs=1M status=progress 2>&"$meter_fd" \
        | $unzip | tee "/dev/fd/$hash_fd" | tar -xf - -C "$local_dir" || rc=$?
    exec {meter_fd}>&- {hash_fd}>&-
    wait "$meter_pid" "$hash_pid" 2>/dev/null || true
    wait "$hpid" || { ((rc)) || rc=1; }
    cat "$FETCH_TMP/meter.out"
    ((rc == 0)) || return 1
    [[ -s $FETCH_TMP/remote.sha && $(cut -d' ' -f1 "$FETCH_TMP/remote.sha") == "$(cut -d' ' -f1 "$FETCH_TMP/local.sha")" ]]
}

cmd_fetch() {
    local tag='' g large=() keep='' skip_large=0
    read -ra large <<< "$HPC_LARGE_FILES"   # read, not word splitting: the globs must not expand here
    while (($#)); do
        case $1 in
            --exclude-large|--exclude-logs) skip_large=1; shift ;;
            --keep) keep=1; shift ;;
            *) tag=$1; shift ;;
        esac
    done
    tag=$(resolve_tag "$tag")
    case $HPC_FETCH_COMPRESS in auto|yes|no) ;; *) die "HPC_FETCH_COMPRESS must be auto, yes or no" ;; esac
    case $HPC_FETCH_DELETE in yes|no) ;; *) die "HPC_FETCH_DELETE must be yes or no" ;; esac
    local local_dir=$LOCAL_ROOT/$tag jobdir
    jobdir=$(<"$local_dir/remote_dir")
    require_connection
    fetch_lock "$local_dir" "$tag"
    # Only a run that had finished before the transfer is removed: files still being written would
    # differ from what arrived. STATUS comes before the job's last log lines, so the job must also have
    # left the queue.
    local finished=no ids=''
    [[ -f $local_dir/jobid ]] && ids=$(<"$local_dir/jobid")
    [[ -f $local_dir/finalize_jobid ]] && ids+=",$(<"$local_dir/finalize_jobid")"
    # A failing squeue counts as "still queued".
    remote "test -f $(q "$jobdir/STATUS") && { test -z $(q "$ids") || { q=\$(squeue -h -o %i -j $(q "$ids") 2>/dev/null) && test -z \"\$q\"; }; }" \
        && finished=yes

    # The cluster's file list: size, mtime and path, NUL-separated (file names may hold anything).
    local -a names=()
    ((skip_large)) && for g in "${large[@]}"; do names+=('!' -name "$g"); done
    remote "cd $(q "$jobdir") && find . -mindepth 1 \( -path ./src -o -path ./connector -o -path ./.fetched \) -prune -o \( -type f -o -type l \) $( ((${#names[@]})) && printf '%q ' "${names[@]}") -printf '%s\t%Ts\t%P\0'" \
        > "$FETCH_TMP/listing" || die "could not list $jobdir on the cluster"
    # Files verified by an earlier fetch with the same size and mtime are not transferred again.
    local verified=$local_dir/.fetch_verified rec size path n_all=0 n_todo=0 todo_bytes=0 done_bytes=0
    local -A have=()
    if [[ -f $verified ]]; then
        while IFS= read -r -d '' rec; do have[${rec#*$'\t'*$'\t'}]=${rec%$'\t'*}; done < "$verified"
    fi
    : > "$FETCH_TMP/todo"
    while IFS= read -r -d '' rec; do
        size=${rec%%$'\t'*}; path=${rec#*$'\t'*$'\t'}
        n_all=$((n_all + 1))
        if [[ ${have[$path]:-} == "${rec%$'\t'*}" && -f $local_dir/$path ]]; then
            done_bytes=$((done_bytes + size)); continue
        fi
        printf '%s\0' "$rec" >> "$FETCH_TMP/todo"
        # bytes in the tar stream: a 512-byte header and the content padded to 512 bytes
        n_todo=$((n_todo + 1)) todo_bytes=$((todo_bytes + 512 + (size + 511) / 512 * 512))
    done < "$FETCH_TMP/listing"

    local codec ratio expected
    read -r codec ratio expected < <(fetch_plan "$jobdir" "$todo_bytes") || true
    [[ -n ${codec:-} ]] || die "could not plan the fetch of $tag"
    # Batches: consecutive files up to HPC_FETCH_BATCH_MB (a larger file is a batch of its own).
    local limit=$((HPC_FETCH_BATCH_MB * 1048576)) nb=0 cur=0
    while IFS= read -r -d '' rec; do
        size=${rec%%$'\t'*}
        if ((nb == 0 || (cur > 0 && cur + size > limit))); then nb=$((nb + 1)) cur=0; fi
        cur=$((cur + size))
        printf '%s\0' "$rec" >> "$FETCH_TMP/batch-$nb.rec"
        printf '%s\0' "${rec#*$'\t'*$'\t'}" >> "$FETCH_TMP/batch-$nb.list"
    done < "$FETCH_TMP/todo"
    log "fetch $tag: $((todo_bytes / 1048576)) MiB in $n_todo files, $nb batches ($((n_all - n_todo)) files, $((done_bytes / 1048576)) MiB verified earlier), sample ratio $ratio, compressed: $( [[ $codec == no ]] && echo no || echo "yes ($codec)")"

    local progress=$local_dir/.fetch_progress fixed i try wire=0 rate=0 out t_start n
    fixed="pid=$$ host=$HOSTNAME started=$(date +%s) total=$todo_bytes expected_wire=$expected compressed=$( [[ $codec == no ]] && echo no || echo yes) codec=$codec ratio=${ratio/-/}"
    fetch_write "$progress" "$fixed" 0 0 running
    t_start=$(date +%s)
    for ((i = 1; i <= nb; i++)); do
        for ((try = 1; ; try++)); do
            if out=$(fetch_batch "$jobdir" "$local_dir" "$FETCH_TMP/batch-$i.list" "$codec" "$progress" "$fixed batch=$i/$nb" "$expected" "$wire" "$rate") \
                && fetch_sizes_ok "$local_dir" "$FETCH_TMP/batch-$i.rec"; then
                break
            fi
            if ((try >= HPC_FETCH_RETRIES)) || ! ssh "${SSH_OPTS[@]}" -O check "$TARGET" 2>/dev/null; then
                fetch_write "$progress" "$fixed batch=$i/$nb verified=no cleaned=no" "$wire" 0 failed
                die "fetch of $tag failed in batch $i of $nb (attempt $try). Run 'hpc/hpc.sh fetch $tag' again (after 'login' if the connection is down): verified files are not transferred again."
            fi
            log "batch $i of $nb failed (transfer or checksum), attempt $((try + 1)) of $HPC_FETCH_RETRIES"
            sleep 5
        done
        read -r n rate <<< "$out"
        wire=$((wire + n))
        # Only files of a finished run are recorded: a running job can rewrite a file within the same
        # second and size, and a later fetch would skip the new content.
        [[ $finished == yes ]] && cat "$FETCH_TMP/batch-$i.rec" >> "$verified"
    done
    ((wire > 50 * 1048576 && $(date +%s) > t_start)) && echo "$((wire / ($(date +%s) - t_start))) $(date +%s)" > "$LOCAL_ROOT/.fetch_rate"
    log "fetched $tag to $local_dir ($n_all files verified by sha256 of their tar streams)"

    if [[ $finished == yes && $HPC_FETCH_DELETE == yes && -z $keep ]]; then
        fetch_write "$progress" "$fixed verified=yes cleaned=no" "$wire" "$rate" deleting
        # Exactly the listed files, all verified now or by an earlier fetch with the same size and
        # mtime; STATUS and the SLURM logs stay (a later fetch needs STATUS, list reads the logs).
        local id
        id=$(date +%Y%m%d-%H%M%S)-$$
        while IFS= read -r -d '' rec; do
            path=${rec#*$'\t'*$'\t'}
            [[ $path == STATUS || $path =~ ^(slurm|finalize)-[^/]*\.out$ ]] || printf '%s\0' "$path"
        done < "$FETCH_TMP/listing" > "$FETCH_TMP/remove"
        if ! remote "cd $(q "$jobdir") && mkdir -p .fetched && cat > .fetched/$id.removed0" < "$FETCH_TMP/remove" \
            || ! remote_script "$jobdir" "$id" >/dev/null <<'EOF'
cd "$1" || exit 1
xargs -0 -r rm -f -- < ".fetched/$2.removed0" || exit 1
for d in */; do [[ $d == src/ || $d == connector/ || -L ${d%/} ]] || find "$d" -depth -type d -empty -delete; done
EOF
        then
            fetch_write "$progress" "$fixed verified=yes cleaned=no" "$wire" "$rate" done
            die "$tag verified, but removing it on the cluster failed; run 'hpc/hpc.sh fetch $tag' again"
        fi
        fetch_write "$progress" "$fixed verified=yes cleaned=yes" "$wire" "$rate" done
        log "removed $(tr -cd '\0' < "$FETCH_TMP/remove" | wc -c) verified files on the cluster"
        return
    fi
    [[ $finished == no && $HPC_FETCH_DELETE == yes && -z $keep ]] && log "$tag had not finished before the fetch: kept on the cluster"
    fetch_write "$progress" "$fixed verified=yes cleaned=no" "$wire" "$rate" done
    # HPC_FETCH_DELETE=no: a full fetch of a finished run deletes only the large files on the
    # cluster. --keep: nothing.
    if [[ $finished == yes && $HPC_FETCH_DELETE == no && -z $keep ]] && ((skip_large == 0 && ${#large[@]} > 0)); then
        names=()
        for g in "${large[@]}"; do ((${#names[@]})) && names+=(-o); names+=(-name "$g"); done
        remote "find $(q "$jobdir/out") -type f \( $(printf '%q ' "${names[@]}") \) -delete"
    fi
}

# housekeeping [full|quota] [days] [dry-run]: full deletes the large files (HPC_LARGE_FILES) older than
# <days> days under <root>/jobs; both check the $WORK quota and stop above HPC_QUOTA_MAX_PCT.
housekeeping() {
    local mode=${1:-full} days=${2:-$HPC_KEEP_LARGE_DAYS} dry=${3:-} out n gb used limit pct
    out=$(remote_script "$(remote_root)" "$mode" "$days" "$dry" "$HPC_LARGE_FILES" <<'EOF'
root=$1 mode=$2 days=$3 dry=$4
read -ra globs <<< "$5"
n=0 gb=0
if [[ $mode == full && -d $root/jobs && ${#globs[@]} -gt 0 ]]; then
    names=(); for g in "${globs[@]}"; do ((${#names[@]})) && names+=(-o); names+=(-name "$g"); done
    age=$((days * 1440))   # minutes: --days 0 means every file, not "older than 24 h" as -mtime +0 would
    read -r n gb < <(find "$root/jobs" -type f \( "${names[@]}" \) -mmin +"$age" \
        -printf '%s\n' | awk '{s += $1} END {printf "%d %.1f\n", NR, s / 2^30}')
    if [[ -z $dry ]] && ((n > 0)); then
        find "$root/jobs" -type f \( "${names[@]}" \) -mmin +"$age" -delete
    fi
fi
# lfs quota -q: "<path> <used kB> <quota kB> <limit kB> ..."; used carries a '*' when over quota
read -r used limit < <(lfs quota -q -u "$USER" "${WORK:-$root}" 2>/dev/null | awk '{gsub(/[^0-9]/, "", $2); gsub(/[^0-9]/, "", $4); print $2, $4; exit}')
echo "$n $gb ${used:-0} ${limit:-0}"
EOF
    )
    read -r n gb used limit <<< "$(tail -n 1 <<< "$out")"   # the login profile may print first
    if ((n > 0)); then
        if [[ -n $dry ]]; then log "would delete $n large files older than $days days ($gb GiB)"
        else log "deleted $n large files older than $days days ($gb GiB)"; fi
    fi
    if ((limit > 0)); then
        pct=$((used * 100 / limit))
        ((pct < HPC_QUOTA_MAX_PCT)) || die "\$WORK quota ${pct}% full (limit ${HPC_QUOTA_MAX_PCT}%). Free space first, e.g. 'hpc/hpc.sh clean --days 0'."
        ((pct < HPC_QUOTA_MAX_PCT - 10)) || log "warning: \$WORK quota ${pct}% full"
    else
        log "warning: \$WORK quota not readable, no disk check"
    fi
}

cmd_clean() {
    local days=$HPC_KEEP_LARGE_DAYS dry=''
    while (($#)); do
        case $1 in
            --days) days=$2; shift 2 ;;
            --dry-run) dry=1; shift ;;
            *) die "unknown option $1" ;;
        esac
    done
    [[ $days =~ ^[0-9]+$ ]] || die "--days takes whole days"
    require_connection
    housekeeping full "$days" "$dry"
}

# show_prepare_log <tag> [lines]: end of the log of the preparation job (build, environment). The job writes it
# into the folder it prepares, <root>/<kind>/<key>/build-<jobid>.out, which `fetch` does not copy.
show_prepare_log() {
    [[ -f $LOCAL_ROOT/$1/prepare_jobid ]] || die "$1 had no preparation job"
    remote_script "$(<"$LOCAL_ROOT/$1/remote_dir")" "$(<"$LOCAL_ROOT/$1/prepare_jobid")" "${2:-40}" <<'EOF'
for f in "${1%/jobs/*}"/*/*/build-"$2".out; do
    [[ -f $f ]] && { echo "[hpc] $f"; tail -n "$3" "$f"; echo "[hpc] errors:"; grep -E 'error:|undefined reference' "$f" | awk '!seen[$0]++' | head -n 60; exit; }
done
echo "[hpc] no log of preparation job $2 found"
EOF
}

# report_result <tag> <job_state>: prints the SUCCESS/FAILURE line from the fetched STATUS
# and sets the exit code. job_state is the SLURM state of a batch job, or for a session run
# "ok" while the session is alive and "session <state>" once it died.
report_result() {
    local tag=$1 job_state=$2 status_line='?' logfile=run.log
    [[ -f $LOCAL_ROOT/$tag/STATUS ]] && status_line=$(<"$LOCAL_ROOT/$tag/STATUS")
    [[ -f $LOCAL_ROOT/$tag/jobid ]] && logfile="slurm-$(<"$LOCAL_ROOT/$tag/jobid")*.out"
    printf '\a'
    if [[ ($job_state == COMPLETED || $job_state == ok) && $status_line == COMPLETED* ]]; then
        log "SUCCESS $tag. Results: hpc_results/$tag/out"
    else
        log "FAILURE $tag: job $job_state, run '$status_line'. Log: hpc_results/$tag/$logfile"
        if [[ -f $LOCAL_ROOT/$tag/prepare_jobid ]]; then
            log "preparation job $(<"$LOCAL_ROOT/$tag/prepare_jobid"): hpc/hpc.sh log --prepare $tag"
            # Without a STATUS the run never started, so the preparation is the likely cause.
            [[ $status_line == '?' ]] && { show_prepare_log "$tag" || true; }
        fi
        exit 1
    fi
}

cmd_wait() {
    local tag jobid state='' last='' interval=30 failures=0
    tag=$(resolve_tag "${1:-}")
    jobid=$(wait_jobid_of "$tag")
    require_connection
    while :; do
        if state=$(job_state "$jobid" 2>/dev/null); then
            failures=0
        else
            ((++failures))
            if ((failures >= 3)); then
                echo "[hpc] connection lost while waiting for $jobid. Run 'hpc/hpc.sh login', then 'hpc/hpc.sh wait $tag'." >&2
                exit 3
            fi
            sleep 60; continue
        fi
        [[ $state != "$last" ]] && log "$(date +%H:%M:%S) job $jobid: $state"
        last=$state
        [[ $TERMINAL_STATES == *" $state "* ]] && break
        sleep "$interval"
        ((interval = interval < 300 ? interval + 30 : 300))
    done
    cmd_fetch "$tag"
    report_result "$tag" "$state"
}

cmd_status() {
    require_connection
    if [[ -z ${1:-} ]]; then
        # Running array tasks of one array and state become one row: "<array id>_*", "(<n> tasks)".
        remote "squeue -u $(q "$HPC_USER") -o '%.14i %.28j %.10T %.10M %.10l %.5C %R'" | awk '
            NR == 1 || $1 !~ /^[0-9]+_[0-9]+$/ { row[++n] = $0; next }
            { split($1, a, "_"); k = a[1] " " $2 " " $3 }
            !(k in idx) { idx[k] = ++n; id[k] = a[1]; f[k] = $0 }
            { cnt[k]++ }
            END {
                for (k in idx) if (cnt[k] > 1) {
                    split(f[k], c, " ")
                    row[idx[k]] = sprintf("%14s %28s %10s %10s %10s %5s %s", id[k] "_*", c[2], c[3], c[4], c[5], c[6], "(" cnt[k] " tasks)")
                } else row[idx[k]] = f[k]
                for (i = 1; i <= n; i++) print row[i]
            }'
        # RUNNING alone does not say whether the session executes a run or sits warm.
        [[ -f $SESSION_FILE ]] && { echo; session_status; }
        echo; remote_script "$HPC_USER" < "$CONNECTOR_DIR/slurm/progress.sh" | sed -n '/^\[progress\]$/,$p' | tail -n +2
        return
    fi
    local tag jobid
    tag=$(resolve_tag "$1")
    jobid=$(jobid_of "$tag")
    remote "sacct -j $jobid -X -o JobID,State,Submit,Start,End,Elapsed,ExitCode,NodeList"
    echo; remote_script "$HPC_USER" "$(<"$LOCAL_ROOT/$tag/remote_dir")" < "$CONNECTOR_DIR/slurm/progress.sh" \
        | sed -n '/^\[progress\]$/,$p' | tail -n +2
}

cmd_overview() {
    local since=''
    [[ ${1:-} == --history ]] && { since=${2:?--history needs an epoch}; shift 2; }
    [[ $# -eq 0 ]] || die "overview takes only --history SINCE"
    [[ -z $since || $since =~ ^[0-9]+$ ]] || die "--history takes an epoch in seconds"
    require_connection
    local -a extra=()
    [[ -n $since ]] && extra=(--history "$since")
    remote "TERM=dumb bash -l -c $(q 'python3 - "$@"') _ $(printf '%q ' "$HPC_USER" ${extra[@]+"${extra[@]}"})" \
        < "$CONNECTOR_DIR/slurm/overview.py" | tail -n 1
}

cmd_log() {
    local tag='' follow='' task='' prepare='' lines=''
    while (($#)); do
        case $1 in
            -f) follow=-f; shift ;;
            --prepare) prepare=1; shift ;;
            --task) task=$2; shift 2 ;;
            --lines) [[ ${2:-} =~ ^[0-9]+$ ]] || die "--lines needs a number"; lines=$2; shift 2 ;;
            *) tag=$1; shift ;;
        esac
    done
    tag=$(resolve_tag "$tag")
    if [[ -n $prepare ]]; then require_connection; show_prepare_log "$tag" "$lines"; return; fi
    local jobdir logfile=run.log jobid
    jobdir=$(<"$LOCAL_ROOT/$tag/remote_dir")
    if [[ -f $LOCAL_ROOT/$tag/jobid ]]; then
        jobid=$(<"$LOCAL_ROOT/$tag/jobid")
        if [[ -f $LOCAL_ROOT/$tag/finalize_jobid ]]; then logfile=slurm-${jobid}_${task:-1}.out
        else logfile=slurm-$jobid.out; fi
    fi
    require_connection
    remote "tail -n ${lines:-50} $follow $(q "$jobdir/$logfile")"
}

cmd_cancel() {
    local tag='' jobid task=''
    while (($#)); do
        case $1 in --task) [[ ${2:-} =~ ^[0-9]+$ ]] || die "--task needs a number"; task=$2; shift 2 ;; *) tag=$1; shift ;; esac
    done
    tag=$(resolve_tag "$tag")
    jobid=$(jobid_of "$tag")
    if [[ -n $task ]]; then
        [[ -f $LOCAL_ROOT/$tag/finalize_jobid ]] || die "$tag is not an array"
        require_connection
        remote "scancel ${jobid}_$task" && log "canceled task $task of $jobid ($tag); the other tasks keep running"
        return
    fi
    require_connection
    local ids=$jobid
    [[ -f $LOCAL_ROOT/$tag/finalize_jobid ]] && ids+=" $(<"$LOCAL_ROOT/$tag/finalize_jobid")"
    [[ -f $LOCAL_ROOT/$tag/prepare_jobid ]] && log "preparation job $(<"$LOCAL_ROOT/$tag/prepare_jobid") is shared with other runs and keeps running"
    remote "scancel $ids" && log "canceled $ids ($tag)"
}

# list [--hours N | --all]: recent runs only (default: last $HPC_LIST_HOURS hours, plus the current
# session). State is live from SLURM when the SSH master is up, else from the local STATUS file.
#   batch:        queued | running | completed | failed (<state>)
#   session:      starting | warm (ready, no run) | busy (executing a run) | ended
#   session-run:  queued | running | completed | failed | lost (session died, no result)
cmd_list() {
    local hours=${HPC_LIST_HOURS:-24} all=no
    while (($#)); do
        case $1 in
            --hours) hours=$2; shift 2 ;;
            --all) all=yes; shift ;;
            *) die "unknown option $1" ;;
        esac
    done
    [[ $hours =~ ^[0-9]+$ ]] || die "--hours takes whole hours"
    local cutoff cur_tag='' d tag kind jobid dir sdir f
    cutoff=$(date -d "-$hours hours" +%Y%m%d-%H%M%S)
    [[ -f $SESSION_FILE ]] && cur_tag=$(sed -n 's/^tag=//p' "$SESSION_FILE")
    local -a items=()
    local -A sess_dir_of=() known=()
    local sess_map_built='' skipped=0
    for d in "$LOCAL_ROOT"/*/; do
        [[ -d $d ]] || continue
        tag=$(basename "$d")
        if [[ $all == no && $tag < $cutoff && $tag != "$cur_tag" ]]; then ((++skipped)); continue; fi
        kind=$(cat "$d/kind" 2>/dev/null || echo batch)
        jobid=$(cat "$d/finalize_jobid" 2>/dev/null || cat "$d/jobid" 2>/dev/null || true)
        dir=$(cat "$d/remote_dir" 2>/dev/null || true)
        sdir=''
        if [[ $kind == session-run && -f $d/session_jobid ]]; then
            if [[ -z $sess_map_built ]]; then   # one pass, not one grep per run (slow on /mnt/c)
                sess_map_built=yes
                for f in "$LOCAL_ROOT"/*/kind; do
                    [[ $(<"$f") == session ]] || continue
                    [[ -f ${f%kind}jobid && -f ${f%kind}remote_dir ]] && sess_dir_of[$(<"${f%kind}jobid")]=$(<"${f%kind}remote_dir")
                done
            fi
            sdir=${sess_dir_of[$(<"$d/session_jobid")]:-}
        fi
        items+=("$tag|$kind|$jobid|$dir|$sdir")
        known[$tag]=1
    done
    local live='' online=yes
    if [[ $HPC_CONTROLMASTER == yes ]] && ! ssh "${SSH_OPTS[@]}" -O check "$TARGET" 2>/dev/null; then
        online=no
    else
        # Runs submitted from another checkout or machine have no local record: discover them on the cluster.
        local found root_r line
        root_r=$(remote_root 2>/dev/null) || root_r=''
        if [[ -n $root_r ]]; then
            found=$(remote_script "$root_r" "$([[ $all == yes ]] && echo 0 || echo "$cutoff")" 2>/dev/null <<'EOF'
root=$1 cutoff=$2
for d in "$root"/sessions/*/ "$root"/jobs/*/; do
    [[ -d $d ]] || continue
    d=${d%/}; tag=$(basename "$d")
    [[ $cutoff == 0 || ! $tag < $cutoff ]] || continue
    out=$(ls "$d"/slurm-*.out 2>/dev/null | head -n 1); jid=$(basename "${out:-}" .out); jid=${jid#slurm-}; jid=${jid%%_*}
    case $d in
        */sessions/*) kind=session ;;
        *) if [[ -n $jid ]]; then kind=batch; else kind=session-run; fi ;;
    esac
    echo "$tag|$kind|$jid|$d|"
done
EOF
            ) || found=''
            while IFS= read -r line; do
                [[ $line == *'|'* && -z ${known[${line%%|*}]:-} ]] && items+=("$line")
            done <<< "$found"
        fi
        if ((${#items[@]})); then
        live=$(remote_script "${items[@]}" 2>/dev/null <<'EOF'
for item in "$@"; do
    IFS='|' read -r tag kind jobid dir sessdir <<< "$item"
    st=''
    if [[ -n $jobid ]]; then
        st=$(sacct -j "$jobid" -X -n -P -o State 2>/dev/null | head -n 1 | awk '{print $1}')
        [[ -n $st ]] || st=$(squeue -h -j "$jobid" -o %T 2>/dev/null | head -n 1)
    fi
    rs=''; [[ -n $dir && -f $dir/STATUS ]] && rs=$(head -n 1 "$dir/STATUS")
    act=''
    case $kind in
        session)
            if [[ $st == RUNNING ]]; then
                if [[ ! -f $dir/READY ]]; then act=starting
                elif [[ -n $(ls -A "$dir/running" 2>/dev/null) ]]; then act=busy
                else act=warm; fi
            fi ;;
        session-run)
            if [[ -z $rs ]]; then
                if [[ -z $sessdir ]]; then
                    for sd in "$(dirname "$(dirname "$dir")")"/sessions/*/; do
                        [[ -e $sd/inbox/$tag.req || -e $sd/running/$tag.req ]] && sessdir=${sd%/}
                    done
                fi
                if [[ -e $sessdir/inbox/$tag.req ]]; then act=queued
                elif [[ -e $sessdir/running/$tag.req ]]; then
                    act=running   # a dead session leaves its running/ entry behind
                    sj=$(ls "$sessdir"/slurm-*.out 2>/dev/null | head -n 1); sj=$(basename "${sj:-}" .out); sj=${sj#slurm-}
                    ss=$(sacct -j "$sj" -X -n -P -o State 2>/dev/null | head -n 1 | awk '{print $1}')
                    case " COMPLETED FAILED CANCELLED TIMEOUT OUT_OF_MEMORY NODE_FAIL " in *" $ss "*) act=lost ;; esac
                else act=lost; fi
            fi ;;
    esac
    mt=$(stat -c %Y "$dir"/STATUS "$dir"/run.log "$dir"/slurm-*.out 2>/dev/null | sort -n | tail -n 1)
    echo "$tag|${st:-UNKNOWN}|$act|$mt|$rs"
done
EOF
        ) || online=no
        fi
    fi
    [[ $online == yes ]] || log "offline (no SSH master): states come from fetched STATUS files only"
    local item st act rs state fetched fstate mt upd
    local -a rows=("TAG|KIND|JOBID|STATE|FETCHED|LAST UPDATE")
    for item in "${items[@]}"; do
        IFS='|' read -r tag kind jobid _ _ <<< "$item"
        st=UNKNOWN act='' rs='' mt=''
        if [[ $online == yes ]]; then
            line=$(grep -m1 "^$tag|" <<< "$live" || true)
            IFS='|' read -r _ st act mt rs <<< "$line"
        fi
        [[ -f $LOCAL_ROOT/$tag/STATUS ]] && rs=$(head -n 1 "$LOCAL_ROOT/$tag/STATUS")
        # fetched: STATUS arrived and no fetch is unfinished (a failed one may have brought STATUS)
        fetched=no fstate=''
        [[ -f $LOCAL_ROOT/$tag/.fetch_progress ]] && fstate=$(sed -n 's/^state=//p' "$LOCAL_ROOT/$tag/.fetch_progress")
        [[ -f $LOCAL_ROOT/$tag/STATUS && ${fstate:-done} == done ]] && fetched=yes
        [[ -f $LOCAL_ROOT/$tag/jobid ]] && jobid=$(<"$LOCAL_ROOT/$tag/jobid")
        case $kind in
            session)
                fetched=-
                if [[ -n $act ]]; then state=$act
                elif [[ $st == PENDING ]]; then state=queued
                elif [[ $st == UNKNOWN ]]; then state='?'
                else state="ended ($st)"; fi ;;
            *)
                if [[ $rs == COMPLETED* ]]; then state=completed
                elif [[ -n $rs ]]; then state="failed (${rs#* })"
                elif [[ -n $act ]]; then state=$act
                elif [[ $st == PENDING ]]; then state=queued
                elif [[ $st == RUNNING ]]; then state=running
                elif [[ $st == UNKNOWN ]]; then state='?'
                elif [[ $st == COMPLETED ]]; then state='completed (no STATUS)'
                else state="failed ($st)"; fi
                ;;
        esac
        if [[ -z $mt ]]; then   # offline: newest local file stamp
            mt=$(stat -c %Y "$LOCAL_ROOT/$tag"/{STATUS,run.log,slurm-*.out} 2>/dev/null | sort -n | tail -n 1) || true
        fi
        if [[ -n $mt ]]; then upd=$(date -d "@$mt" '+%m-%d %H:%M'); else upd='-'; fi
        rows+=("$tag|$kind|${jobid:--}|$state|$fetched|$upd")
    done
    { printf '%s\n' "${rows[0]}"; printf '%s\n' "${rows[@]:1}" | sort; } | awk -F'|' '{ for (i=1;i<=NF;i++) { c[NR,i]=$i; if (length($i)>w[i]) w[i]=length($i) } n=NF }
        END { for (r=1;r<=NR;r++) { line=""; for (i=1;i<=n;i++) line=line sprintf(i<n?"%-" w[i]+2 "s":"%s", c[r,i]); print line } }'
    ((skipped)) && log "$skipped older runs hidden (list --hours N, list --all)"
    return 0
}

# --- warm session ------------------------------------------------------------------------

session_get() {   # session_get <key>: value from hpc_results/.session
    [[ -f $SESSION_FILE ]] || die "no session. Start one with 'hpc/hpc.sh session start'."
    sed -n "s/^$1=//p" "$SESSION_FILE"
}

session_adapter() {
    local a
    if [[ -f $SESSION_FILE ]]; then a=$(sed -n 's/^adapter=//p' "$SESSION_FILE"); fi
    if [[ -z ${a:-} ]]; then
        for a in $HPC_ADAPTERS; do
            ( load_adapter "$a"; adapter_supports session ) && break
            a=''
        done
    fi
    [[ -n $a ]] || die "no adapter in HPC_ADAPTERS ($HPC_ADAPTERS) supports a warm session"
    load_adapter "$a"
}

session_start() {
    local cpus=$HPC_CPUS mem=$HPC_MEM_PER_CPU time=$HPC_SESSION_TIME idle=$HPC_SESSION_IDLE_MIN
    while (($#)); do
        case $1 in
            --cpus) cpus=$2; shift 2 ;;
            --mem-per-cpu) mem=$2; shift 2 ;;
            --time) time=$2; shift 2 ;;
            --idle) idle=$2; shift 2 ;;
            *) die "unknown option $1" ;;
        esac
    done
    [[ $idle =~ ^[0-9]+$ ]] || die "--idle takes whole minutes"
    require_connection
    if [[ -f $SESSION_FILE ]]; then
        local old state
        old=$(session_get jobid)
        state=$(job_state "$old")
        [[ $TERMINAL_STATES == *" $state "* ]] || die "session job $old is still $state. Stop it first."
        rm -f "$SESSION_FILE"
    fi
    session_adapter
    housekeeping full
    # The session runs from a snapshot like any run, so its own code is recorded too.
    HPC_ADAPTER_NAME=$ADAPTER HPC_RUN_NAME=session HPC_TARGET='' HPC_TARGET_KIND=session HPC_ARGS=()
    make_snapshot session session
    local root sessdir jobid constraint
    root=$(remote_root)
    sessdir=$root/sessions/$TAG
    upload_snapshot "$sessdir"
    write_request
    upload_request "$sessdir"
    local -a sb=(--parsable --job-name="${HPC_PROJECT}_session" --chdir="$sessdir" --output="$sessdir/slurm-%j.out"
        --nodes=1 --ntasks=1 --cpus-per-task="$cpus" --mem-per-cpu="$mem" --time="$time")
    [[ -n $HPC_PARTITION ]] && sb+=(--partition="$HPC_PARTITION")
    constraint=$(adapter_constraint)
    [[ -n $constraint ]] && sb+=(--constraint="$constraint")
    jobid=$(remote_script "$sessdir" "$idle" "$ADAPTER" "${sb[@]}" <<'EOF' | tail -n 1
set -euo pipefail
sessdir=$1 idle=$2 adapter=$3; shift 3
mkdir -p "$sessdir"/{inbox,running,done}
sbatch "$@" --export=ALL,HPC_SESSION_DIR="$sessdir",HPC_IDLE_MINUTES="$idle" \
    "connector/adapters/$adapter/session.sbatch" | cut -d';' -f1
EOF
    )
    [[ $jobid =~ ^[0-9]+$ ]] || die "sbatch did not return a job id: $jobid"
    echo "$jobid" > "$LOCAL_DIR/jobid"
    write_submit_json session "$jobid" "$sessdir" "$cpus" "$mem" "$time" ''
    printf 'jobid=%s\ndir=%s\ntag=%s\nadapter=%s\n' "$jobid" "$sessdir" "$TAG" "$ADAPTER" > "$SESSION_FILE"
    log "session job $jobid submitted ($cpus cpus, $time, idle stop after $idle min), waiting until it is ready"
    local state t0=$SECONDS
    while :; do
        if remote "test -f $(q "$sessdir/READY")"; then
            log "session ready after $((SECONDS - t0)) s (job $jobid on $(remote "cat $(q "$sessdir/READY")"))"
            return
        fi
        state=$(job_state "$jobid")
        if [[ $TERMINAL_STATES == *" $state "* ]]; then
            die "session job $jobid ended ($state) before it was ready. Log: $sessdir/slurm-$jobid.out"
        fi
        sleep 10
    done
}

session_exec() {
    [[ -n ${1:-} ]] || die "script path required"
    session_run --session-exec "$@"
}

session_run() {
    local exec_mode=no
    [[ ${1:-} == --session-exec ]] && { exec_mode=yes; shift; }
    session_adapter
    local sess_adapter=$ADAPTER
    parse_run_args session --adapter "$sess_adapter" "$@"
    if [[ $exec_mode == yes && $HPC_TARGET_KIND != script ]]; then die "session exec takes a script: $HPC_TARGET"; fi
    [[ -z $RUN_ARRAY ]] || die "a session does not run arrays; use submit --array"
    require_connection
    local sjob sessdir state
    sjob=$(session_get jobid)
    sessdir=$(session_get dir)
    state=$(job_state "$sjob")
    [[ $state == RUNNING ]] || die "session job $sjob is $state, not RUNNING"
    housekeeping quota
    make_snapshot "$HPC_RUN_NAME" session-run
    local root jobdir
    root=$(remote_root)
    jobdir=$root/jobs/$TAG
    upload_snapshot "$jobdir"
    write_request
    upload_request "$jobdir"
    echo "$sjob" > "$LOCAL_DIR/session_jobid"
    write_submit_json session-run '' "$jobdir" '' '' '' ''
    # Request file: written under a temporary name, then renamed, so the session never reads half a file.
    remote "printf 'jobdir=%s\n' $(q "$jobdir") > $(q "$sessdir/inbox/$TAG.tmp") && \
        mv $(q "$sessdir/inbox/$TAG.tmp") $(q "$sessdir/inbox/$TAG.req")"
    log "queued $TAG in session $sjob"
    local polls=0
    while ! remote "test -f $(q "$jobdir/STATUS")"; do
        if ((++polls % 6 == 0)); then
            state=$(job_state "$sjob")
            if [[ $state != RUNNING ]]; then
                cmd_fetch "$TAG" || true
                report_result "$TAG" "session $state"
            fi
        fi
        sleep 5
    done
    cmd_fetch "$TAG"
    report_result "$TAG" ok
}

session_status() {
    require_connection
    local sjob sessdir
    sjob=$(session_get jobid)
    sessdir=$(session_get dir)
    remote "sacct -j $sjob -X -o JobID,State,Start,Elapsed,Timelimit,NodeList; echo; \
        echo queued: \$(ls $(q "$sessdir/inbox") | grep -c '\.req\$'); \
        echo running: \$(ls $(q "$sessdir/running")); \
        [ -n \"\$(ls -A $(q "$sessdir/running"))\" ] && echo activity: busy || echo activity: warm-idle; \
        echo done: \$(ls $(q "$sessdir/done") | wc -l)"
}

session_stop() {
    require_connection
    local sjob sessdir
    sjob=$(session_get jobid)
    sessdir=$(session_get dir)
    remote "touch $(q "$sessdir/STOP")"
    log "stop requested: session $sjob ends after the current run"
}

cmd_session() {
    local sub=${1:-status}
    shift || true
    case $sub in
        start|run|exec|status|stop) "session_$sub" "$@" ;;
        *) die "unknown session command: $sub" ;;
    esac
}

cmd_probe() {
    local cpus=$HPC_CPUS mem=$HPC_MEM_PER_CPU time=00:15:00 forced=''
    while (($#)); do
        case $1 in
            --cpus) cpus=$2; shift 2 ;;
            --mem-per-cpu) mem=$2; shift 2 ;;
            --time) time=$2; shift 2 ;;
            --adapter) forced=$2; shift 2 ;;
            *) die "unknown option $1" ;;
        esac
    done
    choose_adapter "$forced" ''
    require_connection
    local root jobid constraint
    root=$(remote_root)
    constraint=$(adapter_constraint)
    log "start estimate (sbatch --test-only):"
    remote_script "$cpus" "$mem" "$time" "$constraint" <<'EOF' || true
c=(); [[ -n $4 ]] && c=(--constraint="$4")
sbatch --test-only --nodes=1 --ntasks=1 --cpus-per-task="$1" --mem-per-cpu="$2" --time="$3" "${c[@]}" --wrap=true 2>&1
EOF
    jobid=$(remote_script "$root" "$cpus" "$mem" "$time" "$constraint" "$HPC_PARTITION" "$(adapter_probe_command)" <<'EOF' | tail -n 1
set -euo pipefail
root=$1 cpus=$2 mem=$3 time=$4 constraint=$5 part=$6 wrap=$7
mkdir -p "$root/probes"
extra=(); [[ -n $constraint ]] && extra+=(--constraint="$constraint"); [[ -n $part ]] && extra+=(--partition="$part")
sbatch --parsable --job-name=probe --output="$root/probes/probe-%j.out" "${extra[@]}" \
    --nodes=1 --ntasks=1 --cpus-per-task="$cpus" --mem-per-cpu="$mem" --time="$time" \
    --wrap=". /etc/profile.d/module.sh 2>/dev/null; hostname; $wrap" | cut -d';' -f1
EOF
    )
    [[ $jobid =~ ^[0-9]+$ ]] || die "sbatch did not return a job id: $jobid"
    log "probe job $jobid submitted ($cpus cpus x $mem MB, $time, adapter $ADAPTER)"
    local state
    while :; do
        state=$(job_state "$jobid")
        [[ $TERMINAL_STATES == *" $state "* ]] && break
        sleep 15
    done
    local acct submit start node wait_s=NA t_start t_submit
    acct=$(remote "sacct -j $jobid -X -n -P -o Submit,Start,End,State,NodeList")
    IFS='|' read -r submit start _ _ node <<< "$acct"
    if t_start=$(date -d "$start" +%s 2>/dev/null) && t_submit=$(date -d "$submit" +%s 2>/dev/null); then
        wait_s=$((t_start - t_submit))
    fi
    log "state $state on $node, submitted $submit, started $start, queue wait ${wait_s} s"
    remote "cat $(q "$root/probes/probe-$jobid.out")"
    mkdir -p "$LOCAL_ROOT"
    [[ -f $LOCAL_ROOT/probes.tsv ]] || printf 'probed\tadapter\tjobid\tcpus\tmem_per_cpu_mb\ttime\tnode\tsubmit\tstart\twait_s\tstate\n' \
        > "$LOCAL_ROOT/probes.tsv"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(date -Iseconds)" "$ADAPTER" "$jobid" "$cpus" "$mem" "$time" \
        "$node" "$submit" "$start" "$wait_s" "$state" >> "$LOCAL_ROOT/probes.tsv"
}

cmd_dashboard() {
    local port=${HPC_DASHBOARD_PORT:-8765} extra=() root args=()
    while (($#)); do
        case $1 in
            --port) port=${2:?--port needs a number}; shift 2 ;;
            --no-open) args+=(--no-open); shift ;;
            *) extra+=("$1"); shift ;;
        esac
    done
    # shellcheck disable=SC2086  # HPC_DASHBOARD_PROJECTS is a space-separated list of paths
    for root in ${HPC_DASHBOARD_PROJECTS:-} ${extra[@]+"${extra[@]}"}; do args+=(--project "$root"); done
    exec python3 "$CONNECTOR_DIR/dashboard/server.py" --connector "$CONNECTOR_DIR" --project "$PROJECT_ROOT" \
        --port "$port" ${args[@]+"${args[@]}"}
}

cmd=${1:-help}
shift || true
case $cmd in
    login|logout|submit|wait|fetch|status|overview|log|cancel|list|session|probe|clean|dashboard) "cmd_$cmd" "$@" ;;
    help|-h|--help) usage ;;
    *) usage; exit 1 ;;
esac
