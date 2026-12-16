#!/bin/bash
# Builds an ns-3 tree in place on a compute node (submitted by adapters/ns3/adapter.sh).
# HPC_BUILD_DIR: the uploaded tree; HPC_JOB_DIR: the run that asked for it (for request.env).
# Marks the result with .hpc_built (success) or .hpc_build_failed; the log is build-<jobid>.out.
set -uo pipefail
: "${HPC_BUILD_DIR:?}" "${HPC_JOB_DIR:?}"
# shellcheck disable=SC1091
source "$HPC_JOB_DIR/request.env"
cd "$HPC_BUILD_DIR" || exit 1
rm -f .hpc_build_failed
trap 'rm -f .hpc_building; [[ -f .hpc_built ]] || touch .hpc_build_failed' EXIT

. /etc/profile.d/module.sh 2>/dev/null
# shellcheck disable=SC2086
[[ -z $NS3_MODULES ]] || module load $NS3_MODULES || exit 1
echo "[build] $(hostname), $(gcc --version | head -n 1), $(cmake --version | head -n 1)"
s=$(date +%s)
# shellcheck disable=SC2086
./ns3 configure -G Ninja $NS3_CONFIGURE_ARGS || exit 1
m=$(date +%s)
# shellcheck disable=SC2086
./ns3 build -j "${SLURM_CPUS_PER_TASK:-4}" $NS3_BUILD_TARGETS || exit 1
e=$(date +%s)
echo "[build] configure $((m - s)) s, build $((e - m)) s"
if [[ -n $NS3_POST_BUILD ]]; then
    export LD_LIBRARY_PATH=$PWD/build/lib64:$PWD/build/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
    bash -euo pipefail -c "$NS3_POST_BUILD" || { echo "[build] NS3_POST_BUILD failed"; exit 1; }
fi
touch .hpc_built
echo "[build] done"
