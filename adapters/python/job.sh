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

# Python adapter, node side (sourced by slurm/job.sbatch inside the job).

adapter_job_prepare() {
    cp -a "$src/." "$run_dir/" || return
    [[ -z $PY_MODULE ]] || module load "$PY_MODULE" || return
    if [[ -n $HPC_PY_VENV_KEY ]]; then
        local venv=${HPC_JOB_DIR%/jobs/*}/venvs/$HPC_PY_VENV_KEY
        [[ -f $venv/.hpc_ready ]] || { echo "[job] virtual environment $venv is missing"; return 1; }
        # shellcheck disable=SC1091
        source "$venv/bin/activate"
        cp "$venv/freeze.txt" "$run_dir/.hpc_pip_freeze.txt"
    fi
    export PYTHONUNBUFFERED=1
}

adapter_job_run() {
    exec "$PY_INTERPRETER" "$HPC_TARGET" "${HPC_ARGS[@]}"
}

adapter_job_collect() {
    [[ -f $run_dir/.hpc_pip_freeze.txt ]] && cp "$run_dir/.hpc_pip_freeze.txt" "$1/pip_freeze.txt"
    "$PY_INTERPRETER" --version > "$1/python_version.txt" 2>&1 || true
}
