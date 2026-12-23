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

# MATLAB adapter, node side (sourced by slurm/job.sbatch inside the job).

adapter_job_prepare() {
    cp -a "$src/." "$run_dir/" || return
    mkdir -p "$run_dir/.matlab_prefs"
    export MATLAB_PREFDIR=$run_dir/.matlab_prefs
    module load "$MATLAB_MODULE"
}

adapter_job_run() {
    export HPC_TARGET HPC_TARGET_KIND HPC_MATLAB_CALL MATLAB_SETUP MATLAB_POOL
    exec matlab -batch "addpath('$HPC_JOB_DIR/connector/adapters/matlab'); hpc_entry()"
}

# The parallel pool's job and worker logs live in the prefdir, which goes with $run_dir.
adapter_job_diag() {
    [[ -d $run_dir/.matlab_prefs ]] && (cd "$run_dir/.matlab_prefs" &&
        find . -type f \( -name '*.log' -o -name '*.txt' \) -exec cp --parents {} "$1/" \;)
}

adapter_job_collect() {
    [[ -f $run_dir/matlab_ver.txt ]] && cp "$run_dir/matlab_ver.txt" "$1/"
}
