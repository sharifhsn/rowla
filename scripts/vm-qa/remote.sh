#!/bin/bash
# Run the VM QA on a remote host Mac from another machine:
#   ROWLA_QA_HOST=user@mac scripts/vm-qa/remote.sh [LABEL] [SSH options...]
# Copies this working tree to $ROWLA_QA_HOME/src on the Mac (excluding .git and
# target), runs scripts/vm-qa/run.sh there, then copies results back to
# ./validation/vm-qa/LABEL.
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/../.." && pwd)"
host="${ROWLA_QA_HOST:?Set ROWLA_QA_HOST=user@mac}"
label="${1:-$(git -C "$project_dir" rev-parse --short HEAD)$(git -C "$project_dir" diff --quiet HEAD || echo -dirty)}"
shift || true
ssh_opts=("$@")
remote_src='~/rowla-qa/src'
tar -C "$project_dir" --exclude=.git --exclude=target --exclude=validation --exclude=dist -czf - . |
    ssh "${ssh_opts[@]}" "$host" "rm -rf $remote_src && mkdir -p $remote_src && tar -xzf - -C $remote_src"
status=0
ssh "${ssh_opts[@]}" "$host" "cd $remote_src && PATH=/opt/homebrew/bin:\$PATH scripts/vm-qa/run.sh '$label'" || status=$?
mkdir -p "$project_dir/validation/vm-qa/$label"
ssh "${ssh_opts[@]}" "$host" "tar -C ~/rowla-qa/results/'$label' -czf - ." | tar -xzf - -C "$project_dir/validation/vm-qa/$label"
printf 'Copied results to %s\n' "$project_dir/validation/vm-qa/$label"
exit "$status"
