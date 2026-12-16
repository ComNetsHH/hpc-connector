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
