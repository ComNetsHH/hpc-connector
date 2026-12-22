#!/bin/bash
# Downloads the sources of an OMNeT++ toolchain to $HPC_TC_DIR/dl/ and unpacks SUMO to $HPC_TC_DIR/sumo/.
# Runs where there is internet access: the cluster's login node (adapters/omnetpp/adapter.sh), or a
# container or workstation that builds the same toolchain with toolchain.sh. Needs curl or wget, python3.
# Versions come from the environment (OPP_VERSION, OPP_INET, OPP_VEINS, OPP_PLEXE, OPP_SIMU5G, OPP_SUMO; an
# empty optional component is skipped). A file already there is not downloaded again. Messages: stderr.
set -euo pipefail
: "${HPC_TC_DIR:?}" "${OPP_VERSION:?}" "${OPP_INET:?}"
tc=$HPC_TC_DIR
mkdir -p "$tc/dl"

get() {   # get <url>: prints it
    if command -v curl >/dev/null; then curl -fsSL --retry 3 "$1"; else wget -q -O - "$1"; fi
}
fetch() {   # fetch <url> <file>
    [[ -s $2 ]] && return
    echo "[omnetpp] downloading $1" >&2
    get "$1" > "$2.part"
    mv "$2.part" "$2"
}

gh=https://github.com
fetch "$gh/omnetpp/omnetpp/releases/download/omnetpp-$OPP_VERSION/omnetpp-$OPP_VERSION-core.tgz" "$tc/dl/omnetpp-$OPP_VERSION.tgz"
fetch "$gh/inet-framework/inet/releases/download/v$OPP_INET/inet-$OPP_INET-src.tgz" "$tc/dl/inet-$OPP_INET.tgz"
[[ -z ${OPP_VEINS:-} ]] || fetch "$gh/sommer/veins/archive/refs/tags/veins-$OPP_VEINS.tar.gz" "$tc/dl/veins-$OPP_VEINS.tgz"
[[ -z ${OPP_PLEXE:-} ]] || fetch "$gh/michele-segata/plexe/archive/refs/tags/plexe-$OPP_PLEXE.tar.gz" "$tc/dl/plexe-$OPP_PLEXE.tgz"
[[ -z ${OPP_SIMU5G:-} ]] || fetch "$gh/Unipisa/Simu5G/releases/download/v$OPP_SIMU5G/simu5g-$OPP_SIMU5G-src.tgz" "$tc/dl/simu5g-$OPP_SIMU5G.tgz"

if [[ -n ${OPP_SUMO:-} && ! -f $tc/sumo/.hpc_ready ]]; then
    # The manylinux wheels carry the SUMO binaries (eclipse-sumo) and their libraries (sumo-data,
    # found through the binaries' RPATH): no pip, no compiler. Unpacked side by side.
    rm -rf "$tc/sumo"
    for pkg in eclipse-sumo sumo-data; do
        # Linux x86_64 wheel, else the platform-independent one (sumo-data before 1.29).
        url=$(get "https://pypi.org/pypi/$pkg/$OPP_SUMO/json" | python3 -c '
import json, sys
fs = [f for f in json.load(sys.stdin)["urls"] if f["filename"].endswith(".whl")]
for ok in (lambda n: n.endswith("manylinux_2_28_x86_64.whl"), lambda n: "linux" in n and n.endswith("x86_64.whl"),
           lambda n: n.endswith("py3-none-any.whl")):
    m = [f["url"] for f in fs if ok(f["filename"])]
    if m: print(m[0]); break')
        [[ -n $url ]] || { echo "[omnetpp] no Linux x86_64 wheel of $pkg $OPP_SUMO on PyPI" >&2; exit 1; }
        fetch "$url" "$tc/dl/$pkg-$OPP_SUMO.whl"
        python3 -m zipfile -e "$tc/dl/$pkg-$OPP_SUMO.whl" "$tc/sumo"
    done
    chmod +x "$tc"/sumo/sumo/bin/*
    touch "$tc/sumo/.hpc_ready"
fi
