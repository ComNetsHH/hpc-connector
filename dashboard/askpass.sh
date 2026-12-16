#!/usr/bin/env bash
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
