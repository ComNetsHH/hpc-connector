#!/usr/bin/env bash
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

# Local tests of hpc-connector: no cluster, no SSH. Run from WSL, the sandbox or Linux:
#   bash tests/run.sh
# 1. client: dry runs on fixture repositories (one per adapter) and rejected targets;
# 2. node side: slurm/job.sbatch and finalize.sh run locally on an emulated job folder, with stub
#    `module` and `matlab` commands and fake ns-3 binaries.
# Prints one PASS/FAIL line per check and exits 1 if any failed.
set -uo pipefail
CONN=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
fails=0 checks=0
pass() { ((++checks)); echo "PASS $1"; }
fail() { ((++checks)); ((++fails)); echo "FAIL $1"; [[ -n ${2:-} ]] && sed 's/^/     /' <<< "$2"; }
check() { local name=$1; shift; if "$@" >/dev/null 2>&1; then pass "$name"; else fail "$name"; fi; }
json_ok() { python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$1"; }

# --- fixtures ----------------------------------------------------------------------------
mkrepo() {   # mkrepo <dir> <project.conf content>
    local d=$1
    mkdir -p "$d/hpc"
    git -C "$d" init -q
    cp "$CONN/templates/hpc.sh" "$d/hpc/hpc.sh"
    printf '%s\n' "$2" > "$d/hpc/project.conf"
    printf 'HPC_USER=testuser\n' > "$d/hpc/hpc.local.conf"
    printf 'hpc/hpc.local.conf\nhpc_results/\n' > "$d/.gitignore"
}
commit_all() { git -C "$1" add -A && git -C "$1" -c user.name=t -c user.email=t@t commit -qm init; }
stub() { HPC_CONNECTOR=$CONN bash "$1/hpc/hpc.sh" "${@:2}"; }
last_run() { ls -1d "$1"/hpc_results/*/ | sort | tail -n 1; }

M=$T/mat
mkrepo "$M" 'HPC_ADAPTERS="matlab python"
HPC_OUTPUT_DIRS="results plots"
HPC_SHIP_EXCLUDE="^(results|hpc_results)/"
MATLAB_CALL='"'"'main("{target}", Plots="{plot}")'"'"'
MATLAB_OPTIONS="plot"
MATLAB_DEFAULTS="plot="
project_check_target() { [[ $2 != name || $3 != Forbidden ]] || die "forbidden target"; }'
mkdir -p "$M/scripts" "$M/results"
echo "disp(1)" > "$M/scripts/probe.m"
echo "import sys; print(sys.argv[1:])" > "$M/scripts/p.py"
echo "old" > "$M/results/stale.txt"
commit_all "$M"
echo "untracked" > "$M/scripts/new.txt"

N=$T/ns3
mkrepo "$N" 'HPC_ADAPTERS="ns3"
HPC_OUTPUT_DIRS="scratch/sim/sim-results"'
mkdir -p "$N/scratch/sim"; echo "int main(){}" > "$N/scratch/sim/sim.cc"; commit_all "$N"

O=$T/opp
mkrepo "$O" 'HPC_ADAPTERS="omnetpp"
HPC_OUTPUT_DIRS="simulations/results"
OPP_VEINS=5.4
OPP_SUMO=1.28.0'
mkdir -p "$O/simulations" "$O/src"
printf '[General]\n' > "$O/simulations/omnetpp.ini"; echo "simple Hello {}" > "$O/src/Hello.ned"; commit_all "$O"

# --- 1. client ---------------------------------------------------------------------------
out=$(stub "$M" help 2>&1); check "help lists both adapters" grep -q "Adapter python" <<< "$out"

out=$(stub "$M" submit Probe --plot all --cpus 2 --dry-run 2>&1)
r=$(last_run "$M")
check "matlab named dry run succeeds" grep -q "dry run done" <<< "$out"
check "matlab call filled" grep -q 'HPC_MATLAB_CALL=main("Probe", Plots="all")' "$r/request.txt"
check "submit.json is valid JSON" json_ok "$r/submit.json"
check "untracked file shipped" bash -c "tar -tzf '$r/src.tar.gz' | grep -q scripts/new.txt"
check "excluded output dir not shipped" bash -c "! tar -tzf '$r/src.tar.gz' | grep -q results/stale.txt"
check "untracked tarball holds the untracked file" bash -c "tar -tzf '$r/untracked.tar.gz' | grep -q scripts/new.txt"
(source "$r/request.env"; [[ $HPC_TARGET_KIND == name && ${#HPC_ARGS[@]} == 0 ]]) && pass "request.env sources" || fail "request.env sources"

sleep 1; out=$(stub "$M" submit scripts/probe.m --dry-run 2>&1); r=$(last_run "$M")
check "matlab script dry run" grep -q "HPC_TARGET_KIND=script" "$r/request.txt"
check "script run name" bash -c "[[ $(basename "$r") == *_exec_probe ]]"

sleep 1; out=$(stub "$M" submit scripts/p.py --dry-run -- --x 'a b' 2>&1); r=$(last_run "$M")
check "python chosen by extension" grep -q "HPC_ADAPTER_NAME=python" "$r/request.txt"
(source "$r/request.env"; [[ ${HPC_ARGS[1]} == 'a b' ]]) && pass "arguments keep spaces" || fail "arguments keep spaces"
check "python submit.json valid with args" json_ok "$r/submit.json"

printf -- '--seed 1\n\n--seed 2\n' > "$T/tasks.txt"
sleep 1; out=$(stub "$M" submit scripts/p.py --array "$T/tasks.txt" --dry-run 2>&1)
check "array of 2 tasks (blank line skipped)" grep -q "array=1-2%50" <<< "$out"

for bad in "Forbidden" "bad-name!" "scripts/missing.m" "../x.m" "Probe --nokey 1" "Probe --set plot=a;b"; do
    # shellcheck disable=SC2086
    out=$(stub "$M" submit $bad --dry-run 2>&1) && fail "rejects '$bad'" "$out" || pass "rejects '$bad'"
done
out=$(stub "$M" submit scripts/probe.m --array "$T/tasks.txt" --dry-run 2>&1) && fail "matlab rejects arrays" || pass "matlab rejects arrays"

out=$(stub "$N" submit sim --dry-run -- --beta=0.1 2>&1); r=$(last_run "$N")
check "ns3 program dry run" grep -q "HPC_TARGET_KIND=program" "$r/request.txt"
sleep 1; out=$(stub "$N" submit :build --dry-run 2>&1); r=$(last_run "$N")
check "ns3 build-only dry run" grep -q "HPC_TARGET_KIND=build" "$r/request.txt"

out=$(stub "$O" submit simulations/omnetpp.ini --dry-run -- -c Base -r 3 2>&1); r=$(last_run "$O")
check "omnetpp chosen by extension, run named after folder and config" bash -c "[[ \$(basename '$r') == *_simulations_Base ]]"
check "omnetpp: no C++ code, nothing to compile" grep -qx "HPC_OPP_COMPILE=no" "$r/request.txt"
check "omnetpp: arguments kept" grep -q "HPC_ARGS=(-c Base -r 3 )" "$r/request.env"
echo "class X {};" > "$O/src/Hello.cc"
sleep 1; out=$(stub "$O" submit simulations/omnetpp.ini --sumo-launchd yes --dry-run 2>&1); r=$(last_run "$O")
check "omnetpp: untracked C++ file means a project build" grep -qx "HPC_OPP_COMPILE=yes" "$r/request.txt"
check "omnetpp: --sumo-launchd recorded" grep -qx "OPP_SUMO_LAUNCHD=yes" "$r/request.txt"
check "omnetpp: library named after the project" grep -qx "OPP_LIB=opp" "$r/request.txt"
for bad in "simulations/missing.ini" "../x.ini" "simulations/omnetpp.ini --sumo-launchd maybe" "simulations/omnetpp.ini --nokey 1"; do
    # shellcheck disable=SC2086
    out=$(stub "$O" submit $bad --dry-run 2>&1) && fail "omnetpp rejects '$bad'" "$out" || pass "omnetpp rejects '$bad'"
done
printf 'HPC_USER=testuser\nOPP_VEINS=\nOPP_PLEXE=3.2\n' > "$O/hpc/hpc.local.conf"
out=$(stub "$O" submit simulations/omnetpp.ini --dry-run 2>&1) && fail "omnetpp: Plexe without Veins rejected" "$out" \
    || pass "omnetpp: Plexe without Veins rejected"
printf 'HPC_USER=testuser\n' > "$O/hpc/hpc.local.conf"
k1=$(grep HPC_OPP_TC_KEY "$r/request.txt"); sleep 1; OPP_PLEXE=3.2 stub "$O" submit simulations/omnetpp.ini --dry-run >/dev/null 2>&1
k2=$(grep HPC_OPP_TC_KEY "$(last_run "$O")/request.txt")
[[ -n $k1 && $k1 != "$k2" ]] && pass "omnetpp: toolchain key follows the framework versions" || fail "omnetpp toolchain key" "$k1 $k2"
printf 'HPC_USER=testuser\nOPP_SIMU5G=1.9.0\n' > "$O/hpc/hpc.local.conf"; sleep 1
stub "$O" submit simulations/omnetpp.ini --dry-run >/dev/null 2>&1; r=$(last_run "$O")
check "omnetpp: Simu5G version recorded" grep -qx "OPP_SIMU5G=1.9.0" "$r/request.txt"
k3=$(grep HPC_OPP_TC_KEY "$r/request.txt")
[[ -n $k3 && $k3 != "$k1" ]] && pass "omnetpp: toolchain key follows the Simu5G version" || fail "omnetpp Simu5G toolchain key" "$k1 $k3"
printf 'HPC_USER=testuser\n' > "$O/hpc/hpc.local.conf"
# fetch.sh with a fake curl: only the configured components, each file once.
F=$T/fetch; mkdir -p "$F/bin"; printf '#!/bin/bash\necho "${@: -1}" >> "%s/urls"; echo data\n' "$F" > "$F/bin/curl"; chmod +x "$F/bin/curl"
for _ in 1 2; do
    PATH=$F/bin:$PATH HPC_TC_DIR=$F/tc OPP_VERSION=1 OPP_INET=2 OPP_SIMU5G=3 OPP_VEINS= OPP_PLEXE= OPP_SUMO= \
        bash "$CONN/adapters/omnetpp/fetch.sh" 2>/dev/null
done
check "omnetpp fetch: configured components only, downloaded once" bash -c "[[ \$(wc -l < '$F/urls') == 3 && -s '$F/tc/dl/simu5g-3.tgz' && ! -e '$F/tc/dl/veins-.tgz' ]]"

# A repository without a commit: shipped completely, commit recorded as none.
U=$T/unborn
mkrepo "$U" 'HPC_ADAPTERS="omnetpp"'
mkdir -p "$U/simulations"; printf '[General]\n' > "$U/simulations/omnetpp.ini"; git -C "$U" add hpc/project.conf
stub "$U" submit simulations/omnetpp.ini --dry-run >/dev/null 2>&1; ur=$(last_run "$U")
check "repository without a commit: dry run, commit none" grep -q '"git_commit": *"none"' "$ur/submit.json"
check "repository without a commit: staged file in the patch" grep -q "HPC_ADAPTERS" "$ur/src.patch"
check "repository without a commit: untracked file recorded" bash -c "tar -tzf '$ur/untracked.tar.gz' | grep -qx simulations/omnetpp.ini"

# The content key ignores file times: touching a file does not change it, editing does.
key() { (cd "$1" && source "$CONN/hpc.conf.example" && HPC_SHIP_EXCLUDE='' && eval "$(sed -n '/^snap_base()/p; /^ship_filter()/p; /^ship_untracked()/p; /^content_key()/,/^}/p' "$CONN/hpc.sh")" && content_key x); }
k1=$(key "$N"); touch "$N/scratch/sim/sim.cc"; k2=$(key "$N"); echo "// e" >> "$N/scratch/sim/sim.cc"; k3=$(key "$N")
[[ $k1 == "$k2" && $k2 != "$k3" ]] && pass "content key: stable under touch, changes on edit" || fail "content key" "$k1 $k2 $k3"

G=$T/guard
mkrepo "$G" 'HPC_ADAPTERS="python"
HPC_SHIP_MAX_MB=1'
echo "print(1)" > "$G/p.py"; commit_all "$G"
mkdir -p "$G/releases/big"; head -c 3000000 /dev/urandom > "$G/releases/big/data.bin"
out=$(stub "$G" submit p.py --dry-run 2>&1)
check "ship guard: oversized snapshot refused, folder named" bash -c "grep -q 'would ship 2 MB' <<< \"\$1\" && grep -q 'releases/big' <<< \"\$1\"" _ "$out"
check "ship guard: nothing recorded for the refused run" test ! -e "$G/hpc_results"
printf 'HPC_SHIP_EXCLUDE="^releases/"\n' >> "$G/hpc/hpc.local.conf"
check "ship guard: excluded folder passes" bash -c "stub() { HPC_CONNECTOR='$CONN' bash \"\$1/hpc/hpc.sh\" \"\${@:2}\"; }; stub '$G' submit p.py --dry-run 2>&1 | grep -q 'dry run done'"
# A nested repository (an agent worktree) is one "dir/" entry for git: not packed, not counted.
git init -q "$G/wt/agent"; head -c 3000000 /dev/urandom > "$G/wt/agent/build.bin"
out=$(stub "$G" submit p.py --dry-run 2>&1)
check "ship guard: nested repository skipped and named" bash -c "grep -q 'dry run done' <<< \"\$1\" && grep -q 'nested git repositories): wt/agent/' <<< \"\$1\"" _ "$out"
utar=$(ls -t "$G"/hpc_results/*/untracked.tar.gz | head -n 1)
check "snapshot: nested repository not in untracked.tar.gz" bash -c "tar -tzf \"\$1\" > \"\$1.list\" && ! grep -q build.bin \"\$1.list\"" _ "$utar"

# --- 2. node side ------------------------------------------------------------------------
BIN=$T/bin; mkdir -p "$BIN"
printf '#!/bin/sh\nexit 0\n' > "$BIN/module"
# Stub MATLAB: prints the environment hpc_entry would read and writes a result file.
cat > "$BIN/matlab" <<'EOF'
#!/bin/bash
echo "matlab $* | $HPC_TARGET_KIND | $HPC_MATLAB_CALL" > results/matlab.txt
[[ $HPC_MATLAB_CALL != *fail* ]]
EOF
chmod +x "$BIN"/*

# emulate <name> <request.txt dir>: job folder from a dry-run record, as upload_snapshot builds it.
emulate() {
    local run=$1 jd=$T/jobs/$2
    mkdir -p "$jd/src" "$jd/connector"
    tar -xzf "$run/src.tar.gz" -C "$jd/src"
    cp "$run/request.env" "$jd/"
    cp -r "$CONN/slurm" "$CONN/adapters" "$jd/connector/"
    echo "$jd"
}
runjob() {   # runjob <jobdir> [array task]
    (export PATH=$BIN:$PATH HPC_JOB_DIR=$1 SLURM_JOB_ID=42 SCRATCH=$T/scratch SLURM_CPUS_PER_TASK=1 USER=${USER:-$(id -un)}
     [[ -n ${2:-} ]] && export SLURM_ARRAY_TASK_ID=$2
     bash "$1/connector/slurm/job.sbatch") > "$1/log-${2:-0}.txt" 2>&1
}
mkdir -p "$T/scratch"

stub "$M" submit Probe --plot x --dry-run >/dev/null 2>&1; jd=$(emulate "$(last_run "$M")" mat)
runjob "$jd"
check "matlab job: STATUS COMPLETED" grep -q "^COMPLETED 0" "$jd/STATUS"
check "matlab job: entry point called with the call in the environment" grep -q 'hpc_entry() | name | main("Probe", Plots="x")' "$jd/out/results/matlab.txt"
check "matlab job: job.json valid" json_ok "$jd/job.json"
check "matlab job: run folder removed" bash -c "[[ -z \$(ls -A '$T/scratch') ]]"
check "matlab job: memory sampled (epoch, anon, usage, peak, source, cpu)" \
    awk -F'\t' 'NF != 6 || $1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/ || $4 !~ /^[0-9]+$/ { bad = 1 } END { exit bad || NR == 0 }' "$jd/out/mem.tsv"

sleep 1; stub "$M" submit fail_case --dry-run >/dev/null 2>&1; jd=$(emulate "$(last_run "$M")" matfail)
runjob "$jd"
check "failing job: STATUS FAILED" grep -q "^FAILED 1" "$jd/STATUS"
check "failing job: diagnostics kept" test -f "$jd/out/diag/ps.txt"

cat > "$M/scripts/w.py" <<'EOF'
import os, sys
os.makedirs("results", exist_ok=True)
open(os.path.join("results", "r-" + sys.argv[-1] + ".txt"), "w").write(" ".join(sys.argv[1:]))
sys.exit(3 if sys.argv[-1] == "bad" else 0)
EOF
printf -- '--seed 1\n--seed bad\n' > "$T/tasks2.txt"
sleep 1; stub "$M" submit scripts/w.py --array "$T/tasks2.txt" --dry-run -- --mode q >/dev/null 2>&1
jd=$(emulate "$(last_run "$M")" pyarr); cp "$T/tasks2.txt" "$jd/tasks.txt"
runjob "$jd" 1; runjob "$jd" 2
check "python task 1: arguments appended" grep -qx -- "--mode q --seed 1" "$jd/out/task-1/results/r-1.txt"
check "python task 2: exit code kept" grep -qx 3 "$jd/out/task-2/rc"
(export HPC_JOB_DIR=$jd; bash "$jd/connector/slurm/finalize.sh") > /dev/null
check "finalize: one failed task" grep -qx "FAILED 1" "$jd/STATUS"
check "finalize: tasks.tsv has both tasks" bash -c "[[ \$(wc -l < '$jd/tasks.tsv') == 3 ]]"

sleep 1; stub "$N" submit sim --dry-run -- --beta=0.1 >/dev/null 2>&1; jd=$(emulate "$(last_run "$N")" ns3)
mkdir -p "$jd/src/build/scratch/sim" "$jd/src/build/lib"
cat > "$jd/src/build/scratch/sim/ns3-dev-sim-default" <<'EOF'
#!/bin/bash
echo "$*" > scratch/sim/sim-results/out.txt   # no mkdir: job.sbatch creates HPC_OUTPUT_DIRS
EOF
printf '#!/bin/bash\nexit 9\n' > "$jd/src/build/scratch/sim/ns3-dev-sim-tests-default"
chmod +x "$jd"/src/build/scratch/sim/*
runjob "$jd"
check "ns3 job without build marker fails" grep -q "^FAILED" "$jd/STATUS"
touch "$jd/src/.hpc_built"; rm -f "$jd/STATUS"
runjob "$jd"
check "ns3 job: program binary (not tests) ran in the run folder" grep -qx -- "--beta=0.1" "$jd/out/scratch/sim/sim-results/out.txt"
check "ns3 job: STATUS COMPLETED" grep -q "^COMPLETED 0" "$jd/STATUS"

# omnetpp: a fake toolchain (setenv puts a fake opp_run on PATH; veins_launchd only listens).
TC=$T/toolchain; mkdir -p "$TC/omnetpp/bin" "$TC/veins/bin" "$TC/sumo/sumo/bin"; touch "$TC/.hpc_built"
printf 'export PATH=%q/omnetpp/bin:$PATH\n' "$TC" > "$TC/omnetpp/setenv"
cat > "$TC/omnetpp/bin/opp_run" <<'EOF2'
#!/bin/bash
mkdir -p results; { echo "cwd=$PWD"; echo "sumo=$(command -v sumo) home=$SUMO_HOME"; printf '%s\n' "$@"; } > results/args.txt
EOF2
cat > "$TC/veins/bin/veins_launchd" <<'EOF2'
import socket, sys, time
s = socket.socket(); s.bind(("127.0.0.1", int(sys.argv[sys.argv.index("-p") + 1]))); s.listen(1); time.sleep(300)
EOF2
printf '#!/bin/sh\necho "SUMO Version test"\n' > "$TC/sumo/sumo/bin/sumo"
chmod +x "$TC/omnetpp/bin/opp_run" "$TC/sumo/sumo/bin/sumo"
printf 'OPP_TC_LIBS=(%q)\nOPP_TC_NEDS=(%q)\nOPP_TC_NEDX=%q\nOPP_TC_MAKEMAKE=()\nOPP_TC_SUMO=%q\nOPP_TC_LAUNCHD=%q\n' \
    "$TC/inet/src/INET" "$TC/inet/src" "inet.examples" "$TC/sumo/sumo" "$TC/veins/bin/veins_launchd" > "$TC/toolchain.env"
sleep 1; stub "$O" submit simulations/omnetpp.ini --sumo-launchd yes --dry-run -- -c Base >/dev/null 2>&1
jd=$(emulate "$(last_run "$O")" opp); echo "$TC" > "$jd/src/.hpc_toolchain"; mkdir -p "$jd/src/src/out"; touch "$jd/src/src/out/x.o"
runjob "$jd"
check "omnetpp job without project build marker fails" grep -q "no finished project build" "$jd/log-0.txt"
touch "$jd/src/.hpc_built"; rm -f "$jd/STATUS"
runjob "$jd"
a=$jd/out/simulations/results/args.txt
check "omnetpp job: STATUS COMPLETED" grep -q "^COMPLETED 0" "$jd/STATUS"
check "omnetpp job: ran from the folder of the .ini" grep -q "^cwd=.*/simulations$" "$a"
check "omnetpp job: toolchain and project libraries loaded" bash -c "grep -qx '$TC/inet/src/INET' '$a' && grep -qx '$jd/src/src/opp' '$a'"
check "omnetpp job: NED path holds toolchain, project and .ini folder" grep -qE "^$TC/inet/src:.*/src:\.$" "$a"
check "omnetpp job: excluded NED packages passed" grep -qx "inet.examples" "$a"
check "omnetpp job: .ini then arguments, launchd port last" bash -c "tr '\n' ' ' < '$a' | grep -qE 'omnetpp.ini -c Base --\*\.manager\.port=[0-9]+ $'"
check "omnetpp job: SUMO on PATH with SUMO_HOME" grep -qx "sumo=$TC/sumo/sumo/bin/sumo home=$TC/sumo/sumo" "$a"
check "omnetpp job: veins_launchd stopped after the run" bash -c "! pgrep -f '$TC/veins/bin/[v]eins_launchd'"
check "omnetpp job: versions recorded" grep -q "SUMO Version test" "$jd/out/omnetpp_versions.txt"

# --- 3. progress (status) ----------------------------------------------------------------
P=$T/work/proj; A=$P/jobs/20260101-000000_arr; S=$P/jobs/20260101-000001_single
X=$P/sessions/20260101-000002_session; R=$P/jobs/20260101-000003_srun
mkdir -p "$A/out/task-1" "$S" "$X/inbox" "$X/running" "$R"
printf 'HPC_PROGRESS_PATTERN=%q\n' 'progress: ' > "$A/request.env"
printf 'a\nb\nc\n' > "$A/tasks.txt"
echo 0 > "$A/out/task-1/rc"
printf '{\n  "started": "2026-01-01T00:00:00+00:00",\n  "ended": "2026-01-01T01:00:00+00:00",\n}\n' > "$A/out/task-1/job.json"
printf '[job] start\n\rprogress: 10.0%% eta\rprogress: 25.0%% eta   \nwarning: noise\n' > "$A/slurm-77_2.out"
printf 'HPC_PROGRESS_PATTERN=\n' > "$S/request.env"
printf '[job] start\nSim: 10%%\b\b\b\b\b\b\b\b\bSim: 40%%' > "$S/slurm-80.out"
printf 'HPC_PROGRESS_PATTERN=%q\n' 'no match' > "$R/request.env"   # falls back to the last line
printf 'run: 7%%\n' > "$R/run.log"
echo "jobdir=$R" > "$X/running/20260101-000003_srun.req"
cat > "$BIN/squeue" <<EOF
#!/bin/bash
echo '77|N/A|PENDING|0:00|1:00:00|$A'
echo '77|2|RUNNING|30:00|4:00:00|$A'
echo '77|3|PENDING|0:00|4:00:00|$A'
echo '80|N/A|RUNNING|1:00|4:00:00|$S'
echo '81|N/A|RUNNING|2:00|8:00:00|$X'
EOF
chmod +x "$BIN/squeue"
out=$(PATH=$BIN:$PATH bash "$CONN/slurm/progress.sh" u)
check "progress: array counts" grep -q "tasks 3: done 1 (failed 0), running 1, pending 1" <<< "$out"
check "progress: array mean task time" grep -q "took 1:00:00 on average" <<< "$out"
check "progress: pattern picks the last \\\\r segment" grep -q "task 2: progress: 25.0% eta$" <<< "$out"
check "progress: finalize job folded into the array" bash -c "! grep -q finalize <<< '$out'"
check "progress: rough finish from percentage and mean" grep -q "rough finish: .*(in 2:30:00;" <<< "$out"
check "progress: \\\\b-overwritten MATLAB line" grep -qx "  Sim: 40%.*" <<< "$out"
check "progress: session shows its run" grep -q "run 20260101-000003_srun: run: 7%" <<< "$out"
out=$(PATH=$BIN:$PATH bash "$CONN/slurm/progress.sh" u "$R")
check "progress: session run selected by its job folder" bash -c "grep -q 'run: 7%' <<< '$out' && ! grep -q array <<< '$out'"
sed -i '/|3|PENDING|/d' "$BIN/squeue"
out=$(PATH=$BIN:$PATH bash "$CONN/slurm/progress.sh" u "$A")
check "progress: no pending task, finish is the slowest task's" grep -q "rough finish: .*(in 1:30:00;" <<< "$out"
out=$(PATH=$BIN:$PATH bash "$CONN/slurm/progress.sh" u /nowhere)
check "progress: run not in the queue" grep -q "/nowhere: not in the queue" <<< "$out"

# --- 4. fetch through a fake ssh that runs the remote command locally ----------------------
F=$T/fetch
mkrepo "$F" 'HPC_ADAPTERS="python"
HPC_LARGE_FILES="*.big"'
commit_all "$F"
printf 'HPC_FETCH_COMPRESS_MIN_MB=0\n' >> "$F/hpc/hpc.local.conf"
FB=$T/fetchbin; mkdir -p "$FB"
cat > "$FB/ssh" <<'EOF'
#!/bin/bash
# fake ssh: -O check succeeds, anything else runs the command after the target in a local bash.
#   FAKE_CORRUPT=1        the cluster's stream checksum differs (bytes changed on the way)
#   FAKE_SLOW=1           batch streams pause after 200 kB, so dd prints progress updates meanwhile
#   FAKE_DROP=<file>      holds n: the n-th batch stream from now breaks off after 1000 bytes
while [[ $1 == -* ]]; do [[ $1 == -O ]] && exit 0; shift 2; done
shift
cmd=${*/bash -l -s/bash -s}
if [[ $cmd == *"| sha256sum" ]]; then
    [[ -n ${FAKE_CORRUPT:-} ]] && { cat > /dev/null; echo "0000  -"; exit 0; }
elif [[ $cmd == *"tar -cf - --null"* ]]; then
    if [[ -n ${FAKE_DROP:-} && -f $FAKE_DROP ]]; then
        n=$(($(<"$FAKE_DROP") - 1)); echo "$n" > "$FAKE_DROP"
        ((n == 0)) && { bash -c "$cmd" | head -c 1000; exit 255; }
    fi
    [[ -n ${FAKE_SLOW:-} ]] && { bash -c "$cmd" | { head -c 200000; sleep 2.5; cat; }; exit; }
fi
exec bash -c "$cmd"
EOF
printf '#!/bin/bash\n[[ -n ${FAKE_SQUEUE_FAIL:-} ]] && exit 1\necho "${FAKE_QUEUE:-}" | grep .\nexit 0\n' > "$FB/squeue"
chmod +x "$FB/ssh" "$FB/squeue"
fetchrun() {   # fetchrun <tag> <data generator>: a finished remote job folder and its local record
    local rj=$T/remote/$1
    mkdir -p "$rj/out/res" "$rj/src" "$F/hpc_results/$1"
    eval "$2" > "$rj/out/res/data.txt"; head -c 1000 /dev/urandom > "$rj/out/res/logs.big"
    echo "COMPLETED 0" > "$rj/STATUS"; echo src > "$rj/src/x"; echo log > "$rj/slurm-5.out"
    echo "$rj" > "$F/hpc_results/$1/remote_dir"
    echo "$rj"
}
fstub() { PATH=$FB:$PATH stub "$F" "$@"; }
# The build log stays in the folder the preparation job built, outside the run's own folder.
rj=$(fetchrun 20260101-000000_p 'echo x'); fp=$T/remote-prep; mkdir -p "$fp/jobs/p" "$fp/builds/abc"
echo "$fp/jobs/p" > "$F/hpc_results/20260101-000000_p/remote_dir"; echo 77 > "$F/hpc_results/20260101-000000_p/prepare_jobid"
printf 'a.cc:1: error: broken\na.cc:1: error: broken\nmake: failed\n' > "$fp/builds/abc/build-77.out"
out=$(fstub log --prepare 20260101-000000_p 2>&1)
[[ $out == *"make: failed"* && $(sed '1,/errors:/d' <<< "$out" | grep -c broken) == 1 ]] \
    && pass "log --prepare: end and distinct errors of the preparation job" || fail "log --prepare" "$out"
out=$(fstub log --prepare 20260101-000000_p --lines 1 2>&1)
[[ $(grep -c '^a.cc' <<< "$(sed '/errors:/,$d' <<< "$out")") == 0 && $out == *"make: failed"* ]] \
    && pass "log --prepare --lines: shortens the end of the build log" || fail "log --prepare --lines" "$out"
rm -rf "$F/hpc_results/20260101-000000_p"
rj=$(fetchrun 20260101-000000_l 'echo x'); echo 5 > "$F/hpc_results/20260101-000000_l/jobid"; seq 1 80 > "$rj/slurm-5.out"
out=$(fstub log 20260101-000000_l 2>/dev/null)
check "log: last 50 lines by default" test "$out" == "$(seq 31 80)"
out=$(fstub log 20260101-000000_l --lines 3 2>/dev/null)
check "log --lines: that many lines" test "$out" == "$(seq 78 80)"
fstub log 20260101-000000_l --lines 3x > /dev/null 2>&1 && fail "log --lines refused without a number" || pass "log --lines refused without a number"
rm -rf "$F/hpc_results/20260101-000000_l"
# cancel: the whole array with its finalize job, or one task; scancel only records its arguments.
printf '#!/bin/bash\necho "$*" >> "%s/scancel.log"\n' "$FB" > "$FB/scancel"; chmod +x "$FB/scancel"
fetchrun 20260101-000000_c 'echo x' > /dev/null; c=$F/hpc_results/20260101-000000_c; echo 55 > "$c/jobid"
fstub cancel 20260101-000000_c --task 3 > /dev/null 2>&1 && fail "cancel --task refused for a run that is no array" || pass "cancel --task refused for a run that is no array"
echo 56 > "$c/finalize_jobid"
fstub cancel 20260101-000000_c --task 3x > /dev/null 2>&1 && fail "cancel --task refused without a number" || pass "cancel --task refused without a number"
check "cancel: nothing sent for a refused call" test ! -e "$FB/scancel.log"
fstub cancel 20260101-000000_c --task 3 > /dev/null 2>&1; fstub cancel 20260101-000000_c > /dev/null 2>&1
check "cancel --task cancels one task, cancel the array and its finalize job" \
    bash -c "[[ \$(cat '$FB/scancel.log') == \$'55_3\n55 56' ]]"
rm -rf "$c"
rj=$(fetchrun 20260101-000001_z 'yes compressible | head -c 3000000')
out=$(fstub fetch 20260101-000001_z 2>&1)
p=$F/hpc_results/20260101-000001_z/.fetch_progress
check "fetch: compressible data streamed compressed" grep -q "compressed: yes" <<< "$out"
check "fetch: files arrive intact" bash -c "yes compressible | head -c 3000000 | cmp - '$F/hpc_results/20260101-000001_z/out/res/data.txt'"
check "fetch: src not fetched" test ! -e "$F/hpc_results/20260101-000001_z/src"
check "fetch: progress file done, fewer bytes on the wire than total" \
    awk -F= '{ v[$1] = $2 } END { exit !(v["state"] == "done" && v["wire"] > 0 && v["wire"] < v["total"] && v["compressed"] == "yes") }' "$p"
check "fetch: verified files removed on the cluster, large ones too" \
    bash -c "test ! -e '$rj/out/res/data.txt' && test ! -e '$rj/out/res/logs.big' && test ! -e '$rj/out'"
check "fetch: STATUS, log, src and the checksum list stay on the cluster" \
    bash -c "test -f '$rj/STATUS' && test -f '$rj/slurm-5.out' && test -f '$rj/src/x' && ls '$rj'/.fetched/*.removed0"
check "fetch: progress file says verified and cleaned" bash -c "grep -qx verified=yes '$p' && grep -qx cleaned=yes '$p'"
check "fetch: local copy kept, with its checksum list" \
    bash -c "test -f '$F/hpc_results/20260101-000001_z/out/res/logs.big' && test -s '$F/hpc_results/20260101-000001_z/.fetch_verified'"
rj=$(fetchrun 20260101-000014_y 'yes linked | head -c 1000'); ln -s res/data.txt "$rj/out/link.txt"
fstub fetch 20260101-000014_y >/dev/null 2>&1
check "fetch: a symbolic link arrives as a link and is cleaned" \
    bash -c "[[ \$(readlink '$F/hpc_results/20260101-000014_y/out/link.txt') == res/data.txt ]] && test ! -L '$rj/out/link.txt'"
rj=$(fetchrun 20260101-000005_k 'yes keep | head -c 1000')
fstub fetch 20260101-000005_k --keep >/dev/null 2>&1
check "fetch: --keep leaves everything on the cluster" bash -c "test -f '$rj/out/res/data.txt' && test -f '$rj/out/res/logs.big'"
rj=$(fetchrun 20260101-000006_c 'yes corrupt | head -c 1000')
out=$(FAKE_CORRUPT=1 fstub fetch 20260101-000006_c 2>&1)
check "fetch: a lasting checksum mismatch fails after the retries" grep -q "fetch of 20260101-000006_c failed in batch 1 of 1 (attempt 3)" <<< "$out"
check "fetch: on a mismatch nothing is deleted on the cluster" bash -c "test -f '$rj/out/res/data.txt' && test -f '$rj/out/res/logs.big'"
check "fetch: mismatch marked in the progress file" grep -qx state=failed "$F/hpc_results/20260101-000006_c/.fetch_progress"
rj=$(fetchrun 20260101-000011_r 'yes unreadable | head -c 1000'); chmod 000 "$rj/out/res/data.txt"
out=$(fstub fetch 20260101-000011_r 2>&1)
chmod 644 "$rj/out/res/data.txt"
check "fetch: a file the cluster cannot read fails the batch" grep -q "fetch of 20260101-000011_r failed in batch 1 of 1" <<< "$out"
check "fetch: the unreadable file is not removed on the cluster" test -f "$rj/out/res/data.txt"
fetchrun 20260101-000015_n 'echo never fetched' > /dev/null
out=$(fstub list --all 2>&1)
check "list: fetched, failed and never fetched runs listed" bash -c "grep -q '20260101-000001_z' <<< \"\$1\" && grep -q '20260101-000011_r' <<< \"\$1\" && grep -q '20260101-000015_n' <<< \"\$1\"" _ "$out"
rj=$(fetchrun 20260101-000007_u 'yes unfinished | head -c 1000'); rm "$rj/STATUS"
fstub fetch 20260101-000007_u >/dev/null 2>&1
check "fetch: an unfinished run is not removed" test -f "$rj/out/res/data.txt"
check "fetch: files of an unfinished run are not recorded as verified" test ! -s "$F/hpc_results/20260101-000007_u/.fetch_verified"
rj=$(fetchrun 20260101-000012_f 'yes squeuefail | head -c 1000'); echo 4712 > "$F/hpc_results/20260101-000012_f/jobid"
FAKE_SQUEUE_FAIL=1 fstub fetch 20260101-000012_f >/dev/null 2>&1
check "fetch: a failing squeue keeps the run on the cluster" test -f "$rj/out/res/data.txt"
rj=$(fetchrun 20260101-000008_q 'yes queued | head -c 1000'); echo 4711 > "$F/hpc_results/20260101-000008_q/jobid"
FAKE_QUEUE=4711 fstub fetch 20260101-000008_q >/dev/null 2>&1
check "fetch: a run with STATUS whose job is still queued is not removed" test -f "$rj/out/res/data.txt"
rj=$(fetchrun 20260101-000009_s 'head -c 2000000 /dev/urandom')
out=$(FAKE_SLOW=1 fstub fetch 20260101-000009_s 2>&1); rc=$?
check "fetch: a transfer with progress updates succeeds" bash -c "[[ $rc == 0 ]] && grep -qx state=done '$F/hpc_results/20260101-000009_s/.fetch_progress'"
check "fetch: slow transfer arrives intact and is cleaned" test ! -e "$rj/out/res/data.txt"
rj=$(fetchrun 20260101-000010_l 'yes locked | head -c 1000')
mkdir -p "$F/hpc_results/20260101-000010_l/.fetch.lock"; echo $$ > "$F/hpc_results/20260101-000010_l/.fetch.lock/pid"
out=$(fstub fetch 20260101-000010_l 2>&1)
check "fetch: a second fetch of the same run is refused" grep -q "already running" <<< "$out"
check "fetch: the refused fetch leaves the cluster alone" test -f "$rj/out/res/data.txt"
echo 999999999 > "$F/hpc_results/20260101-000010_l/.fetch.lock/pid"
fstub fetch 20260101-000010_l >/dev/null 2>&1
check "fetch: a stale lock is taken over and released" bash -c "test ! -e '$rj/out/res/data.txt' && test ! -e '$F/hpc_results/20260101-000010_l/.fetch.lock'"
rj=$(fetchrun 20260101-000013_h 'yes foreign | head -c 1000'); L=$F/hpc_results/20260101-000013_h
mkdir -p "$L/.fetch.lock"; echo "4711 other-host.invalid" > "$L/.fetch.lock/pid"; printf 'updated=%s\nstate=running\n' "$(date +%s)" > "$L/.fetch_progress"
out=$(fstub fetch 20260101-000013_h 2>&1)
check "fetch: a fresh lock of another host is respected" bash -c "grep -q 'already running (pid 4711 on other-host.invalid)' <<< \"\$1\" && test -f '$rj/out/res/data.txt'" _ "$out"
printf 'updated=%s\nstate=running\n' "$(($(date +%s) - 1200))" > "$L/.fetch_progress"
fstub fetch 20260101-000013_h >/dev/null 2>&1
check "fetch: a stale lock of another host is taken over" test ! -e "$rj/out/res/data.txt"
printf 'HPC_FETCH_COMPRESS=auto\nHPC_FETCH_COMPRESS_MIN_MB=64\n' >> "$F/hpc/hpc.local.conf"
fetchrun 20260101-000011_m 'yes small | head -c 3000000' >/dev/null
out=$(fstub fetch 20260101-000011_m 2>&1)
check "fetch: below HPC_FETCH_COMPRESS_MIN_MB nothing is sampled" grep -q "sample ratio -, compressed: no" <<< "$out"
printf 'HPC_FETCH_BATCH_MB=1\n' >> "$F/hpc/hpc.local.conf"
rj=$(fetchrun 20260101-000012_d 'yes dropped | head -c 1500000'); head -c 1500000 /dev/urandom > "$rj/out/res/more.dat"
echo 1 > "$T/drop"
out=$(FAKE_DROP=$T/drop fstub fetch 20260101-000012_d 2>&1); rc=$?
check "fetch: a dropped batch is retried and the fetch succeeds" bash -c "[[ $rc == 0 ]] && grep -q 'attempt 2 of 3' <<< \"\$1\"" _ "$out"
check "fetch: after the retry the cluster copy is removed" test ! -e "$rj/out/res/more.dat"
printf 'HPC_FETCH_RETRIES=1\n' >> "$F/hpc/hpc.local.conf"
rj=$(fetchrun 20260101-000013_r 'yes resumed | head -c 1500000'); head -c 1500000 /dev/urandom > "$rj/out/res/more.dat"
cp "$rj/out/res/more.dat" "$T/more.dat"
echo 2 > "$T/drop"
out=$(FAKE_DROP=$T/drop fstub fetch 20260101-000013_r 2>&1)
check "fetch: a drop without retries left fails and keeps the cluster copy" \
    bash -c "grep -q 'failed in batch 2 of' <<< \"\$1\" && test -f '$rj/out/res/more.dat'" _ "$out"
out=$(fstub fetch 20260101-000013_r 2>&1)
check "fetch: the next fetch resumes (verified batch not sent again)" bash -c "grep -q ' batches ([1-9][0-9]* files, .* verified earlier)' <<< \"\$1\"" _ "$out"
check "fetch: resumed fetch is complete and intact" cmp "$T/more.dat" "$F/hpc_results/20260101-000013_r/out/res/more.dat"
check "fetch: resumed fetch removes the cluster copy" test ! -e "$rj/out/res/more.dat"
rj=$(fetchrun 20260101-000002_r 'head -c 3000000 /dev/urandom')
out=$(fstub fetch 20260101-000002_r 2>&1)
check "fetch: incompressible data sent as is" grep -q "compressed: no" <<< "$out"
check "fetch: uncompressed wire bytes are the tar stream" \
    awk -F= '{ v[$1] = $2 } END { exit !(v["state"] == "done" && v["wire"] >= 3000000) }' "$F/hpc_results/20260101-000002_r/.fetch_progress"
rj=$(fetchrun 20260101-000003_n 'yes compressible | head -c 3000000')
printf 'HPC_FETCH_COMPRESS=no\n' >> "$F/hpc/hpc.local.conf"
out=$(fstub fetch 20260101-000003_n --exclude-large 2>&1)
check "fetch: HPC_FETCH_COMPRESS=no is obeyed" grep -q "compressed: no" <<< "$out"
check "fetch: --exclude-large keeps the large file on both sides" \
    bash -c "test -e '$rj/out/res/logs.big' && test ! -e '$F/hpc_results/20260101-000003_n/out/res/logs.big'"
mkdir -p "$F/hpc_results/20260101-000004_x"; echo "$T/remote/missing" > "$F/hpc_results/20260101-000004_x/remote_dir"
out=$(fstub fetch 20260101-000004_x 2>&1)
check "fetch: a missing job folder is reported" grep -q "could not list" <<< "$out"
# --- 5. overview (JSON) ------------------------------------------------------------------
OV=$T/ov; OB=$OV/proj/jobs/20260101-000010_batch; OA=$OV/proj/jobs/20260101-000011_arr
OS=$OV/proj/sessions/20260101-000012_sess; OR=$OV/proj/jobs/20260101-000013_run
OBIN=$OV/bin; OT=$OV/toolchains/omnetpp/k1; OK=$OV/proj/builds/k2
mkdir -p "$OB/out" "$OA/out/task-1" "$OA/out/task-2" "$OS/inbox" "$OS/running" "$OR" "$OBIN" "$OT" "$OK"
echo 94 > "$OT/.hpc_building"; echo 95 > "$OK/.hpc_building"
printf '[toolchain] g100\n[toolchain] INET 4.7.0\n' > "$OT/build-94.out"
printf 'HPC_PROGRESS_PATTERN=%q\n' 'Sim: ' > "$OB/request.env"
printf '[job] start\nSim: 10%%\rSim: 45.2%% left\r' > "$OB/slurm-90.out"
printf '1765189970\t1000\t5000\t2000\tcgroup\n1765190000\t1500\t6000\t3000\tcgroup\n' > "$OB/out/mem.tsv"
printf 'HPC_PROGRESS_PATTERN=%q\n' 'progress: ' > "$OA/request.env"
printf 'a\nb\nc\nd\n' > "$OA/tasks.txt"
echo 0 > "$OA/out/task-1/rc"
printf '{\n  "started": "2026-01-01T00:00:00+00:00",\n  "ended": "2026-01-01T01:00:00+00:00",\n}\n' > "$OA/out/task-1/job.json"
printf 'progress: 25.0%% eta\r' > "$OA/slurm-91_2.out"
printf '1765190000\t700\t900\t800\tcgroup\n' > "$OA/out/task-2/mem.tsv"
printf 'HPC_PROGRESS_PATTERN=\n' > "$OR/request.env"
printf 'run: 7%%\n' > "$OR/run.log"
echo "jobdir=$OR" > "$OS/running/20260101-000013_run.req"
cat > "$OBIN/squeue" <<EOF
#!/bin/bash
if [[ "\$*" == *tres-alloc* ]]; then
echo '90   N/A   cpu=4,mem=16000M,node=1,billing=4'
echo '91   2     cpu=2,mem=4000M,node=1'
elif [[ "\$*" == *%F* ]]; then
echo '90|N/A|RUNNING|8:43|4:00:00|$OB|4|4000M|g175|None'
echo '91|N/A|PENDING|0:00|1:00:00|$OA|1|1000M|n/a|Dependency'
echo '91|2|RUNNING|30:00|4:00:00|$OA|2|2000Mc|g100|None'
echo '91|3|PENDING|0:00|4:00:00|$OA|2|2000Mc|n/a|Priority'
echo '91|4|PENDING|0:00|4:00:00|$OA|2|2000Mc|n/a|Priority'
echo '92|N/A|RUNNING|1-01:00:00|2-00:00:00|$OS|1|4G|g101|None'
echo '93|N/A|PENDING|0:00|1:00:00|/work/x/other|1|1000M|n/a|Resources|other'
echo '94|N/A|RUNNING|0:10|3:00:00|$OT|16|2000M|g100|None|omnetpp_toolchain'
echo '95|N/A|PENDING|0:00|1:00:00|$OK|16|2000M|n/a|Dependency|omnetpp_build'
echo '96|N/A|PENDING|0:00|0:10:00|/home/u|1|1000M|n/a|Priority|probe'
else
printf 'RUNNING\nRUNNING\nRUNNING\nPENDING\n'
fi
EOF
cat > "$OBIN/sinfo" <<'EOF'
#!/bin/bash
echo 'g100|mixed|8/8/0/16|128000|90000|std*|OS9'
echo 'g100|mixed|8/8/0/16|128000|90000|long|OS9'
echo 'g101|idle|0/16/0/16|128000|N/A|std*|(null)'
EOF
cat > "$OBIN/sstat" <<'EOF'
#!/bin/bash
exit 0
EOF
cat > "$OBIN/lfs" <<'EOF'
#!/bin/bash
echo '/work/u 1234* 2000 3000 0 - 0 - 0 -'
EOF
cat > "$OBIN/sacct" <<'EOF'
#!/bin/bash
echo '50|job|COMPLETED|2026-12-01T10:00:00|2026-12-01T10:01:00|2026-12-01T11:01:00|3600|4|03:00:00|4000Mc|g100|/work/u/proj/jobs/tagx|0:0|'
echo '50.batch|batch|COMPLETED|2026-12-01T10:01:00|2026-12-01T10:01:00|2026-12-01T11:01:00|3600|4|03:00:00||g100||0:0|1024K'
echo '51_2|job|FAILED|2026-12-02T10:00:00|Unknown|Unknown|0|1|00:00:00|1G|None assigned|/elsewhere|1:0|'
EOF
chmod +x "$OBIN"/*
ovrun() { WORK=/work/u PATH=$OBIN:$PATH python3 "$CONN/slurm/overview.py" u "$@"; }
# ovtest <python expression over d (the JSON) and run(jobid)>: true when the expression holds
ovtest() {
    python3 -c 'import json,sys
d=json.loads(sys.stdin.read().strip().splitlines()[-1])
run=lambda j: next(r for r in d["runs"] if r["jobid"]==j)
sys.exit(0 if eval(sys.argv[1]) else 1)' "$1" <<< "$ov"
}
ov=$(ovrun)
check "overview: valid JSON, user" ovtest 'd["user"]=="u"'
check "overview: batch pct from pattern and \\r segment" ovtest 'run("90")["progress"]["pct"]==45.2'
check "overview: batch kind, project, tag" ovtest 'run("90")["kind"]=="batch" and run("90")["project"]=="proj" and run("90")["tag"]=="20260101-000010_batch"'
check "overview: batch mem current, peak, series from mem.tsv" ovtest 'run("90")["mem"]=={"current_bytes":1500,"peak_bytes":1500,"source":"cgroup","series":[[1765189970,1000],[1765190000,1500]]}'
check "overview: batch limits, memory, elapsed" ovtest 'run("90")["limit_s"]==14400 and run("90")["req_mem_mb"]==16000 and run("90")["elapsed_s"]==523'
check "overview: array task counts" ovtest 'run("91")["tasks"]["total"]==4 and run("91")["tasks"]["done"]==1 and run("91")["tasks"]["running"]==1 and run("91")["tasks"]["pending"]==2'
check "overview: array mean, least/most pct, memory of running tasks" ovtest 'run("91")["tasks"]["mean_s"]==3600 and run("91")["tasks"]["least_pct"]==25.0 and run("91")["tasks"]["most_pct"]==25.0 and run("91")["mem"]["current_bytes"]==700 and run("91")["mem"]["peak_bytes"]==700'
check "overview: array eta" ovtest 'abs(run("91")["tasks"]["eta_epoch"]-d["time"]-(5400+2*3600))<=1'
check "overview: request from tres-alloc (job total), %m only without it" ovtest 'run("90")["req_mem_mb"]==16000 and run("93")["req_mem_mb"]==1000'
check "overview: array overall progress and per-task memory" ovtest 'run("91")["tasks"]["overall_pct"] is not None and run("91")["mem"]["task_current_max_bytes"]==700 and run("91")["mem"]["tasks_sampled"]==1'
check "overview: array per-CPU memory, one row per folder" ovtest 'run("91")["req_mem_mb"]==4000 and len([r for r in d["runs"] if r["kind"]=="array"])==1'
check "overview: session shows its run" ovtest 'run("92")["kind"]=="session" and run("92")["session_run"]=="20260101-000013_run" and run("92")["progress"]["pct"]==7.0'
check "overview: foreign job by state and name only" ovtest 'run("93")["kind"]=="foreign" and run("93")["project"] is None and run("93")["reason"]=="Resources" and run("93")["tag"]=="other"'
check "overview: toolchain build with its log line" ovtest 'run("94")["kind"]=="build" and run("94")["project"]=="toolchain" and run("94")["tag"]=="omnetpp k1" and run("94")["progress"]["line"]=="[toolchain] INET 4.7.0"'
check "overview: project build of its project" ovtest 'run("95")["kind"]=="build" and run("95")["project"]=="proj" and run("95")["tag"]=="build k2"'
check "overview: probe job named" ovtest 'run("96")["kind"]=="probe"'
check "overview: nodes deduplicated across partitions" ovtest 'len(d["nodes"])==2 and d["nodes"][0]["partitions"]=="std,long" and d["nodes"][0]["cpus_alloc"]==8 and d["nodes"][0]["cpus_total"]==16 and d["nodes"][1]["free_mem_mb"] is None'
check "overview: queue counts" ovtest 'd["queue"]=={"running_jobs":3,"pending_jobs":1}'
check "overview: quota" ovtest 'd["quota"]=={"used_kb":1234,"limit_kb":3000,"path":"/work/u"}'
ov=$(ovrun --history 0)
check "overview: history with max_rss from the .batch step" ovtest 'len(d["jobs"])==2 and d["jobs"][0]["max_rss_bytes"]==1048576 and d["jobs"][0]["req_mem_mb"]==16000 and d["jobs"][0]["elapsed_s"]==3600 and d["jobs"][0]["total_cpu_s"]==10800 and d["jobs"][0]["tag"]=="tagx" and d["jobs"][0]["project"]=="proj"'
check "overview: history keeps unknown fields null" ovtest 'd["jobs"][1]["jobid"]=="51_2" and d["jobs"][1]["end"] is None and d["jobs"][1]["max_rss_bytes"] is None and d["jobs"][1]["project"] is None'
check "overview.py compiles" python3 -c 'import sys; compile(open(sys.argv[1]).read(), sys.argv[1], "exec")' "$CONN/slurm/overview.py"
check "hpc.sh syntax" bash -n "$CONN/hpc.sh"
# --- progress of logs with simulated time (OMNeT++), overview.py and progress.sh ----------
SP=$T/sim/proj; SB=$SP/jobs/20260101-000020_est; SN=$SP/jobs/20260101-000021_noest
SE=$SP/jobs/20260101-000022_end; SR=$SP/jobs/20260101-000023_two; SA=$SP/jobs/20260101-000024_arr
SL=$SP/jobs/20260101-000025_long; SM=$SP/jobs/20260101-000026_many; SBIN=$T/simbin
mkdir -p "$SB" "$SN" "$SE" "$SR" "$SA/out/task-1" "$SA/out/task-5" "$SM" "$SBIN"
for d in "$SB" "$SN" "$SE" "$SR" "$SA" "$SL" "$SM"; do mkdir -p "$d"; printf 'HPC_PROGRESS_PATTERN=\n' > "$d/request.env"; done
event() {   # event <t> <elapsed s> <percent>: the lines OMNeT++ prints with each status
    printf '** Event #9   t=%s   Elapsed: %ss (0m 00s)  %s%% completed  (%s%% total)\n     Speed:     ev/sec=1   simsec/sec=1\n' "$1" "$2" "$3" "$3"
}
# warm-up: 520 of 647 simulated seconds in 1700 s, then 0.01 s/s
simlog() {
    local i t
    event 0 1.7e-05 0; event 520 1700 80
    for ((i = 1; i <= ${1:-8}; i++)); do t=$((520 + 10 * i)); event "$t" $((1700 + 1000 * i)) $((100 * t / 647)); done
    echo "Warning: noise"
}
simlog > "$SB/slurm-60.out"
{ event 0 1.7e-05 0; event 520.05 17 80; } > "$SN/slurm-61.out"
{ simlog; event 647 14400 100; } > "$SE/slurm-62.out"
{ simlog; event 0 1.5e-05 0; event 100 10 15; event 200 20 30; } > "$SR/slurm-63.out"
printf 'x\ny z\n%0250d\nw\nv\nu\n' 0 > "$SA/tasks.txt"
echo 0 > "$SA/out/task-1/rc"; echo 1 > "$SA/out/task-5/rc"
printf '{\n  "started": "2026-01-01T00:00:00+00:00",\n  "ended": "2026-01-01T01:00:00+00:00",\n}\n' > "$SA/out/task-1/job.json"
event 1 1 1 > "$SA/slurm-64_1.out"
simlog > "$SA/slurm-64_2.out"
cp "$SN/slurm-61.out" "$SA/slurm-64_3.out"
{ for ((i = 0; i < 150; i++)); do event $((100 + i)) $((10 * i + 10)) $(((100 + i) / 10)); done; } > "$SL/slurm-65.out"
seq 1 305 > "$SM/tasks.txt"
for f in "$SB"/*.out "$SN"/*.out "$SE"/*.out "$SR"/*.out "$SA"/*.out "$SL"/*.out; do touch -d '+1 hour' "$f"; done   # log age 0
cat > "$SBIN/squeue" <<EOF
#!/bin/bash
[[ "\$*" == *tres-alloc* ]] && exit 0
rows() {
echo '60|N/A|RUNNING|2:41:40|8:00:00|$SB'
echo '61|N/A|RUNNING|0:17|8:00:00|$SN'
echo '62|N/A|RUNNING|4:00:00|8:00:00|$SE'
echo '63|N/A|RUNNING|0:20|8:00:00|$SR'
echo '64|2|RUNNING|2:41:40|8:00:00|$SA'
echo '64|3|RUNNING|0:17|8:00:00|$SA'
echo '64|4|PENDING|0:00|8:00:00|$SA'
echo '65|N/A|RUNNING|0:25:00|8:00:00|$SL'
echo '66|N/A|PENDING|0:00|8:00:00|$SM'
}
if [[ "\$*" == *%C* ]]; then rows | sed 's/$/|1|1000M|g100|None/'; else rows; fi
EOF
chmod +x "$SBIN/squeue"
ov=$(PATH=$SBIN:$PATH python3 "$CONN/slurm/overview.py" u)
out=$(PATH=$SBIN:$PATH bash "$CONN/slurm/progress.sh" u)
check "sim overview: simulated end, rate and time left from the recent samples" ovtest \
    'abs(run("60")["progress"]["sim"]["limit"]-647)<1 and run("60")["progress"]["sim"]["rate"]==0.01 and run("60")["progress"]["sim"]["pct"]==92 and abs(run("60")["progress"]["eta_s"]-4700)<100'
check "sim overview: share of the run time, not the simulated percentage" ovtest \
    'abs(run("60")["progress"]["pct"]-100.0*9700/(9700+run("60")["progress"]["eta_s"]))<0.1'
check "sim overview: no estimate from the warm-up alone" ovtest \
    'run("61")["progress"]["pct"] is None and run("61")["progress"]["eta_s"] is None and run("61")["progress"]["sim"]["rate"] is None and abs(run("61")["progress"]["sim"]["limit"]-646)<0.5'
check "sim overview: at 100 % nothing left, capped at 99 while running" ovtest \
    'run("62")["progress"]["eta_s"]==0 and run("62")["progress"]["pct"]==99 and run("62")["progress"]["sim"]["limit"]==647'
check "sim overview: a further run in the log starts over" ovtest \
    'abs(run("63")["progress"]["sim"]["limit"]-656)<1 and run("63")["progress"]["sim"]["rate"]==10'
check "sim overview: other logs have null sim and eta_s" bash -c "python3 -c 'import json,sys
d=json.loads(sys.argv[1].strip().splitlines()[-1]); p=d[\"runs\"][0][\"progress\"]
sys.exit(0 if p[\"sim\"] is None and p[\"eta_s\"] is None and p[\"pct\"]==45.2 else 1)' \"\$1\"" _ "$(ovrun)"
# the text progress.sh prints, rebuilt from the overview's numbers: both scripts agree
agree() {
    python3 -c 'import json,sys
d=json.loads(sys.argv[1].strip().splitlines()[-1])
p=next(r for r in d["runs"] if r["jobid"]==sys.argv[2])["progress"]
s=p["sim"]; f=lambda x: "%.3g"%x if x<100 else "%.0f"%x
if p["eta_s"] is None:
    want="no estimate yet (simulated %s%s s)"%(f(s["t"]), " of about "+f(s["limit"]) if s["limit"] else "")
else:
    e=p["eta_s"]
    want="%d:%02d:%02d left (simulated %s of %s s%s)"%(e//3600, e%3600//60, e%60, f(s["t"]), f(s["limit"]), ", %s s/s"%f(s["rate"]) if s["rate"] else "")
    share=float(sys.argv[3].split("about ")[1].split(" %")[0])
    sys.exit(0 if want in sys.argv[3] and abs(share-p["pct"])<=0.51 else 1)
sys.exit(0 if want in sys.argv[3] else 1)' "$ov" "$1" "$(grep -A1 "job $1," <<< "$out" | tail -n 1)"
}
for j in 60 61 62 63 65; do check "sim progress: progress.sh agrees with overview.py (job $j)" agree "$j"; done
check "sim progress: estimate line" grep -q "about 68 % of the run time, 1:17:.. left (simulated 600 of 647 s, 0.01 s/s)" <<< "$out"
check "sim progress: no estimate line" grep -q "no estimate yet (simulated 520 of about 646 s)" <<< "$out"
check "sim progress: least advanced task by the share of the run time" grep -q "least advanced: task 2: about 68 %" <<< "$out"
check "sim progress: rough finish from the same time left" grep -qE "rough finish: .*\(in 1:3[0-9]:[0-9]{2};" <<< "$out"
check "sim overview: array tasks, running ones first" ovtest \
    '[(t["task"], t["state"]) for t in run("64")["tasks"]["list"]]==[(2,"RUNNING"),(3,"RUNNING"),(1,"COMPLETED"),(4,"PENDING"),(5,"FAILED"),(6,"UNKNOWN")] and run("64")["tasks"]["list_truncated"] is False'
check "sim overview: task arguments, progress and elapsed time" ovtest \
    '[t["args"] for t in run("64")["tasks"]["list"]][:2]==["y z","0"*200] and run("64")["tasks"]["list"][0]["eta_s"]==run("60")["progress"]["eta_s"] and run("64")["tasks"]["list"][0]["elapsed_s"]==9700 and run("64")["tasks"]["list"][1]["pct"] is None and run("64")["tasks"]["list"][2]["elapsed_s"]==3600'
check "sim overview: logs of finished tasks are not read" ovtest \
    'run("64")["tasks"]["list"][2]["line"] is None and run("64")["tasks"]["list"][2]["sim"] is None'
check "sim overview: the array's least and most advanced use the share" ovtest \
    'run("64")["tasks"]["least_pct"]==run("64")["tasks"]["most_pct"]==run("60")["progress"]["pct"]'
check "sim overview: the array's overall progress weights the tasks by run time" ovtest \
    '51 < run("64")["tasks"]["overall_pct"] < 55'
check "sim overview: at most 300 tasks listed" ovtest \
    'len(run("66")["tasks"]["list"])==300 and run("66")["tasks"]["list_truncated"] is True and run("66")["tasks"]["total"]==305'
touch -d '10 minutes ago' "$SB/slurm-60.out"
ov=$(PATH=$SBIN:$PATH python3 "$CONN/slurm/overview.py" u)
out=$(PATH=$SBIN:$PATH bash "$CONN/slurm/progress.sh" u "$SB")
check "sim overview: the log's age counts as run time" ovtest 'abs(run("60")["progress"]["eta_s"]-4100)<100'
check "sim progress: agrees with overview.py on an old log" bash -c "grep -qE 'about 7[0-9] % of the run time, 1:0[789]:[0-9]{2} left' <<< \"\$1\"" _ "$out"

# --- 6. dashboard server ----------------------------------------------------------------
while read -r name res; do
    [[ $res == ok ]] && pass "dashboard: $name" || fail "dashboard: $name"
done < <(python3 "$CONN/tests/dashboard_test.py" -v 2>&1 | sed -nE 's/^(test_[a-z_0-9]+) \(.*\) \.\.\. (.*)$/\1 \2/p; s/^(test_[a-z_0-9]+) \(.*\)$/\1 x/p' | sort -u -k1,1)

echo "$((checks - fails)) of $checks checks passed"
((fails == 0))
