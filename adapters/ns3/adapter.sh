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

# ns-3 adapter, client side (sourced by hpc.sh).
#
# Targets:
#   <program>    an ns-3 program (e.g. a scratch/ simulation), arguments after --; with --array one
#                task per line of extra arguments
#   :build       only build (and run NS3_POST_BUILD), e.g. to check that the tree compiles on the cluster
# The tree is built once per content on the cluster, in a build job the runs depend on, and reused by
# every run with the same content and build settings ($WORK/<project>/builds/<key>/).

: "${NS3_CONFIGURE_ARGS:=--build-profile=default --disable-examples --disable-tests --disable-python}"
: "${NS3_BUILD_TARGETS:=}"           # ./ns3 build targets; empty: everything configured
: "${NS3_POST_BUILD:=}"              # shell commands run in the build folder after the build (e.g. test suites)
: "${NS3_MODULES:=}"                 # environment modules loaded for build and run; empty: system compiler
: "${NS3_CONSTRAINT:=OS9}"           # OS8 nodes have gcc 8.5, below ns-3's minimum (FACTS.md)
: "${NS3_BUILD_CPUS:=16}"
: "${NS3_BUILD_MEM_PER_CPU:=2000}"   # MB
: "${NS3_BUILD_TIME:=01:00:00}"

adapter_usage() {
    cat <<EOF
Adapter ns3 (configure: $NS3_CONFIGURE_ARGS; constraint ${NS3_CONSTRAINT:-none})
  submit <program> [-- args]                 one run of the program, in an empty run folder
  submit <program> --array FILE [-- args]    one task per line of FILE (its words are appended to args)
  submit :build                              build only, plus NS3_POST_BUILD
  probe --adapter ns3                        compiler and cmake versions on a node
  Builds are cached per content key under \$WORK/$HPC_PROJECT/builds/; a run depends on its build job.
  Typical run sizes: -c 1 per task (ns-3 is single-threaded), --mem-per-cpu from a probe run.
EOF
}

adapter_supports() { [[ $1 == array ]]; }

adapter_check_target() {
    ((${#ADAPTER_OPTS[@]} == 0)) || die "unknown option ${ADAPTER_OPTS[0]} for the ns3 adapter"
    if [[ $HPC_TARGET == :build ]]; then
        ((${#HPC_ARGS[@]} == 0)) && [[ -z $RUN_ARRAY ]] || die ":build takes no arguments and no array"
        HPC_TARGET_KIND=build
        HPC_RUN_NAME=ns3_build
    else
        [[ $HPC_TARGET =~ ^[A-Za-z0-9_.-]+$ ]] || die "invalid program name: $HPC_TARGET"
        HPC_TARGET_KIND=program
        HPC_RUN_NAME=$HPC_TARGET
    fi
}

adapter_vars() { echo NS3_CONFIGURE_ARGS NS3_BUILD_TARGETS NS3_POST_BUILD NS3_MODULES; }
adapter_summary() { echo "configure=$NS3_CONFIGURE_ARGS modules=${NS3_MODULES:-none}"; }
adapter_constraint() { echo "$NS3_CONSTRAINT"; }

# The build folder: one per content key, so equal trees with equal build settings share one build.
adapter_source_dir() {
    local key
    key=$(cd "$PROJECT_ROOT" && content_key "$NS3_CONFIGURE_ARGS|$NS3_BUILD_TARGETS|$NS3_POST_BUILD|$NS3_MODULES|$NS3_CONSTRAINT")
    echo "$1/builds/${key:0:16}"
}

# Prints the build job to depend on: none if the build exists, the running one if a build of the same
# key is under way, else a new build job.
adapter_prepare() {
    local root=$1 jobdir=$2 srcdir=$3 part=''
    [[ -n $HPC_PARTITION ]] && part=--partition=$HPC_PARTITION
    remote_script "$srcdir" "$jobdir" "$NS3_BUILD_CPUS" "$NS3_BUILD_MEM_PER_CPU" "$NS3_BUILD_TIME" \
        "$NS3_CONSTRAINT" "$part" <<'EOF' | tail -n 1
set -euo pipefail
srcdir=$1 jobdir=$2 cpus=$3 mem=$4 time=$5 constraint=$6 part=$7
[[ -f $srcdir/.hpc_built ]] && { echo; exit 0; }
if [[ -f $srcdir/.hpc_building ]]; then
    j=$(<"$srcdir/.hpc_building")
    st=$(squeue -h -j "$j" -o %T 2>/dev/null | head -n 1)
    [[ -n $st ]] && { echo "$j"; exit 0; }
fi
extra=(); [[ -n $constraint ]] && extra+=(--constraint="$constraint"); [[ -n $part ]] && extra+=("$part")
j=$(sbatch --parsable --job-name=ns3_build --chdir="$srcdir" --output="$srcdir/build-%j.out" \
    --nodes=1 --ntasks=1 --cpus-per-task="$cpus" --mem-per-cpu="$mem" --time="$time" "${extra[@]}" \
    --export=ALL,HPC_JOB_DIR="$jobdir",HPC_BUILD_DIR="$srcdir" "$jobdir/connector/adapters/ns3/build.sh" | cut -d';' -f1)
echo "$j" > "$srcdir/.hpc_building"
echo "$j"
EOF
}

adapter_probe_command() {
    echo "${NS3_MODULES:+module load $NS3_MODULES; }gcc --version | head -n 1; cmake --version | head -n 1; ninja --version; python3 --version"
}
