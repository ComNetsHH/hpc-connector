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

# Builds an OMNeT++ toolchain on a compute node (submitted by adapters/omnetpp/adapter.sh, after
# fetch.sh downloaded the sources to $HPC_TC_DIR/dl/ and SUMO to $HPC_TC_DIR/sumo/ on the login node).
# HPC_TC_DIR: the toolchain folder; HPC_JOB_DIR: the run that asked for it (versions in request.env).
# Usable outside SLURM too (container, workstation): a folder with a request.env that sets the OPP_*
# versions, and OPP_JOBS for the parallelism. OPP_QTENV=yes adds the Qtenv GUI (needs Qt), for desktops.
#
# Result in $HPC_TC_DIR: omnetpp/, inet/, optionally veins/ (with subprojects/veins_inet), plexe/, simu5g/, sumo/;
# toolchain.env (paths for runs and project builds), files.txt (files a run needs, checked before
# reuse), .hpc_built on success, .hpc_build_failed otherwise. Log: build-<jobid>.out.
# A component with its .hpc_built marker and library in place is not built again.
set -uo pipefail
: "${HPC_TC_DIR:?}" "${HPC_JOB_DIR:?}"
# shellcheck disable=SC1091
source "$HPC_JOB_DIR/request.env"
tc=$HPC_TC_DIR
cd "$tc" || exit 1
rm -f .hpc_build_failed
trap 'rm -f .hpc_building; [[ -f .hpc_built ]] || touch .hpc_build_failed' EXIT
jobs=${OPP_JOBS:-${SLURM_CPUS_PER_TASK:-4}}
# setenv reads variables that may be unset.
opp_source() { set +u; source "$@"; local rc=$?; set -u; return $rc; }

. /etc/profile.d/module.sh 2>/dev/null
# shellcheck disable=SC2086
[[ -z $OPP_MODULES ]] || module load $OPP_MODULES || exit 1
echo "[toolchain] $(hostname), $(gcc --version | head -n 1), $(bison --version | head -n 1), $(flex --version)"

# unpack <archive> <folder>: the archive's single top folder becomes <folder>.
unpack() {
    local top
    top=$(tar -tzf "$1" 2>/dev/null | head -n 1 | cut -d/ -f1)
    rm -rf "$2" "$top" && tar -xzf "$1" && mv "$top" "$2"
}
# done_ok <folder> <file>: built before and its library still there.
done_ok() { [[ -f $1/.hpc_built && -e $2 ]]; }
stage() { echo "[toolchain] $* ($(date +%T))"; }

if ! done_ok omnetpp omnetpp/bin/opp_run; then
    stage "OMNeT++ $OPP_VERSION"
    unpack "dl/omnetpp-$OPP_VERSION.tgz" omnetpp || exit 1
    (cd omnetpp && opp_source setenv -q && ./configure WITH_QTENV="${OPP_QTENV:-no}" WITH_OSG=no WITH_OSGEARTH=no \
        WITH_PYTHON=no WITH_SCAVE_PYTHON_BINDINGS=no PREFER_CLANG=no PREFER_LLD=no USE_CCACHE_PREFIX=no \
        && make -j "$jobs" MODE=release base) || exit 1
    touch omnetpp/.hpc_built
fi
opp_source omnetpp/setenv -q || exit 1

if ! done_ok inet inet/src/libINET.so; then
    stage "INET $OPP_INET"
    unpack "dl/inet-$OPP_INET.tgz" inet || exit 1
    (cd inet && opp_featuretool defines > src/inet/features.h \
        && cd src && opp_makemake -f --deep --make-so -o INET -O out -pINET -I. $(cd .. && opp_featuretool options -f -l) \
        && make -j "$jobs" MODE=release) || exit 1
    touch inet/.hpc_built
fi

if [[ -n $OPP_VEINS ]] && ! done_ok veins veins/src/libveins.so; then
    stage "Veins $OPP_VEINS"
    unpack "dl/veins-$OPP_VEINS.tgz" veins || exit 1
    (cd veins && ./configure && make -j "$jobs" MODE=release) || exit 1
    touch veins/.hpc_built
fi
vi=veins/subprojects/veins_inet
if [[ -n $OPP_VEINS ]] && ! done_ok $vi $vi/src/libveins_inet.so; then
    stage "veins_inet"
    (cd $vi && ./configure --with-veins=../.. --with-inet="$tc/inet" && make -j "$jobs" MODE=release) || exit 1
    touch $vi/.hpc_built
fi

if [[ -n $OPP_PLEXE ]] && ! done_ok plexe plexe/src/libplexe.so; then
    stage "Plexe $OPP_PLEXE"
    unpack "dl/plexe-$OPP_PLEXE.tgz" plexe || exit 1
    # Plexe's configure only warns about a Veins version not on its list, and then leaves out the Veins
    # include and link flags, so the build fails later on missing Veins headers. Accept the configured one.
    if ! grep -q "versions=\[[^]]*\"$OPP_VEINS\"" plexe/configure; then
        sed -i -E "s/(versions=\[[^]]*)\]/\1, \"$OPP_VEINS\"]/" plexe/configure || exit 1
        echo "[toolchain] Plexe: Veins $OPP_VEINS added to the versions its configure accepts"
    fi
    (cd plexe && ./configure --with-veins="$tc/veins" && make -j "$jobs" MODE=release) || exit 1
    touch plexe/.hpc_built
fi

if [[ -n ${OPP_SIMU5G:-} ]] && ! done_ok simu5g simu5g/src/libsimu5g.so; then
    stage "Simu5G $OPP_SIMU5G"
    unpack "dl/simu5g-$OPP_SIMU5G.tgz" simu5g || exit 1
    (cd simu5g && INET_ROOT="$tc/inet" make makefiles \
        && INET_ROOT="$tc/inet" make -j "$jobs" MODE=release) || exit 1
    touch simu5g/.hpc_built
fi

if [[ -n $OPP_SUMO ]]; then
    sumo/sumo/bin/sumo --version | head -n 1 || { echo "[toolchain] SUMO does not run on $(hostname)"; exit 1; }
fi

# toolchain.env: libraries (-l), NED folders (-n), excluded NED packages (-x) and makemake flags of
# every framework, in dependency order; sourced by build.sh and job.sh after omnetpp/setenv.
libs=("$tc/inet/src/INET") neds=("$tc/inet/src") flags=(-I"$tc/inet/src" -L"$tc/inet/src" -lINET -DINET_IMPORT)
files=("$tc/omnetpp/bin/opp_run" "$tc/inet/src/libINET.so")
if [[ -n $OPP_VEINS ]]; then
    libs+=("$tc/veins/src/veins" "$tc/$vi/src/veins_inet")
    neds+=("$tc/veins/src/veins" "$tc/$vi/src/veins_inet")
    flags+=(-I"$tc/veins/src" -L"$tc/veins/src" -lveins -I"$tc/$vi/src" -L"$tc/$vi/src" -lveins_inet)
    files+=("$tc/veins/src/libveins.so" "$tc/$vi/src/libveins_inet.so" "$tc/veins/bin/veins_launchd")
fi
if [[ -n $OPP_PLEXE ]]; then
    libs+=("$tc/plexe/src/plexe"); neds+=("$tc/plexe/src/plexe")
    flags+=(-I"$tc/plexe/src" -L"$tc/plexe/src" -lplexe)
    files+=("$tc/plexe/src/libplexe.so")
fi
if [[ -n ${OPP_SIMU5G:-} ]]; then
    libs+=("$tc/simu5g/src/simu5g"); neds+=("$tc/simu5g/src")
    flags+=(-I"$tc/simu5g/src" -L"$tc/simu5g/src" -lsimu5g)
    files+=("$tc/simu5g/src/libsimu5g.so")
fi
[[ -n $OPP_SUMO ]] && files+=("$tc/sumo/sumo/bin/sumo")
nedx=$(grep -v '^[[:space:]]*$' inet/.nedexclusions 2>/dev/null | paste -sd';' -)
{
    printf 'OPP_TC_LIBS=(%s)\n' "$(printf '%q ' "${libs[@]}")"
    printf 'OPP_TC_NEDS=(%s)\n' "$(printf '%q ' "${neds[@]}")"
    printf 'OPP_TC_NEDX=%q\n' "$nedx"
    printf 'OPP_TC_MAKEMAKE=(%s)\n' "$(printf '%q ' "${flags[@]}")"
    printf 'OPP_TC_SUMO=%q\n' "${OPP_SUMO:+$tc/sumo/sumo}"
    printf 'OPP_TC_LAUNCHD=%q\n' "${OPP_VEINS:+$tc/veins/bin/veins_launchd}"
} > toolchain.env
printf '%s\n' "${files[@]}" > files.txt
while IFS= read -r f; do [[ -e $f ]] || { echo "[toolchain] missing after the build: $f"; exit 1; }; done < files.txt
touch .hpc_built
stage "done"
