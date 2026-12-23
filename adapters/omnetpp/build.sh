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

# Builds a project's OMNeT++ code in place on a compute node (submitted by adapters/omnetpp/adapter.sh,
# after the toolchain build if one was needed). HPC_BUILD_DIR: the uploaded tree; HPC_TC_DIR: the
# toolchain; HPC_JOB_DIR: the run that asked for it (for request.env).
# Default: opp_makemake + make in OPP_SRC, giving OPP_SRC/lib<OPP_LIB>.so; OPP_BUILD replaces both and
# finds the toolchain's flags in $OPP_MAKEMAKE_FLAGS. Marks .hpc_built or .hpc_build_failed;
# log build-<jobid>.out.
set -uo pipefail
: "${HPC_BUILD_DIR:?}" "${HPC_TC_DIR:?}" "${HPC_JOB_DIR:?}"
# shellcheck disable=SC1091
source "$HPC_JOB_DIR/request.env"
cd "$HPC_BUILD_DIR" || exit 1
rm -f .hpc_build_failed
trap 'rm -f .hpc_building; [[ -f .hpc_built ]] || touch .hpc_build_failed' EXIT
# setenv reads variables that may be unset.
opp_source() { set +u; source "$@"; local rc=$?; set -u; return $rc; }

. /etc/profile.d/module.sh 2>/dev/null
# shellcheck disable=SC2086
[[ -z $OPP_MODULES ]] || module load $OPP_MODULES || exit 1
[[ -f $HPC_TC_DIR/.hpc_built ]] || { echo "[build] no finished toolchain in $HPC_TC_DIR (see build-*.out there)"; exit 1; }
opp_source "$HPC_TC_DIR/omnetpp/setenv" -q && opp_source "$HPC_TC_DIR/toolchain.env" || exit 1
echo "[build] $(hostname), $(gcc --version | head -n 1), toolchain $HPC_TC_DIR"
s=$(date +%s)
if [[ -n $OPP_BUILD ]]; then
    export OPP_MAKEMAKE_FLAGS="${OPP_TC_MAKEMAKE[*]}" OPP_TOOLCHAIN=$HPC_TC_DIR
    bash -euo pipefail -c "$OPP_BUILD" || { echo "[build] OPP_BUILD failed"; exit 1; }
else
    # -k: one job reports the errors of all files.
    (cd "$OPP_SRC" && opp_makemake -f --deep --make-so -o "$OPP_LIB" -O out -I. "${OPP_TC_MAKEMAKE[@]}" \
        && make -k -j "${SLURM_CPUS_PER_TASK:-4}" MODE=release) || exit 1
fi
echo "[build] build $(($(date +%s) - s)) s"
touch .hpc_built
echo "[build] done"
