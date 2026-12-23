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

# SLURM job holding a warm MATLAB session (hpc_session.m). Started by `hpc/hpc.sh session start`,
# which passes the resources on the sbatch command line and HPC_SESSION_DIR, HPC_IDLE_MINUTES in the
# environment. Do not sbatch it directly.
#
# $HPC_SESSION_DIR (on $WORK): src/ session snapshot, connector/, request.env (adapter settings),
# inbox/ running/ done/ request files, READY once the pool is up, STOP to end after the current run.
# Each run writes its results into its own job directory, in the same layout as a batch job.
# A run works in the node-local $SCRATCH, which is deleted on exit. If the session ends while a run
# is in progress (time limit, scancel), its partial results are copied to its job directory first.
# SLURM sends TERM 600 s before the time limit so that copy has time to finish.
#SBATCH --signal=B:TERM@600
set -uo pipefail
: "${HPC_SESSION_DIR:?}" "${HPC_IDLE_MINUTES:?}"
# shellcheck disable=SC1091
source "$HPC_SESSION_DIR/request.env"
# shellcheck disable=SC1091
source "$HPC_SESSION_DIR/connector/slurm/memsample.sh"

root=${SCRATCH:-/usertemp/$USER}/hpc-session-$SLURM_JOB_ID
matlab_pid=

# Copies the work folder's outputs into the job directory of the run in progress and marks it FAILED.
# Small files go first, so a slow copy of the large ones cannot cost the rest.
save_running_run() {
    local req jobdir d f outputs large
    for req in "$HPC_SESSION_DIR"/running/*.req; do
        [[ -f $req ]] || continue
        jobdir=$(sed -n 's/^jobdir=//p' "$req")
        [[ -d $jobdir && ! -f $jobdir/STATUS ]] || continue   # STATUS: the run finished itself
        echo "[session] saving partial results of $(basename "$req" .req)"
        outputs=$(sed -n 's/^HPC_OUTPUT_DIRS=//p' "$jobdir/request.txt")
        large=$(sed -n 's/^HPC_LARGE_FILES=//p' "$jobdir/request.txt")
        local -a names=()
        read -ra globs <<< "$large"
        for f in "${globs[@]}"; do ((${#names[@]})) && names+=(-o); names+=(-name "$f"); done
        for d in $outputs; do
            [[ -d $root/work/$d ]] || continue
            (cd "$root/work" && if ((${#names[@]})); then
                    find "$d" -type f ! \( "${names[@]}" \) -exec cp --parents -a {} "$jobdir/out/" \;
                    find "$d" -type f \( "${names[@]}" \) -exec cp --parents -a {} "$jobdir/out/" \;
                else
                    find "$d" -type f -exec cp --parents -a {} "$jobdir/out/" \;
                fi)
        done
        echo "[session] ended during this run, partial results saved" >> "$jobdir/run.log"
        echo "FAILED 143" > "$jobdir/STATUS"
    done
}

finish() {
    trap - EXIT TERM
    mem_sampler_stop
    if [[ -n $matlab_pid ]]; then
        kill "$matlab_pid" 2>/dev/null
        wait "$matlab_pid" 2>/dev/null
    fi
    save_running_run
    rm -f "$HPC_SESSION_DIR/READY"
    rm -rf "$root"
    echo "[session] ended"
}
trap finish EXIT
trap 'echo "[session] TERM received (time limit or scancel)"; exit 143' TERM

mkdir -p "$root/work" "$root/tmp" "$root/.matlab_prefs" || exit
export TMPDIR=$root/tmp MATLAB_PREFDIR=$root/.matlab_prefs
. /etc/profile.d/module.sh 2>/dev/null
module load "$MATLAB_MODULE" || exit

# MATLAB starts in the work folder so the pool workers start there too.
cd "$root/work" || exit
echo "[session] $SLURM_JOB_ID on $(hostname), ${SLURM_CPUS_PER_TASK:-?} cpus, work dir $root/work"
mem_sampler_start "$HPC_SESSION_DIR/mem.tsv"
matlab -batch "addpath('$HPC_SESSION_DIR/connector/adapters/matlab'); hpc_session('$HPC_SESSION_DIR', '$root', $HPC_IDLE_MINUTES)" &
matlab_pid=$!
wait "$matlab_pid"
rc=$?
matlab_pid=
exit "$rc"
