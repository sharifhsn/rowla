#!/bin/bash
# Copy this working tree to $ROWLA_QA_HOST:~/rowla-qa/src:
#   ROWLA_QA_HOST=user@mac scripts/sync-to-mac.sh [SSH options...]
# The Mac keeps target/ and vendor/ between copies, so builds stay incremental
# and Sparkle is not downloaded again. Extracted files get the current time (-m),
# so Cargo never reuses a binary built from other sources.
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
host="${ROWLA_QA_HOST:?Set ROWLA_QA_HOST=user@mac}"
tar -C "$project_dir" --exclude=.git --exclude=./target --exclude=./validation --exclude=./dist --exclude=./vendor -czf - . |
    ssh "$@" "$host" 'set -e; src="$HOME/rowla-qa/src"; mkdir -p "$src"
        find "$src" -mindepth 1 -maxdepth 1 ! -name target ! -name vendor -exec rm -rf {} +
        tar -xzmf - -C "$src"'
