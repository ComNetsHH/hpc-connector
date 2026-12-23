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
# A log with OMNeT++ event lines (t=, Elapsed:, "% completed") is read differently: that percentage is
# simulated time, so the share of the run time and the time left come from the recent simulation rate.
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
# sim_of <log>: "<share of the run time|->|<seconds left|->|<text>" of a log with OMNeT++ event lines,
# nothing for other logs.
sim_of() {
    [[ -f $1 ]] || return 0
    local age=$((now - $(stat -c %Y "$1")))
    ((age > 0)) || age=0
    # as in overview.py, the line cut by the start of the tail is dropped
    if (($(stat -c %s "$1") > 16384)); then tail -c 16384 "$1" | sed 1d; else cat "$1"; fi \
        | tr '\r\b' '\n\n' | awk -v age="$age" '
        function f(x) { return sprintf(x < 100 ? "%.3g" : "%.0f", x) }
        {
            if (!match($0, /(^|[ \t])t=[0-9]+(\.[0-9]+)?([eE][-+]?[0-9]+)?/)) next
            s = substr($0, RSTART, RLENGTH); sub(/.*t=/, "", s); t = s + 0
            if (!match($0, /Elapsed: [0-9]+(\.[0-9]+)?([eE][-+]?[0-9]+)?s/)) next
            e = substr($0, RSTART + 9, RLENGTH - 10) + 0
            if (!match($0, /[0-9]+% completed/)) next
            p = substr($0, RSTART, RLENGTH) + 0
            if (n && (t < T[n] || e < E[n])) n = 0   # a further run in the same log
            ++n; T[n] = t; E[n] = e; P[n] = p
        }
        END {
            if (!n) exit
            t = T[n]; e = E[n]; p = P[n]
            # The percentage is truncated: each sample puts the simulated end into (100t/(p+1), 100t/p].
            for (i = 1; i <= n; i++) if (P[i] > 0) {
                a = 100 * T[i] / (P[i] + 1); b = 100 * T[i] / P[i]
                if (!known || a > lo) lo = a
                if (!known || b < hi) hi = b
                known = 1
            }
            if (p >= 100) { limit = t; known = 1 } else if (known) limit = (lo + hi) / 2
            # simulated seconds per wall second over the second half of the elapsed time, past the warm-up
            for (i = 1; i < n && E[i] < e / 2; i++);
            if (i < n && e > E[i] && t > T[i]) rate = (t - T[i]) / (e - E[i])
            if (p >= 100) left = 0
            else if (known && rate) { left = (limit - t) / rate - age; if (left < 0) left = 0 }
            else {
                printf "-|-|no estimate yet (simulated %s%s s)\n", f(t), known ? " of about " f(limit) : ""
                exit
            }
            share = e + age + left > 0 ? 100 * (e + age) / (e + age + left) : 99
            if (share > 99) share = 99
            s = int(left)
            printf "%.1f|%d|about %.0f %% of the run time, %d:%02d:%02d left (simulated %s of %s s%s)\n",
                share, s, share, s / 3600, s % 3600 / 60, s % 60, f(t), f(limit), rate ? ", " f(rate) " s/s" : ""
        }'
}
# status_line <log> <pattern>: what is shown for one log
status_line() {
    local sim
    sim=$(sim_of "$1")
    if [[ -n $sim ]]; then echo "${sim##*|}"; else progress_line "$1" "$2"; fi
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
    local task state el log sim line pct rem remsum=0 nrem=0 maxrem=0 projsum=0 nproj=0 lo='' hi='' lo_line='' hi_line=''
    local none_task='' none_line=''
    while IFS='|' read -r _ task state el _ _; do
        case $state in PENDING) ((++pend)); continue ;; RUNNING) ((++run)) ;; *) continue ;; esac
        el=$(secs "$el")
        log=$dir/slurm-${aid}_$task.out
        sim=$(sim_of "$log"); rem=''
        if [[ -n $sim ]]; then
            IFS='|' read -r pct rem line <<< "$sim"
            [[ $rem == - ]] && rem=''
            [[ $pct == - ]] && { pct=''; [[ -n $none_task ]] || { none_task=$task; none_line=$line; }; }
        else
            line=$(progress_line "$log" "$pat")
            pct=$(pct_of "$line")
            if [[ -n $pct ]] && awk -v p="$pct" 'BEGIN { exit !(p >= 1) }'; then
                rem=$(awk -v e="$el" -v p="$pct" 'BEGIN { printf "%d", e * (100 - p) / p }')
            fi
        fi
        if [[ -n $rem ]]; then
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
    elif [[ -n $none_task ]]; then
        echo "  least advanced: task $none_task: $none_line"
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
        echo "  run $(basename "$jd"): $(status_line "$jd/run.log" "$(pattern_of "$jd")")$(log_age "$jd/run.log")"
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
        [[ $state == RUNNING ]] && echo "  $(status_line "$dir/slurm-$aid.out" "$(pattern_of "$dir")")$(log_age "$dir/slurm-$aid.out")"
    else
        echo "$dir  job $aid, $state (not an hpc-connector run)"
    fi
done <<< "$rows"
((${#seen[@]})) || echo "${only:+$only: }not in the queue"
exit 0
