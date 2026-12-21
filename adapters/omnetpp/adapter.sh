# OMNeT++ adapter, client side (sourced by hpc.sh).
#
# Target: a repo-relative .ini file, opp_run arguments after -- (e.g. -c <config> -r <run>); with
# --array one task per line of extra arguments (e.g. "-r 0", "-r 1", ...). The simulation runs in a
# copy of the project, from the folder of the .ini file, under Cmdenv.
#
# Two builds, both on a compute node and cached on the cluster:
#   toolchain   OMNeT++ and INET, optionally Veins (with veins_inet), Plexe and SUMO; one per set of
#               versions, shared by every project ($WORK/toolchains/omnetpp/<key>/). Sources are
#               downloaded on the login node (compute nodes may have no internet access).
#   project     the project's own C++ code in OPP_SRC as a shared library, linked against the
#               toolchain; one per content ($WORK/<project>/builds/<key>/). No C++ code: no build.
# A run depends on the build jobs it needs; later runs with the same content reuse both builds.

: "${OPP_VERSION:=6.5.0}"            # OMNeT++ release (omnetpp-<v>-core.tgz from GitHub)
: "${OPP_INET:=4.7.0}"               # INET release, always built
: "${OPP_VEINS:=}"                   # Veins release, e.g. 5.4; with INET also veins_inet. Empty: none
: "${OPP_PLEXE:=}"                   # Plexe release, e.g. 3.2; needs OPP_VEINS. Empty: none
: "${OPP_SUMO:=}"                    # SUMO version of the eclipse-sumo wheel on PyPI, e.g. 1.28.0. Empty: none
: "${OPP_TOOLCHAIN_ROOT:=}"          # parent of the toolchains on the cluster; empty: $WORK/toolchains/omnetpp
: "${OPP_SRC:=src}"                  # project folder with its C++ and NED sources; built if it holds .cc files
: "${OPP_LIB:=}"                     # name of the project's library; empty: HPC_PROJECT
: "${OPP_BUILD:=}"                   # own build command, run in the project root instead of opp_makemake + make
: "${OPP_LIBS:=}"                    # repo-relative libraries to load (without lib/.so); empty: the built one
: "${OPP_NED_PATH:=}"                # repo-relative NED folders besides OPP_SRC and the .ini folder
: "${OPP_SUMO_LAUNCHD:=no}"          # yes: start veins_launchd on a free port for each run (TraCIScenarioManagerLaunchd)
: "${OPP_LAUNCHD_PORT_PARAM:=*.manager.port}"   # parameter that receives that port
: "${OPP_MODULES:=}"                 # environment modules loaded for builds and runs; empty: system compiler
: "${OPP_CONSTRAINT:=OS9}"           # builds and runs on one OS: the binaries link against its runtime
: "${OPP_BUILD_CPUS:=16}"
: "${OPP_BUILD_MEM_PER_CPU:=2000}"   # MB
: "${OPP_TOOLCHAIN_TIME:=03:00:00}"
: "${OPP_BUILD_TIME:=01:00:00}"

adapter_usage() {
    cat <<EOF
Adapter omnetpp (OMNeT++ $OPP_VERSION, INET $OPP_INET, Veins ${OPP_VEINS:-none}, Plexe ${OPP_PLEXE:-none}, SUMO ${OPP_SUMO:-none}; constraint ${OPP_CONSTRAINT:-none})
  submit <path>.ini [-- opp_run args]                one run under Cmdenv, e.g. -- -c General -r 0
  submit <path>.ini --array FILE [-- opp_run args]   one task per line of FILE (e.g. "-r 0"), appended to args
  submit <path>.ini --sumo-launchd yes|no ...        start veins_launchd per run (default OPP_SUMO_LAUNCHD=$OPP_SUMO_LAUNCHD)
  submit :build                                      toolchain and project build only
  probe --adapter omnetpp                            compiler and build tools on a node
  Toolchain cached per version set, project build per content key; a run depends on its build jobs.
  Typical run sizes: --cpus 1 per task (a simulation is single-threaded).
EOF
}

adapter_supports() { [[ $1 == array ]]; }

# The project's library is built if OPP_BUILD is set or OPP_SRC holds C++ files that would be shipped.
opp_compiles() {
    [[ -n $OPP_BUILD ]] && return 0
    [[ -d $PROJECT_ROOT/$OPP_SRC ]] || return 1
    (cd "$PROJECT_ROOT" && { git ls-files -co --exclude-standard -z -- "$OPP_SRC" | ship_filter; } \
        | tr '\0' '\n' | grep -qE '\.(cc|cpp|msg)$')
}

adapter_check_target() {
    set -- ${ADAPTER_OPTS[@]+"${ADAPTER_OPTS[@]}"}
    while (($#)); do
        case $1 in
            --sumo-launchd) OPP_SUMO_LAUNCHD=$2; shift 2 ;;
            --sumo-launchd=*) OPP_SUMO_LAUNCHD=${1#*=}; shift ;;
            *) die "unknown option $1 for the omnetpp adapter" ;;
        esac
    done
    [[ $OPP_SUMO_LAUNCHD == yes || $OPP_SUMO_LAUNCHD == no ]] || die "--sumo-launchd takes yes or no"
    [[ -n $OPP_VERSION && -n $OPP_INET ]] || die "OPP_VERSION and OPP_INET are required"
    [[ -z $OPP_PLEXE || -n $OPP_VEINS ]] || die "OPP_PLEXE needs OPP_VEINS"
    [[ $OPP_SUMO_LAUNCHD != yes || (-n $OPP_VEINS && -n $OPP_SUMO) ]] || die "OPP_SUMO_LAUNCHD=yes needs OPP_VEINS and OPP_SUMO"
    local v
    for v in OPP_VERSION OPP_INET OPP_VEINS OPP_PLEXE OPP_SUMO; do
        [[ ${!v} =~ ^[A-Za-z0-9_.-]*$ ]] || die "invalid $v: ${!v}"
    done
    OPP_LIB=${OPP_LIB:-$HPC_PROJECT}
    [[ $OPP_LIB =~ ^[A-Za-z0-9_]+$ ]] || die "invalid library name '$OPP_LIB' (set OPP_LIB)"
    if [[ $HPC_TARGET == :build ]]; then
        ((${#HPC_ARGS[@]} == 0)) && [[ -z $RUN_ARRAY ]] || die ":build takes no arguments and no array"
        HPC_TARGET_KIND=build
        HPC_RUN_NAME=omnetpp_build
    else
        [[ $HPC_TARGET =~ ^[A-Za-z0-9_/.-]+\.ini$ && $HPC_TARGET != /* && $HPC_TARGET != *..* ]] \
            || die "invalid .ini path (repo-relative, plain characters): $HPC_TARGET"
        [[ -f $PROJECT_ROOT/$HPC_TARGET ]] || die ".ini file not found: $HPC_TARGET"
        HPC_TARGET_KIND=ini
        # Run name: the .ini's name (its folder's for omnetpp.ini) and the -c configuration, if given.
        HPC_RUN_NAME=$(basename "$HPC_TARGET" .ini)
        [[ $HPC_RUN_NAME == omnetpp ]] && HPC_RUN_NAME=$(basename "$(dirname "$HPC_TARGET")")
        local i
        for ((i = 0; i < ${#HPC_ARGS[@]}; i++)); do
            case ${HPC_ARGS[i]} in
                -c) HPC_RUN_NAME+=_${HPC_ARGS[i + 1]:-} ;;
                -c*|--config-name=*) HPC_RUN_NAME+=_${HPC_ARGS[i]#*[c=]} ;;
            esac
        done
        HPC_RUN_NAME=${HPC_RUN_NAME//[^A-Za-z0-9_.-]/_}
    fi
    HPC_OPP_COMPILE=no
    opp_compiles && HPC_OPP_COMPILE=yes
    HPC_OPP_TC_KEY=$(opp_toolchain_key)
}

# Key of the toolchain: versions, modules, constraint and the build recipe itself.
opp_toolchain_key() {
    { printf '%s|' "$OPP_VERSION" "$OPP_INET" "$OPP_VEINS" "$OPP_PLEXE" "$OPP_SUMO" "$OPP_MODULES" "$OPP_CONSTRAINT"
      cat "$CONNECTOR_DIR/adapters/omnetpp/toolchain.sh"; } | sha256sum | cut -c1-16
}

adapter_vars() {
    echo OPP_VERSION OPP_INET OPP_VEINS OPP_PLEXE OPP_SUMO OPP_SRC OPP_LIB OPP_BUILD OPP_LIBS OPP_NED_PATH \
        OPP_SUMO_LAUNCHD OPP_LAUNCHD_PORT_PARAM OPP_MODULES HPC_OPP_COMPILE HPC_OPP_TC_KEY
}
adapter_summary() {
    echo "omnetpp=$OPP_VERSION inet=$OPP_INET veins=${OPP_VEINS:-none} plexe=${OPP_PLEXE:-none} sumo=${OPP_SUMO:-none} toolchain=$HPC_OPP_TC_KEY compile=$HPC_OPP_COMPILE"
}
adapter_constraint() { echo "$OPP_CONSTRAINT"; }

adapter_source_dir() {
    local key
    key=$(cd "$PROJECT_ROOT" && content_key "$HPC_OPP_TC_KEY|$OPP_SRC|$OPP_LIB|$OPP_BUILD|$HPC_OPP_COMPILE")
    echo "$1/builds/${key:0:16}"
}

# Prints the job a run depends on: the project build, else the toolchain build, else nothing.
# The toolchain counts as present only if every file in its files.txt still exists ($WORK is purged).
# The build folder records the toolchain's path in .hpc_toolchain for the build and run jobs.
adapter_prepare() {
    local root=$1 jobdir=$2 srcdir=$3 part='' tc
    [[ -n $HPC_PARTITION ]] && part=--partition=$HPC_PARTITION
    tc=${OPP_TOOLCHAIN_ROOT:-${root%/*}/toolchains/omnetpp}/$HPC_OPP_TC_KEY
    log "checking OMNeT++ toolchain $tc on the cluster" >&2
    remote_script "$tc" "$srcdir" "$jobdir" "$HPC_OPP_COMPILE" "$OPP_BUILD_CPUS" "$OPP_BUILD_MEM_PER_CPU" \
        "$OPP_TOOLCHAIN_TIME" "$OPP_BUILD_TIME" "$OPP_CONSTRAINT" "$part" \
        "$OPP_VERSION" "$OPP_INET" "$OPP_VEINS" "$OPP_PLEXE" "$OPP_SUMO" <<'EOF' | tail -n 1
set -euo pipefail
tc=$1 srcdir=$2 jobdir=$3 compile=$4 cpus=$5 mem=$6 tctime=$7 btime=$8 constraint=$9 part=${10}
v_opp=${11} v_inet=${12} v_veins=${13} v_plexe=${14} v_sumo=${15}
extra=(); [[ -n $constraint ]] && extra+=(--constraint="$constraint"); [[ -n $part ]] && extra+=("$part")
queued() { [[ -f $1 ]] && [[ -n $(squeue -h -j "$(<"$1")" -o %T 2>/dev/null | head -n 1) ]]; }
mkdir -p "$tc/dl"
echo "$tc" > "$srcdir/.hpc_toolchain"
exec 9>"$tc/.prepare.lock"
flock 9

tc_ok() {
    [[ -f $tc/.hpc_built && -f $tc/files.txt ]] || return 1
    local f
    while IFS= read -r f; do [[ -e $f ]] || return 1; done < "$tc/files.txt"
}
fetch() {   # fetch <url> <file>: downloads once (login node)
    [[ -s $2 ]] && return
    echo "[omnetpp] downloading $1" >&2
    if command -v curl >/dev/null; then curl -fsSL --retry 3 -o "$2.part" "$1"; else wget -q -O "$2.part" "$1"; fi
    mv "$2.part" "$2"
}

tcjob=''
if ! tc_ok; then
    rm -f "$tc/.hpc_built"
    if queued "$tc/.hpc_building"; then
        tcjob=$(<"$tc/.hpc_building")
    else
        gh=https://github.com
        fetch "$gh/omnetpp/omnetpp/releases/download/omnetpp-$v_opp/omnetpp-$v_opp-core.tgz" "$tc/dl/omnetpp-$v_opp.tgz"
        fetch "$gh/inet-framework/inet/releases/download/v$v_inet/inet-$v_inet-src.tgz" "$tc/dl/inet-$v_inet.tgz"
        [[ -z $v_veins ]] || fetch "$gh/sommer/veins/archive/refs/tags/veins-$v_veins.tar.gz" "$tc/dl/veins-$v_veins.tgz"
        [[ -z $v_plexe ]] || fetch "$gh/michele-segata/plexe/archive/refs/tags/plexe-$v_plexe.tar.gz" "$tc/dl/plexe-$v_plexe.tgz"
        if [[ -n $v_sumo && ! -f $tc/sumo/.hpc_ready ]]; then
            # The manylinux wheels carry the SUMO binaries (eclipse-sumo) and their libraries (sumo-data,
            # found through the binaries' RPATH): no pip, no compiler. Unpacked side by side.
            rm -rf "$tc/sumo"
            for pkg in eclipse-sumo sumo-data; do
                # Linux x86_64 wheel, else the platform-independent one (sumo-data before 1.29).
                url=$(curl -fsSL "https://pypi.org/pypi/$pkg/$v_sumo/json" | python3 -c '
import json, sys
fs = [f for f in json.load(sys.stdin)["urls"] if f["filename"].endswith(".whl")]
for ok in (lambda n: n.endswith("manylinux_2_28_x86_64.whl"), lambda n: "linux" in n and n.endswith("x86_64.whl"),
           lambda n: n.endswith("py3-none-any.whl")):
    m = [f["url"] for f in fs if ok(f["filename"])]
    if m: print(m[0]); break')
                [[ -n $url ]] || { echo "[omnetpp] no Linux x86_64 wheel of $pkg $v_sumo on PyPI" >&2; exit 1; }
                fetch "$url" "$tc/dl/$pkg-$v_sumo.whl"
                python3 -m zipfile -e "$tc/dl/$pkg-$v_sumo.whl" "$tc/sumo"
            done
            chmod +x "$tc"/sumo/sumo/bin/*
            touch "$tc/sumo/.hpc_ready"
        fi
        tcjob=$(sbatch --parsable --job-name=omnetpp_toolchain --chdir="$tc" --output="$tc/build-%j.out" \
            --nodes=1 --ntasks=1 --cpus-per-task="$cpus" --mem-per-cpu="$mem" --time="$tctime" "${extra[@]}" \
            --export=ALL,HPC_JOB_DIR="$jobdir",HPC_TC_DIR="$tc" "$jobdir/connector/adapters/omnetpp/toolchain.sh" | cut -d';' -f1)
        echo "$tcjob" > "$tc/.hpc_building"
        echo "[omnetpp] toolchain build job $tcjob" >&2
    fi
fi

[[ -f $srcdir/.hpc_built ]] && { echo "$tcjob"; exit 0; }
if [[ $compile == no ]]; then
    touch "$srcdir/.hpc_built"   # nothing to compile: the run only waits for the toolchain
    echo "$tcjob"; exit 0
fi
queued "$srcdir/.hpc_building" && { cat "$srcdir/.hpc_building"; exit 0; }
dep=(); [[ -n $tcjob ]] && dep=(--dependency="afterok:$tcjob" --kill-on-invalid-dep=yes)
j=$(sbatch --parsable --job-name=omnetpp_build --chdir="$srcdir" --output="$srcdir/build-%j.out" \
    --nodes=1 --ntasks=1 --cpus-per-task="$cpus" --mem-per-cpu="$mem" --time="$btime" "${extra[@]}" "${dep[@]}" \
    --export=ALL,HPC_JOB_DIR="$jobdir",HPC_BUILD_DIR="$srcdir",HPC_TC_DIR="$tc" "$jobdir/connector/adapters/omnetpp/build.sh" | cut -d';' -f1)
echo "$j" > "$srcdir/.hpc_building"
echo "$j"
EOF
}

adapter_probe_command() {
    echo "${OPP_MODULES:+module load $OPP_MODULES; }gcc --version | head -n 1; make --version | head -n 1; bison --version | head -n 1; flex --version; python3 --version; perl -v | sed -n 2p; ldd --version | head -n 1"
}
