#!/bin/bash
# Duplicated in overview.py (JSON, same grouping and progress rules); keep both in step.
# Progress of the user's runs in the SLURM queue, read on the login node: progress.sh <user> [jobdir].
# hpc.sh status pipes it over SSH; it reads only what jobs write anyway (logs, out/, tasks.txt).
#
# Per run (one SLURM working directory = one job folder, session folder or foreign job):
#   single job: state, elapsed of limit, the last progress line of its log and the log's age
#   array:      tasks done/failed/running/pending, mean time of the finished tasks, the least and the
#               most advanced running task, and a rough finish time
#   session:    the progress line of the run it executes
# The progress line is the last segment of the log tail after splitting at \n, \r and \b, so lines a
# program overwrites in place (\r in C++, \b runs in MATLAB) count; HPC_PROGRESS_PATTERN of the run's
# request.env (extended regex) picks the last matching segment instead. Its first "<number>%" is the
# task's completed fraction. A job folder not made by hpc-connector is listed by state only.
set -uo pipefail
user=$1 only=${2:-}
now=$(date +%s)

secs() {   # SLURM time ([D-][HH:]MM:SS) to seconds
    local t=$1 d=0 h=0 m=0 s=0 p
    [[ $t == *-* ]] && { d=${t%%-*}; t=${t#*-}; }
    IFS=: read -ra p <<< "$t"
    case ${#p[@]} in 3) h=${p[0]} m=${p[1]} s=${p[2]} ;; 2) m=${p[0]} s=${p[1]} ;; 1) s=${p[0]} ;; esac
    echo $((10#$d * 86400 + 10#$h * 3600 + 10#$m * 60 + 10#$s))
}
hms() { printf '%d:%02d:%02d' $(($1 / 3600)) $(($1 % 3600 / 60)) $(($1 % 60)); }

# progress_line <log> <pattern>: the last segment matching the pattern, else the last segment (a run
# still setting up), trailing blanks cut, at most 200 characters.
progress_line() {
    [[ -f $1 ]] || return 0
    local seg hit=''
    seg=$(tail -c 16384 "$1" | tr '\r\b' '\n\n' | grep -a '[^[:space:]]')
    [[ -n $2 ]] && hit=$(grep -a -E -- "$2" <<< "$seg" | tail -n 1)
    [[ -n $hit ]] || hit=$(tail -n 1 <<< "$seg")
    sed 's/[[:space:]]*$//' <<< "$hit" | cut -c1-200
}
log_age() { [[ -f $1 ]] && echo " (log $(hms $((now - $(stat -c %Y "$1")))) old)"; }
pct_of() { grep -o -E '[0-9]+(\.[0-9]+)?%' <<< "$1" | head -n 1 | tr -d %; }
pattern_of() { [[ -f $1/request.env ]] && (source "$1/request.env" 2>/dev/null; echo "${HPC_PROGRESS_PATTERN:-}"); }
label() { local p=${1%/}; echo "$(basename "$(dirname "$(dirname "$p")")")/$(basename "$p")"; }

# array <dir> <array job id> <squeue rows of it>
array_report() {
    local dir=$1 aid=$2 rows=$3 pat total done=0 failed=0 run=0 pend=0 f st en sum=0 nfin=0 mean=0
    pat=$(pattern_of "$dir")
    total=$(grep -c '[^[:space:]]' "$dir/tasks.txt")
    for f in "$dir"/out/task-*/rc; do
        [[ -f $f ]] || continue
        ((++done)); [[ $(<"$f") == 0 ]] || ((++failed))
        st=$(sed -n 's/.*"started": "\(.*\)".*/\1/p' "${f%rc}job.json" 2>/dev/null)
        en=$(sed -n 's/.*"ended": "\(.*\)".*/\1/p' "${f%rc}job.json" 2>/dev/null)
        [[ -n $st && -n $en ]] && { ((sum += $(date -d "$en" +%s) - $(date -d "$st" +%s))); ((++nfin)); }
    done
    ((nfin > 0)) && mean=$((sum / nfin))
    # Running tasks: elapsed, fraction from the progress line, projected remaining time.
    local task state el line pct rem remsum=0 nrem=0 maxrem=0 projsum=0 nproj=0 lo='' hi='' lo_line='' hi_line=''
    while IFS='|' read -r _ task state el _ _; do
        case $state in PENDING) ((++pend)); continue ;; RUNNING) ((++run)) ;; *) continue ;; esac
        el=$(secs "$el")
        line=$(progress_line "$dir/slurm-${aid}_$task.out" "$pat")
        pct=$(pct_of "$line"); rem=''
        if [[ -n $pct ]] && awk -v p="$pct" 'BEGIN { exit !(p >= 1) }'; then
            rem=$(awk -v e="$el" -v p="$pct" 'BEGIN { printf "%d", e * (100 - p) / p }')
            ((projsum += el + rem, ++nproj))
        elif ((mean > 0)); then
            rem=$((mean > el ? mean - el : 0))
        fi
        [[ -n $rem ]] && ((remsum += rem, ++nrem, maxrem = rem > maxrem ? rem : maxrem))
        if [[ -n $pct ]]; then
            if [[ -z $lo ]] || awk -v a="$pct" -v b="${lo%% *}" 'BEGIN { exit !(a < b) }'; then lo="$pct $task"; lo_line=$line; fi
            if [[ -z $hi ]] || awk -v a="$pct" -v b="${hi%% *}" 'BEGIN { exit !(a > b) }'; then hi="$pct $task"; hi_line=$line; fi
        fi
    done <<< "$rows"
    echo "$(label "$dir")  array $aid"
    echo "  tasks $total: done $done (failed $failed), running $run, pending $pend"
    ((nfin > 0)) && echo "  finished tasks took $(hms "$mean") on average ($nfin tasks)"
    if [[ -n $lo ]]; then
        echo "  least advanced: task ${lo#* }: $lo_line"
        [[ $hi != "$lo" ]] && echo "  most advanced:  task ${hi#* }: $hi_line"
    elif ((run > 0)); then
        echo "  no progress line in the logs of the running tasks"
    fi
    # Rough finish: the remaining work spread over as many tasks as run now, but not before the slowest
    # running task ends; pending tasks take the mean of the finished ones, or else the projected total
    # of the running ones.
    local per=$mean
    ((per == 0 && nproj > 0)) && per=$((projsum / nproj))
    if ((run > 0 && nrem == run && (pend == 0 || per > 0))); then
        local eta=$(((remsum + pend * per) / run))
        ((eta < maxrem)) && eta=$maxrem
        echo "  rough finish: $(date -d "@$((now + eta))" '+%Y-%m-%d %H:%M') (in $(hms "$eta"); assumes $run tasks at a time)"
    elif ((run > 0 || pend > 0)); then
        echo "  rough finish: unknown until a task reports a percentage or ends"
    fi
}

# session <dir>: the run it executes now, from running/<tag>.req (jobdir=...).
session_report() {
    local dir=$1 state=$2 el=$3 lim=$4 req jd
    echo "$(label "$dir")  session, $state $el of $lim"
    for req in "$dir"/running/*.req; do
        [[ -f $req ]] || { echo "  idle (no run executing)"; continue; }
        jd=$(sed -n 's/^jobdir=//p' "$req")
        echo "  run $(basename "$jd"): $(progress_line "$jd/run.log" "$(pattern_of "$jd")")$(log_age "$jd/run.log")"
    done
}

echo "[progress]"   # hpc.sh drops what the login profile printed before this line
rows=$(squeue -u "$user" -h -r -o '%F|%K|%T|%M|%l|%Z' 2>/dev/null) || { echo "squeue failed"; exit 1; }
declare -A seen=()
while IFS='|' read -r aid task state el lim dir; do
    [[ -n $dir ]] || continue
    if [[ -n $only && $dir != "$only" ]]; then   # a session run is found through its session's folder
        grep -qsxF "jobdir=$only" "$dir"/running/*.req || continue
    fi
    [[ -n ${seen[$dir]:-} ]] && continue
    # An array's finalize job shares its folder: report the array, or the finalize job once it is alone.
    if [[ -f $dir/tasks.txt && $task == N/A ]] \
        && awk -F'|' -v d="$dir" '$6 == d && $2 != "N/A" { f = 1 } END { exit !f }' <<< "$rows"; then
        continue
    fi
    seen[$dir]=1
    if [[ -d $dir/inbox && -d $dir/running ]]; then
        session_report "$dir" "$state" "$el" "$lim"
    elif [[ -f $dir/request.env && -f $dir/tasks.txt && $task != N/A ]]; then
        array_report "$dir" "$aid" "$(awk -F'|' -v d="$dir" '$6 == d && $2 != "N/A"' <<< "$rows")"
    elif [[ -f $dir/tasks.txt ]]; then
        echo "$(label "$dir")  array done, finalize job $aid $state"
    elif [[ -f $dir/request.env ]]; then
        echo "$(label "$dir")  job $aid, $state $el of $lim"
        [[ $state == RUNNING ]] && echo "  $(progress_line "$dir/slurm-$aid.out" "$(pattern_of "$dir")")$(log_age "$dir/slurm-$aid.out")"
    else
        echo "$dir  job $aid, $state (not an hpc-connector run)"
    fi
done <<< "$rows"
((${#seen[@]})) || echo "${only:+$only: }not in the queue"
exit 0
