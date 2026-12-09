#!/bin/bash
# Ship this working tree to a Mac from another machine: copy, check, build, sign,
# test in the QA VM and install.
#   ROWLA_QA_HOST=user@mac scripts/ship-remote.sh [SSH options...]
set -euo pipefail
script_dir="$(cd "$(dirname "$0")" && pwd)"
"$script_dir/sync-to-mac.sh" "$@"
ssh "$@" "$ROWLA_QA_HOST" 'cd "$HOME/rowla-qa/src" && scripts/ship-local.sh'
