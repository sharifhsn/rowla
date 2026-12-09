#!/bin/bash
# Check, build, sign, test in the QA VM and install this checkout on this Mac.
# Nothing runs on CI, and no native check takes over this Mac's screen.
#   scripts/ship-local.sh [INSTALLED_APP]
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_dir"
destination="${1:-$HOME/Applications/Rowla.app}"
[[ "$(uname -s)" == Darwin ]] || { printf 'Shipping requires macOS.\n' >&2; exit 1; }

scripts/check.sh --core
scripts/build.sh
python3 scripts/check-compatibility.py dist/Rowla.app
# The native UI checks run inside the VM against these exact signed bytes.
ROWLA_QA_APP="$project_dir/dist/Rowla.app" scripts/vm-qa/run.sh ship

# Replace the installed app only after every check passed, then reopen it.
was_running=false
if pgrep -x taskbar-rs >/dev/null; then
    was_running=true
    osascript -e 'quit app id "io.sharif.taskbarrust"' >/dev/null 2>&1 || true
    for _ in $(seq 20); do pgrep -x taskbar-rs >/dev/null || break; sleep 0.5; done
    if pgrep -x taskbar-rs >/dev/null; then printf 'Rowla did not quit.\n' >&2; exit 1; fi
fi
if ! scripts/install.sh dist/Rowla.app "$destination"; then
    ! $was_running || open "$destination"
    exit 1
fi
! $was_running || open "$destination"
