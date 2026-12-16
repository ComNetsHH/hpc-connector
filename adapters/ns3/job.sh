# ns-3 adapter, node side (sourced by slurm/job.sbatch). $src is the shared build folder; the program
# runs in the empty run folder, so output paths relative to the working directory land there.

adapter_job_prepare() {
    # shellcheck disable=SC2086
    [[ -z $NS3_MODULES ]] || module load $NS3_MODULES || return
    [[ -f $src/.hpc_built ]] || { echo "[job] no finished build in $src (see build-*.out there)"; return 1; }
    [[ $HPC_TARGET_KIND == build ]] && return
    # The program binary, e.g. build/scratch/<dir>/ns3-dev-<program>-default; test binaries do not match.
    NS3_BINARY=$(find "$src/build" -type f -perm -u+x -regextype posix-extended \
        -regex ".*/ns3[^/]*-$HPC_TARGET-(default|debug|release|optimized)" | head -n 1)
    [[ -n $NS3_BINARY ]] || { echo "[job] program $HPC_TARGET not found under $src/build"; return 1; }
    export LD_LIBRARY_PATH=$src/build/lib64:$src/build/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
}

adapter_job_run() {
    [[ $HPC_TARGET_KIND == build ]] && exec cat "$src"/build-*.out
    # GNU time records wall time and peak memory, the numbers needed to size the next request.
    [[ -x /usr/bin/time ]] && exec /usr/bin/time -v -o "$run_dir/time.txt" "$NS3_BINARY" "${HPC_ARGS[@]}"
    exec "$NS3_BINARY" "${HPC_ARGS[@]}"
}

adapter_job_collect() {
    [[ -f $run_dir/time.txt ]] && cp "$run_dir/time.txt" "$1/"
}
