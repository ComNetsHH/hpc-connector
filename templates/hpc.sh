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

# Stub of hpc-connector (https://github.com/ComNetsHH/hpc-connector).
# Runs this project's code on the TUHH HPC cluster; settings in project.conf next to this file.
# Usage: hpc/hpc.sh help. Finds the connector in this order: $HPC_CONNECTOR, `git config hpc.connector`,
# a sibling folder ../hpc-connector of this repository.
set -euo pipefail
stub_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(git -C "$stub_dir" rev-parse --show-toplevel)
c=${HPC_CONNECTOR:-$(git -C "$root" config --get hpc.connector || true)}
c=${c:-$root/../hpc-connector}
# Git Bash sees C:\ as /c/, WSL and the sandbox as /mnt/c/: accept a path written for either.
if [[ $OSTYPE == msys* || $OSTYPE == cygwin* ]]; then c=$(sed -E 's#^/mnt/([a-z])/#/\1/#' <<< "$c"); fi
[[ -f $c/hpc.sh ]] || { echo "[hpc] error: hpc-connector not found at '$c'. Clone it next to this repository or run: git config hpc.connector <path>" >&2; exit 1; }
exec bash "$c/hpc.sh" --project "$root" --stub-dir "$stub_dir" "$@"
