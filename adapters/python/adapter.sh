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

# Python adapter, client side (sourced by hpc.sh).
#
# Target: a repo-relative script (*.py), arguments after --; with --array one task per line of extra
# arguments. The script runs from the root of the job's copy of the project. With PY_REQUIREMENTS set,
# it runs in a virtual environment built once per requirements content on the login node
# ($WORK/<project>/venvs/<key>/) and reused by every later run.

: "${PY_MODULE:=}"                   # environment module with the interpreter, e.g. python/3.11; empty: system python3
: "${PY_INTERPRETER:=python3}"
: "${PY_REQUIREMENTS:=}"             # repo-relative requirements file; empty: no virtual environment
: "${PY_CONSTRAINT:=}"               # sbatch --constraint; set it if the venv's interpreter needs one OS

adapter_usage() {
    cat <<EOF
Adapter python (${PY_MODULE:-system} $PY_INTERPRETER, requirements: ${PY_REQUIREMENTS:-none})
  submit <script.py> [-- args]                 one run, from the project root
  submit <script.py> --array FILE [-- args]    one task per line of FILE (its words are appended to args)
  probe --adapter python                       interpreter version on a node
EOF
}

adapter_supports() { [[ $1 == array ]]; }

adapter_check_target() {
    ((${#ADAPTER_OPTS[@]} == 0)) || die "unknown option ${ADAPTER_OPTS[0]} for the python adapter"
    [[ $HPC_TARGET =~ ^[A-Za-z0-9_/.-]+\.py$ && $HPC_TARGET != /* && $HPC_TARGET != *..* ]] \
        || die "invalid script path (repo-relative, plain characters): $HPC_TARGET"
    [[ -f $PROJECT_ROOT/$HPC_TARGET ]] || die "script not found: $HPC_TARGET"
    HPC_TARGET_KIND=script
    HPC_RUN_NAME=exec_$(basename "$HPC_TARGET" .py)
    HPC_PY_VENV_KEY=''
    if [[ -n $PY_REQUIREMENTS ]]; then
        [[ -f $PROJECT_ROOT/$PY_REQUIREMENTS ]] || die "PY_REQUIREMENTS not found: $PY_REQUIREMENTS"
        HPC_PY_VENV_KEY=$({ cat "$PROJECT_ROOT/$PY_REQUIREMENTS"; echo "|$PY_MODULE|$PY_INTERPRETER"; } | sha256sum | cut -c1-16)
    fi
}

adapter_vars() { echo PY_MODULE PY_INTERPRETER HPC_PY_VENV_KEY; }
adapter_summary() { echo "interpreter=${PY_MODULE:-system}/$PY_INTERPRETER venv=${HPC_PY_VENV_KEY:-none}"; }
adapter_constraint() { echo "$PY_CONSTRAINT"; }
adapter_source_dir() { echo "$1/jobs/$TAG/src"; }

# Builds the virtual environment on the login node (compute nodes may have no internet access).
adapter_prepare() {
    local root=$1
    [[ -n $HPC_PY_VENV_KEY ]] || return 0
    log "checking virtual environment $HPC_PY_VENV_KEY on the cluster" >&2
    # The script itself comes over stdin, so the requirements travel as an argument.
    remote_script "$root/venvs/$HPC_PY_VENV_KEY" "$PY_MODULE" "$PY_INTERPRETER" \
        "$(base64 -w0 < "$PROJECT_ROOT/$PY_REQUIREMENTS")" <<'EOF' >&2 || die "building the virtual environment failed"
set -euo pipefail
venv=$1 module=$2 py=$3
req=$(base64 -d <<< "$4")
[[ -f $venv/.hpc_ready ]] && exit 0
. /etc/profile.d/module.sh 2>/dev/null || true
[[ -z $module ]] || module load "$module"
rm -rf "$venv"
"$py" -m venv "$venv"
"$venv/bin/pip" install --quiet --upgrade pip
printf '%s\n' "$req" > "$venv/requirements.txt"
"$venv/bin/pip" install --quiet -r "$venv/requirements.txt"
"$venv/bin/pip" freeze > "$venv/freeze.txt"
touch "$venv/.hpc_ready"
echo "[venv] built $venv with $("$venv/bin/python" --version)"
EOF
}

adapter_probe_command() {
    echo "${PY_MODULE:+module load $PY_MODULE; }$PY_INTERPRETER --version; which $PY_INTERPRETER"
}
