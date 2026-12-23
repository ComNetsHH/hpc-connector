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

# Memory sampler of a SLURM job, sourced by slurm/job.sbatch and adapters/matlab/session.sbatch.
# mem_sampler_start <file> appends every HPC_MEM_INTERVAL seconds (0: off) one line
#   <epoch> <anon bytes> <usage bytes> <peak bytes> <source> <CPU time µs>   (tab-separated)
# and mem_sampler_stop ends it after one last sample. anon is process memory without page cache,
# usage includes the cache. Source: the job's cgroup (v2, else v1), else the RSS sum of this
# script's process tree ("ps"; peak is then the running maximum of the samples). CPU time is the
# cgroup's cumulative usage (empty if unreadable); sacct has none on the TUHH cluster (FACTS.md).

mem_sampler_pid=

# mem_sample <pid of the job script> <previous peak>: prints one sample line.
mem_sample() {
    local root=$1 prev=$2 cg='' d anon usage peak cpu
    cg=$(sed -n 's/^0:://p' /proc/self/cgroup 2>/dev/null)
    d=/sys/fs/cgroup$cg
    if [[ -n $cg && -r $d/memory.current && -r $d/memory.stat ]]; then
        anon=$(awk '$1 == "anon" {print $2; exit}' "$d/memory.stat")
        usage=$(<"$d/memory.current")
        peak=$( [[ -r $d/memory.peak ]] && cat "$d/memory.peak")
        [[ -z $peak ]] && peak=$((usage > prev ? usage : prev))   # kernel without memory.peak
        cpu=$(awk '$1 == "usage_usec" {print $2; exit}' "$d/cpu.stat" 2>/dev/null)
        printf '%s\t%s\t%s\t%s\tcgroup2\t%s\n' "$(date +%s)" "${anon:-$usage}" "$usage" "${peak:-$usage}" "$cpu"
        return
    fi
    cg=$(awk -F: '$2 ~ /(^|,)memory(,|$)/ {print $3; exit}' /proc/self/cgroup 2>/dev/null)
    d=/sys/fs/cgroup/memory$cg
    if [[ -n $cg && -r $d/memory.usage_in_bytes && -r $d/memory.stat ]]; then
        anon=$(awk '$1 == "total_rss" {print $2; exit}' "$d/memory.stat")
        usage=$(<"$d/memory.usage_in_bytes")
        peak=$(cat "$d/memory.max_usage_in_bytes" 2>/dev/null)
        [[ -z $peak ]] && peak=$((usage > prev ? usage : prev))
        cpu=$(awk -F: '$2 ~ /(^|,)cpuacct(,|$)/ {print $2 ":" $3; exit}' /proc/self/cgroup 2>/dev/null)
        cpu=$(cat "/sys/fs/cgroup/${cpu%%:*}${cpu#*:}/cpuacct.usage" 2>/dev/null)   # ns
        [[ -n $cpu ]] && cpu=$((cpu / 1000))
        printf '%s\t%s\t%s\t%s\tcgroup1\t%s\n' "$(date +%s)" "${anon:-$usage}" "$usage" "${peak:-$usage}" "$cpu"
        return
    fi
    anon=$(ps -e -o pid=,ppid=,rss= | awk -v r="$root" '
        { par[$1] = $2; rss[$1] = $3 }
        END {
            for (p in par) { q = p; while (q in par && q != r && q > 1) q = par[q]; if (q == r) s += rss[p] }
            print s * 1024
        }')
    ((anon > prev)) && prev=$anon
    printf '%s\t%s\t%s\t%s\tps\t\n' "$(date +%s)" "$anon" "$anon" "$prev"
}

mem_sampler_start() {
    local file=$1 interval=${HPC_MEM_INTERVAL:-30} root=$$
    [[ $interval =~ ^[0-9]+$ ]] && ((interval > 0)) || return 0
    mkdir -p "$(dirname "$file")"
    (
        trap 'mem_sample "$root" "$peak" >> "$file"; exit 0' TERM
        peak=0
        while :; do
            line=$(mem_sample "$root" "$peak")
            echo "$line" >> "$file"
            peak=$(cut -f4 <<< "$line")
            sleep "$interval" & wait $!
        done
    ) &
    mem_sampler_pid=$!
}

mem_sampler_stop() {
    [[ -n $mem_sampler_pid ]] || return 0
    kill "$mem_sampler_pid" 2>/dev/null
    wait "$mem_sampler_pid" 2>/dev/null
    mem_sampler_pid=
}
