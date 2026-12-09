#!/bin/bash
# Runs inside the disposable QA VM (never on a personal Mac). It installs the
# Rowla build from the shared folder, grants its permissions in the VM's own
# privacy database (SIP is off in this VM only), opens a few apps, then records
# the bar: screenshots, its buttons, a click, an opacity sample and a scroll.
# The VM has no Python; run.sh scores the results on the host.
set -euo pipefail
label="$1"
share="/Volumes/My Shared Files/qa"
out="$share/out/$label"
rm -rf "$out"; mkdir -p "$out"
helper="$HOME/qa-helper"
uid="$(id -u)"
# Run a command in the logged-in GUI session rather than the SSH session.
gui() { sudo launchctl asuser "$uid" sudo -u "$USER" "$@"; }

sudo pkill -x taskbar-rs || true
sudo pkill -f "qa-helper backdrop" || true
sudo pkill -f "Install Command Line Developer Tools" || true
osascript -e 'quit app "TextEdit"' -e 'quit app "Calculator"' >/dev/null 2>&1 || true
cp "$share/qa-helper" "$helper"
sudo rm -rf /Applications/Rowla.app
sudo tar -xf "$share/Rowla.tar" -C /Applications
codesign --verify --deep --strict /Applications/Rowla.app

csreq_hex() {
    local requirement
    requirement="$(codesign -d -r- "$1" 2>&1 | sed -n 's/^\(# \)\{0,1\}designated => //p')"
    printf '%s' "$requirement" | csreq -r- -b /tmp/qa-csreq.bin
    xxd -p /tmp/qa-csreq.bin | tr -d '\n'
}
grant() { # client client_type code_path
    local hex; hex="$(csreq_hex "$3")"
    for service in kTCCServiceAccessibility kTCCServiceScreenCapture kTCCServicePostEvent; do
        sudo sqlite3 -cmd '.timeout 15000' "/Library/Application Support/com.apple.TCC/TCC.db" \
            "INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, auth_version, csreq, flags) VALUES ('$service', '$1', $2, 2, 4, 1, X'$hex', 0);"
    done
}
grant io.sharif.taskbarrust 0 /Applications/Rowla.app
grant "$helper" 1 "$helper"
grant /usr/sbin/screencapture 1 /usr/sbin/screencapture
# Commands started over SSH are attributed to this wrapper.
grant /usr/libexec/sshd-keygen-wrapper 1 /usr/libexec/sshd-keygen-wrapper
sudo killall tccd 2>/dev/null || true
# Mark the screen-capture reminders as already shown so no consent sheet covers the screen.
approvals="$HOME/Library/Group Containers/group.com.apple.replayd/ScreenCaptureApprovals.plist"
mkdir -p "$(dirname "$approvals")"
[[ -f "$approvals" ]] || plutil -create xml1 "$approvals"
for client in /usr/libexec/sshd-keygen-wrapper /usr/sbin/screencapture "$helper" io.sharif.taskbarrust; do
    key="${client//:/_}"
    /usr/libexec/PlistBuddy -c "Delete :'$key'" "$approvals" 2>/dev/null || true
    /usr/libexec/PlistBuddy -c "Add :'$key' dict" \
        -c "Add :'$key':kScreenCaptureApprovalLastAlerted date \"$(date -u '+%a %b %d %H:%M:%S UTC %Y')\"" \
        -c "Add :'$key':kScreenCapturePrivacyHintDate date \"Fri Jan 01 00:00:00 UTC 2100\"" \
        -c "Add :'$key':kScreenCapturePrivacyHintPolicy integer 2592000" "$approvals"
done
killall replayd UserNotificationCenter 2>/dev/null || true
# Match the reported setup: the Dock hides itself on the left edge.
defaults write com.apple.dock autohide -bool true
defaults write com.apple.dock orientation left
killall Dock
sleep 3

# Same appearance-related settings as the reported installation.
config_dir="$HOME/Library/Application Support/Taskbar Rust"
mkdir -p "$config_dir"
if [[ -f "$share/config.json" ]]; then cp "$share/config.json" "$config_dir/config.json"; else
cat > "$config_dir/config.json" <<'JSON'
{"transparency": 50.0, "scroll_down_hides": true, "scroll_up_hides": false, "theme": "auto",
 "show_titles": true, "show_tabs": true, "thumbnails": true, "capture_mode": "stream",
 "app_order_initialized": true}
JSON
fi

chrome_state="$HOME/Library/Application Support/Google/Chrome/Local State"
if [[ -f "$share/block-chrome" && -f "$chrome_state" ]]; then
    chmod 000 "$chrome_state"
    trap 'chmod 600 "$chrome_state"' EXIT
fi
gui "$helper" backdrop >/dev/null 2>&1 &
printf 'Rowla QA notes\n' > "$HOME/notes.txt"
open -a TextEdit "$HOME/notes.txt"
open -a Calculator
open "$HOME/Documents"
# A Chrome window exercises profile badges when Chrome is installed in the VM.
[[ -d "/Applications/Google Chrome.app" ]] && open -a "Google Chrome" --args --no-first-run --no-default-browser-check https://example.com
sleep 4
open /Applications/Rowla.app
sleep 10
pid="$(pgrep -x taskbar-rs | head -1 || true)"
[[ -n "$pid" ]] || { echo "Rowla did not start" >&2; exit 1; }

shot() { gui /usr/sbin/screencapture -x "$out/$1.png"; }
crop_bar() { gui "$helper" crop "$out/$1.png" 0 "$(((by - 8) * scale))" "$((bw * scale))" "$((bh * scale + 16 * scale))" "$out/$2.png"; }

shot 1-start
gui "$helper" bar "$pid" > "$out/bar-start.json"
read -r bx by bw bh < <(gui "$helper" barframe "$pid")
scale="$(gui "$helper" scale "$out/1-start.png")"
echo "$bx $by $bw $bh $scale" > "$out/geometry.txt"
crop_bar 1-start bar-start

# Opacity: an empty stretch at the right end of the bar, over the red and green stripes.
gui "$helper" sample "$out/1-start.png" "$(((bw - 70) * scale))" "$(((by + 6) * scale))" "$((50 * scale))" "$((4 * scale))" > "$out/opacity.json"

# Click: put Calculator in front, then click the TextEdit task.
open -a Calculator; sleep 2
gui "$helper" front > "$out/front-before.txt"
if target="$(gui "$helper" find "$pid" notes)"; then
    # shellcheck disable=SC2086
    gui "$helper" click $target; sleep 2
fi
gui "$helper" front > "$out/front-after.txt"
shot 2-after-click
crop_bar 2-after-click bar-after-click

# Scroll down over the bar, away from the buttons.
gui "$helper" scroll "$((bw - 40))" "$((by + bh / 2))" -5; sleep 2
shot 3-after-scroll
gui "$helper" bar "$pid" > "$out/bar-after-scroll.json"
crop_bar 3-after-scroll bar-after-scroll
cp "$config_dir/diagnostics.json" "$out/diagnostics.json" 2>/dev/null || true
# Rowla's own native self-check runs with the bar stopped (one instance at a time).
pkill -x taskbar-rs || true; sleep 2
gui /Applications/Rowla.app/Contents/MacOS/taskbar-rs --benchmark-ui 5 > "$out/self-check.json" 2> "$out/self-check.log" || true
echo done > "$out/complete"
