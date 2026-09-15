#!/usr/bin/env bash
# install-placement.sh — ship cloud/placement.toml to fleet nodes without ansible.
#
# Usage: ./install-placement.sh [host...]
#   Default hosts: carbon redbaron ryzen7 hub
#
# What it does, per host:
#   1. Copies cloud/placement.toml to ~/.config/wintermute/placement.toml
#      (cp for the local host, scp -o BatchMode=yes for everything else)
#   2. Runs `wm-node should-run summa-commit` there (absolute path — a
#      non-interactive ssh session has no ~/.local/bin on PATH) and prints
#      `<host> rc=<n> <warning-or-ok>`
#
# This is the manual-run companion to the "Deploy cloud/placement.toml" task
# in ansible/roles/fleet-member/tasks/main.yml — ansible runs are manual here,
# so this script exists to push placement.toml out between ansible runs.
#
# See also: cloud/docs/timer-placement.md, cloud/placement.toml

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
PLACEMENT_TOML="$REPO_ROOT/cloud/placement.toml"
REMOTE_WM_NODE='$HOME/.local/bin/wm-node'
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10)

hosts=("$@")
if [[ ${#hosts[@]} -eq 0 ]]; then
    hosts=(carbon redbaron ryzen7 hub)
fi

if [[ ! -f "$PLACEMENT_TOML" ]]; then
    echo "install-placement.sh: $PLACEMENT_TOML not found" >&2
    exit 1
fi

for host in "${hosts[@]}"; do
    if [[ "$host" == "$(hostname)" ]]; then
        mkdir -p "$HOME/.config/wintermute"
        cp "$PLACEMENT_TOML" "$HOME/.config/wintermute/placement.toml"
        chmod 0644 "$HOME/.config/wintermute/placement.toml"
        out="$("$HOME/.local/bin/wm-node" should-run summa-commit 2>&1)"
        rc=$?
    else
        remote_home="$(timeout 15 ssh "${SSH_OPTS[@]}" "$host" 'echo $HOME' 2>&1)" || {
            echo "$host rc=255 ssh unreachable"
            continue
        }
        timeout 15 ssh "${SSH_OPTS[@]}" "$host" "mkdir -p $remote_home/.config/wintermute"
        timeout 15 scp -o BatchMode=yes "$PLACEMENT_TOML" "$host:$remote_home/.config/wintermute/placement.toml" >/dev/null
        timeout 15 ssh "${SSH_OPTS[@]}" "$host" "chmod 0644 $remote_home/.config/wintermute/placement.toml"
        out="$(timeout 15 ssh "${SSH_OPTS[@]}" "$host" "$REMOTE_WM_NODE should-run summa-commit" 2>&1)"
        rc=$?
    fi

    if [[ $rc -eq 0 && -z "$out" ]]; then
        msg="ok"
    else
        msg="${out:-ok}"
    fi
    echo "$host rc=$rc $msg"
done
