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

# Runs after every task of an array run has ended (sbatch --dependency=afterany). Writes the run's
# tasks.tsv (task, exit code, node, start, end) and STATUS: "COMPLETED 0" if every task exited 0,
# else "FAILED <number of failed or missing tasks>". Submitted by hpc.sh; do not sbatch it directly.
set -uo pipefail
: "${HPC_JOB_DIR:?}"
n=$(grep -c '[^[:space:]]' "$HPC_JOB_DIR/tasks.txt")
failed=0
{
    printf 'task\texit_code\tnode\tstarted\tended\n'
    for ((i = 1; i <= n; i++)); do
        d=$HPC_JOB_DIR/out/task-$i
        rc=missing node='' st='' en=''
        [[ -f $d/rc ]] && rc=$(<"$d/rc")
        if [[ -f $d/job.json ]]; then
            node=$(sed -n 's/.*"node": "\(.*\)".*/\1/p' "$d/job.json")
            st=$(sed -n 's/.*"started": "\(.*\)".*/\1/p' "$d/job.json")
            en=$(sed -n 's/.*"ended": "\(.*\)".*/\1/p' "$d/job.json")
        fi
        [[ $rc == 0 ]] || ((++failed))
        printf '%s\t%s\t%s\t%s\t%s\n' "$i" "$rc" "$node" "$st" "$en"
    done
} > "$HPC_JOB_DIR/tasks.tsv"
if ((failed == 0)); then
    echo "COMPLETED 0" > "$HPC_JOB_DIR/STATUS"
else
    echo "FAILED $failed" > "$HPC_JOB_DIR/STATUS"
fi
echo "[finalize] $n tasks, $failed failed or missing"
