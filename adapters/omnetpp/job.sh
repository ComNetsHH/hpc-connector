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

# OMNeT++ adapter, node side (sourced by slurm/job.sbatch). $src is the shared project build folder;
# the run works in a copy of it (without build objects) and starts from the folder of the .ini file,
# so relative paths in the .ini (result-dir, SUMO configurations, XML files) resolve as they do locally.

# setenv reads variables that may be unset; job.sbatch runs with set -u.
opp_source() { set +u; source "$@"; local rc=$?; set -u; return $rc; }

adapter_job_prepare() {
    # shellcheck disable=SC2086
    [[ -z $OPP_MODULES ]] || module load $OPP_MODULES || return
    OPP_TC=$(cat "$src/.hpc_toolchain" 2>/dev/null)
    [[ -n $OPP_TC && -f $OPP_TC/.hpc_built ]] || { echo "[job] no finished toolchain ${OPP_TC:-(none recorded)} (see build-*.out there)"; return 1; }
    [[ -f $src/.hpc_built ]] || { echo "[job] no finished project build in $src (see build-*.out there)"; return 1; }
    opp_source "$OPP_TC/omnetpp/setenv" -q && opp_source "$OPP_TC/toolchain.env" || return
    [[ $HPC_TARGET_KIND == build ]] && return

    tar -C "$src" --exclude=./out --exclude="./$OPP_SRC/out" --exclude='./build-*.out' -cf - . | tar -C "$run_dir" -xf - || return
    OPP_RUN_LIBS=("${OPP_TC_LIBS[@]}")
    local l d
    if [[ -n $OPP_LIBS ]]; then
        for l in $OPP_LIBS; do OPP_RUN_LIBS+=("$src/$l"); done
    elif [[ $HPC_OPP_COMPILE == yes && -z $OPP_BUILD ]]; then
        OPP_RUN_LIBS+=("$src/$OPP_SRC/$OPP_LIB")
    fi
    OPP_RUN_NEDS=("${OPP_TC_NEDS[@]}")
    for d in $OPP_SRC $OPP_NED_PATH; do [[ -d $run_dir/$d ]] && OPP_RUN_NEDS+=("$run_dir/$d"); done
    OPP_RUN_NEDS+=(.)

    if [[ -n $OPP_TC_SUMO ]]; then
        export SUMO_HOME=$OPP_TC_SUMO PATH=$OPP_TC_SUMO/bin:$PATH
    fi
    # veins_launchd on a port of its own: tasks sharing a node would collide on the default 9999.
    if [[ $OPP_SUMO_LAUNCHD == yes ]]; then
        local port hex i
        port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])') || return
        python3 "$OPP_TC_LAUNCHD" -vv -c sumo -p "$port" -L "$run_dir/launchd.log" > /dev/null 2>&1 &
        OPP_LAUNCHD_PID=$!
        hex=$(printf '%04X' "$port")
        for ((i = 0; i < 60; i++)); do   # listening (state 0A) without connecting, which launchd would serve
            grep -q ":$hex 00000000:0000 0A" /proc/net/tcp && break
            kill -0 "$OPP_LAUNCHD_PID" 2>/dev/null || { echo "[job] veins_launchd exited"; return 1; }
            sleep 0.5
        done
        ((i < 60)) || { echo "[job] veins_launchd not listening on port $port"; return 1; }
        HPC_ARGS+=("--$OPP_LAUNCHD_PORT_PARAM=$port")
        echo "[job] veins_launchd on port $port"
    fi
}

adapter_job_run() {
    if [[ $HPC_TARGET_KIND == build ]]; then
        # The newest log of each build: earlier ones belong to failed or repeated attempts.
        exec bash -c 'for f in "$@"; do [[ -f $f ]] && { echo "== $f"; tail -n 5 "$f"; }; done; exit 0' _ \
            "$(ls -t "$OPP_TC"/build-*.out 2>/dev/null | head -n 1)" "$(ls -t "$src"/build-*.out 2>/dev/null | head -n 1)"
    fi
    cd "$run_dir/$(dirname "$HPC_TARGET")" || exit
    local cmd=(opp_run -u Cmdenv)
    local l
    for l in "${OPP_RUN_LIBS[@]}"; do cmd+=(-l "$l"); done
    cmd+=(-n "$(IFS=:; echo "${OPP_RUN_NEDS[*]}")")
    [[ -n $OPP_TC_NEDX ]] && cmd+=(-x "$OPP_TC_NEDX")
    cmd+=("$(basename "$HPC_TARGET")" "${HPC_ARGS[@]}")
    echo "[job] ${cmd[*]}"
    # GNU time records wall time and peak memory, the numbers needed to size the next request.
    [[ -x /usr/bin/time ]] && exec /usr/bin/time -v -o "$run_dir/time.txt" "${cmd[@]}"
    exec "${cmd[@]}"
}

adapter_job_collect() {
    [[ -n ${OPP_LAUNCHD_PID:-} ]] && kill "$OPP_LAUNCHD_PID" 2>/dev/null
    [[ -f $run_dir/time.txt ]] && cp "$run_dir/time.txt" "$1/"
    [[ -f $run_dir/launchd.log ]] && cp "$run_dir/launchd.log" "$1/"
    {
        echo "toolchain ${OPP_TC:-}"
        echo "omnetpp $OPP_VERSION, inet $OPP_INET, veins ${OPP_VEINS:-none}, plexe ${OPP_PLEXE:-none}, simu5g ${OPP_SIMU5G:-none}, sumo ${OPP_SUMO:-none}"
        [[ -n ${OPP_TC_SUMO:-} ]] && "$OPP_TC_SUMO/bin/sumo" --version 2>/dev/null | head -n 1
    } > "$1/omnetpp_versions.txt"
}
