#!/bin/bash
# Check, build, sign, test in the QA VM and install this checkout on this Mac.
# Nothing runs on CI, and no native check takes over this Mac's screen.
#   scripts/ship-local.sh [INSTALLED_APP]
# Over SSH it runs itself in the logged-in desktop session, which signing needs.
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_dir"
destination="${1:-$HOME/Applications/Rowla.app}"
# Installs made before the rename keep their old bundle name; update that one.
if [[ -z "${1:-}" && ! -e "$destination" && -d "$HOME/Applications/Taskbar Rust.app" ]]; then
    destination="$HOME/Applications/Taskbar Rust.app"
fi
[[ "$(uname -s)" == Darwin ]] || { printf 'Shipping requires macOS.\n' >&2; exit 1; }
# A non-interactive SSH shell has a bare PATH.
command -v cargo >/dev/null || export PATH="$PATH:/opt/homebrew/opt/rustup/bin:$HOME/.cargo/bin:/opt/homebrew/bin"

# An SSH session cannot use the login keychain, so codesign fails there. Run as a
# one-off launchd job in the desktop session and follow its log.
if [[ -n "${SSH_CONNECTION:-}" ]]; then
    job_dir="${ROWLA_QA_HOME:-$HOME/rowla-qa}/ship"
    domain="gui/$(id -u)"
    label=io.sharif.rowla.ship
    running() { launchctl print "$domain/$label" 2>/dev/null | grep -q 'state = running'; }
    if running; then printf 'A ship is already running; its log is %s\n' "$job_dir/log" >&2; exit 1; fi
    launchctl bootout "$domain/$label" 2>/dev/null || true
    mkdir -p "$job_dir"
    rm -f "$job_dir/exit"
    : > "$job_dir/log"
    {
        for name in PATH "${!ROWLA_QA_@}" "${!TASKBAR_@}"; do printf 'export %s=%q\n' "$name" "${!name}"; done
        printf '%q %q > %q 2>&1\n' "$project_dir/scripts/ship-local.sh" "$destination" "$job_dir/log"
        printf 'echo $? > %q\n' "$job_dir/exit"
    } > "$job_dir/run.sh"
    plutil -create xml1 "$job_dir/job.plist"
    plutil -insert Label -string "$label" "$job_dir/job.plist"
    plutil -insert RunAtLoad -bool true "$job_dir/job.plist"
    plutil -insert ProgramArguments -json '[]' "$job_dir/job.plist"
    plutil -insert ProgramArguments.0 -string /bin/bash "$job_dir/job.plist"
    plutil -insert ProgramArguments.1 -string "$job_dir/run.sh" "$job_dir/job.plist"
    launchctl bootstrap "$domain" "$job_dir/job.plist"
    tail -n +1 -f "$job_dir/log" &
    tailer=$!
    trap 'kill "$tailer" 2>/dev/null || true' EXIT
    while [[ ! -f "$job_dir/exit" ]]; do
        sleep 2
        running || [[ -f "$job_dir/exit" ]] || { sleep 2; break; }
    done
    sleep 1
    launchctl bootout "$domain/$label" 2>/dev/null || true
    exit "$(cat "$job_dir/exit" 2>/dev/null || echo 1)"
fi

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
