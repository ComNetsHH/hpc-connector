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

# SSH_ASKPASS helper of the dashboard: answers one password prompt with the password that the dashboard
# server writes into the FIFO named by HPC_DASH_FIFO. Any other prompt (host key question, passphrase
# of a key) and any second call fail, so the password is handed out once and only for a password prompt.
set -u
[[ ${1:-} =~ [Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd] ]] || exit 1
fifo=${HPC_DASH_FIFO:-}
[[ -n $fifo && -p $fifo ]] || exit 1
# mkdir is atomic: the first caller claims the FIFO, any later one is refused.
mkdir "$fifo.claimed" 2>/dev/null || exit 1
IFS= read -r pw < "$fifo" || exit 1
printf '%s\n' "$pw"
