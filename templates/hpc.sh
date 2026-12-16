#!/usr/bin/env bash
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
