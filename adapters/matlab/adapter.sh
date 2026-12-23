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

# MATLAB/Simulink adapter, client side (sourced by hpc.sh).
#
# Targets:
#   <name>       a named run: MATLAB_CALL with {target} replaced by <name> and {key} by the value of
#                --set key=value or --<key> value (keys listed in MATLAB_OPTIONS, defaults in MATLAB_DEFAULTS)
#   <path>.m     a script, repo-relative; runs from the repository root after MATLAB_SETUP
# Batch jobs and the warm session run the same code (hpc_entry.m, hpc_session.m). No arrays: MATLAB
# parallelizes inside the run (parfor/parsim on a pool sized to the allocation).

: "${MATLAB_MODULE:=matlab/2025b}"   # `hpc/hpc.sh probe --adapter matlab` lists the installed versions
: "${MATLAB_CALL:=}"                 # e.g. 'main("{target}", Plots="{plot}")'; empty: scripts only
: "${MATLAB_OPTIONS:=}"              # placeholder keys usable as --<key> value, e.g. "plot"
: "${MATLAB_DEFAULTS:=}"             # default placeholder values, e.g. "plot="
: "${MATLAB_SETUP:=}"                # MATLAB statements before a script, e.g. "addPathVariables();"
: "${MATLAB_POOL:=yes}"              # yes: open a process pool with one worker per allocated core
: "${MATLAB_CONSTRAINT:=}"           # sbatch --constraint for MATLAB jobs; empty: none

adapter_usage() {
    cat <<EOF
Adapter matlab (module $MATLAB_MODULE)
  submit <name> [--<key> value | --set key=value]...   runs ${MATLAB_CALL:-(MATLAB_CALL not set: scripts only)}
  submit <script.m>                                     runs a repo-relative script from the repo root
  session start | run <name> | exec <script.m>          same calls in a warm MATLAB with a pool
  probe --adapter matlab                                installed MATLAB modules and toolboxes
EOF
}

adapter_supports() { [[ $1 == session ]]; }

adapter_check_target() {
    ((${#HPC_ARGS[@]} == 0)) || die "the matlab adapter takes no arguments after --; use --set key=value"
    local -A vals=()
    local kv k v key via_set
    for kv in $MATLAB_DEFAULTS; do vals[${kv%%=*}]=${kv#*=}; done
    set -- ${ADAPTER_OPTS[@]+"${ADAPTER_OPTS[@]}"}
    while (($#)); do
        via_set=no
        case $1 in
            --set) [[ ${2-} == *=* ]] || die "--set takes key=value"; k=${2%%=*}; v=${2#*=}; via_set=yes; shift 2 ;;
            --*=*) k=${1%%=*}; k=${k#--}; v=${1#*=}; shift ;;
            --*) k=${1#--}; v=${2-}; shift 2 ;;
            *) die "unexpected argument $1" ;;
        esac
        [[ $via_set == yes || " $MATLAB_OPTIONS " == *" $k "* ]] \
            || die "unknown option --$k (MATLAB_OPTIONS: ${MATLAB_OPTIONS:-none})"
        vals[$k]=$v
    done
    for k in "${!vals[@]}"; do
        [[ $k =~ ^[A-Za-z0-9_]+$ ]] || die "invalid key: $k"
        # Values end up in MATLAB string literals: keep them plain.
        [[ ${vals[$k]} =~ ^[A-Za-z0-9_.,:/+-]*$ ]] || die "invalid value for $k: ${vals[$k]}"
    done
    if [[ $HPC_TARGET == *.m ]]; then
        [[ $HPC_TARGET =~ ^[A-Za-z0-9_/.-]+\.m$ && $HPC_TARGET != /* && $HPC_TARGET != *..* ]] \
            || die "invalid script path (repo-relative, plain characters): $HPC_TARGET"
        [[ -f $PROJECT_ROOT/$HPC_TARGET ]] || die "script not found: $HPC_TARGET"
        HPC_TARGET_KIND=script
        HPC_RUN_NAME=exec_$(basename "$HPC_TARGET" .m)
        HPC_MATLAB_CALL=''
    else
        [[ -n $MATLAB_CALL ]] || die "MATLAB_CALL is not set in project.conf: only scripts (*.m) can run"
        [[ $HPC_TARGET =~ ^[A-Za-z0-9_]+$ ]] || die "invalid target name: $HPC_TARGET"
        HPC_TARGET_KIND=name
        HPC_RUN_NAME=$HPC_TARGET
        HPC_MATLAB_CALL=${MATLAB_CALL//\{target\}/$HPC_TARGET}
        for key in "${!vals[@]}"; do HPC_MATLAB_CALL=${HPC_MATLAB_CALL//\{$key\}/${vals[$key]}}; done
        [[ $HPC_MATLAB_CALL != *'{'*'}'* ]] || die "unfilled placeholder in MATLAB call: $HPC_MATLAB_CALL"
    fi
}

adapter_vars() { echo MATLAB_MODULE MATLAB_SETUP MATLAB_POOL HPC_MATLAB_CALL; }
adapter_summary() { echo "module=$MATLAB_MODULE${HPC_MATLAB_CALL:+ call=$HPC_MATLAB_CALL}"; }
adapter_constraint() { echo "$MATLAB_CONSTRAINT"; }
adapter_source_dir() { echo "$1/jobs/$TAG/src"; }
adapter_prepare() { :; }
adapter_probe_command() {
    echo "module avail matlab 2>&1; module load $MATLAB_MODULE && matlab -batch 'disp(version); ver'"
}
