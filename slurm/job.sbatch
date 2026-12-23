#!/bin/bash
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

# SLURM job of one run, or of one task of an array run. Submitted by hpc.sh, which passes the
# resources on the sbatch command line and HPC_JOB_DIR in the environment. Do not sbatch it directly.
#
# $HPC_JOB_DIR (on $WORK):
#   src/          the project snapshot (a link to a shared build for ns3)
#   connector/    this script and the adapters, as shipped with the run
#   request.env   the run's variables (adapter, target, arguments, adapter settings)
#   tasks.txt     array runs only: one line of extra arguments per task
#   out/          results: the run's HPC_OUTPUT_DIRS, or out/task-<n>/ per array task
#   job.json, STATUS, slurm-<id>.out
#
# The run happens in a node-local folder under $SCRATCH; $HOME is read-only on compute nodes.
# Results are copied out on every exit path, including the TERM SLURM sends 300 s before the time
# limit (--signal=B:TERM@300). STATUS is written last; an array's STATUS comes from finalize.sh.
set -uo pipefail
: "${HPC_JOB_DIR:?}"
# shellcheck disable=SC1091
source "$HPC_JOB_DIR/request.env"
: "${HPC_ADAPTER_NAME:?}"

task=${SLURM_ARRAY_TASK_ID:-}
out=$HPC_JOB_DIR/out
[[ -n $task ]] && out=$HPC_JOB_DIR/out/task-$task
run_dir=${SCRATCH:-/usertemp/$USER}/hpc-${SLURM_JOB_ID}${task:+_$task}
src=$HPC_JOB_DIR/src
started=$(date -Iseconds)
rc=1
child=

# Array task: the task's line of tasks.txt (non-empty lines only), split into words, after the run's arguments.
if [[ -n $task ]]; then
    line=$(grep '[^[:space:]]' "$HPC_JOB_DIR/tasks.txt" | sed -n "${task}p")
    read -ra task_args <<< "$line"
    HPC_ARGS+=("${task_args[@]}")
fi

# shellcheck disable=SC1090
source "$HPC_JOB_DIR/connector/adapters/$HPC_ADAPTER_NAME/job.sh"
# shellcheck disable=SC1091
source "$HPC_JOB_DIR/connector/slurm/memsample.sh"

finish() {
    trap - EXIT TERM
    mem_sampler_stop
    # A failed or killed run keeps the evidence that $run_dir would take with it.
    if ((rc != 0)); then
        mkdir -p "$out/diag"
        ps -u "$USER" -o pid,ppid,stat,etime,time,pcpu,rss,args --forest > "$out/diag/ps.txt" 2>&1
        declare -F adapter_job_diag >/dev/null && adapter_job_diag "$out/diag"
    fi
    if [[ -n $child ]]; then
        kill "$child" 2>/dev/null
        wait "$child" 2>/dev/null
    fi
    mkdir -p "$out"
    local d
    for d in $HPC_OUTPUT_DIRS; do   # --parents: out/ mirrors the project's layout
        [[ -d $run_dir/$d ]] && (cd "$run_dir" && cp -a --parents "$d" "$out/")
    done
    declare -F adapter_job_collect >/dev/null && adapter_job_collect "$out"
    local state=FAILED
    ((rc == 0)) && state=COMPLETED
    cat > "$out/job.json" <<EOF
{
  "jobid": "$SLURM_JOB_ID",
  "array_task": "$task",
  "node": "$(hostname)",
  "cpus": "${SLURM_CPUS_PER_TASK:-}",
  "adapter": "$HPC_ADAPTER_NAME",
  "target": "$HPC_TARGET",
  "args": "$(printf '%s ' "${HPC_ARGS[@]}" | sed 's/\\/\\\\/g; s/"/\\"/g; s/ $//')",
  "started": "$started",
  "ended": "$(date -Iseconds)",
  "exit_code": $rc,
  "state": "$state"
}
EOF
    if [[ -n $task ]]; then
        echo "$rc" > "$out/rc"
    else
        cp "$out/job.json" "$HPC_JOB_DIR/job.json"
        echo "$state $rc" > "$HPC_JOB_DIR/STATUS"
    fi
    echo "[job] $state (exit $rc)"
    rm -rf "$run_dir"
    exit "$rc"
}
trap finish EXIT
trap 'echo "[job] TERM received (time limit or scancel), saving partial results"; rc=143; exit' TERM

mkdir -p "$run_dir/tmp" || exit
export TMPDIR=$run_dir/tmp
. /etc/profile.d/module.sh 2>/dev/null
cd "$run_dir" || exit
adapter_job_prepare || exit
for d in $HPC_OUTPUT_DIRS; do mkdir -p "$run_dir/$d"; done

echo "[job] ${SLURM_JOB_ID}${task:+ task $task} on $(hostname), ${SLURM_CPUS_PER_TASK:-?} cpus, $HPC_ADAPTER_NAME $HPC_TARGET ${HPC_ARGS[*]}, run dir $run_dir"
mem_sampler_start "$out/mem.tsv"
# Background + wait so the TERM trap fires immediately; adapter_job_run ends in exec, so $child is the program.
adapter_job_run &
child=$!
wait "$child"
rc=$?
child=
