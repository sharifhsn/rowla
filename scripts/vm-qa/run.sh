#!/bin/bash
# One-command native QA in a disposable macOS VM. Run on the host Mac from a
# Rowla checkout:   scripts/vm-qa/run.sh [LABEL]
# It builds this checkout, boots the headless VM made by prepare.sh, runs
# guest.sh inside it and copies screenshots plus result.json to
# $ROWLA_QA_HOME/results/LABEL. The host's installed Rowla, its settings and
# its permissions are never touched, and no window opens on the host.
set -euo pipefail
harness_dir="$(cd "$(dirname "$0")" && pwd)"
project_dir="$(cd "${ROWLA_QA_SOURCE:-$harness_dir/../..}" && pwd)"
qa_home="${ROWLA_QA_HOME:-$HOME/rowla-qa}"
vm="${ROWLA_QA_VM:-rowla-qa}"
tart="$qa_home/bin/tart"
label="${1:-$(git -C "$project_dir" rev-parse --short HEAD 2>/dev/null || echo local)$(git -C "$project_dir" diff --quiet HEAD 2>/dev/null || echo -dirty)}"
share="$qa_home/share"
key="$qa_home/ssh/id_ed25519"
[[ -x "$tart" && -f "$key" ]] || { printf 'Run scripts/vm-qa/prepare.sh first.\n' >&2; exit 1; }
mkdir -p "$share"

# Build the checkout into a minimal ad-hoc signed bundle (no Sparkle, no install).
cd "$project_dir"
app="$share/Rowla.app"
rm -rf "$app"
if [[ -n "${ROWLA_QA_APP:-}" ]]; then
    ditto "$ROWLA_QA_APP" "$app"
else
    # QA builds use an installed toolchain (the pinned one by default) and never
    # install one.
    toolchain="${ROWLA_QA_TOOLCHAIN:-$(sed -n 's/^channel = "\(.*\)"/\1/p' rust-toolchain.toml)}"
    cargo_path="$(RUSTUP_AUTO_INSTALL=0 rustup which cargo --toolchain "$toolchain")"
    # Copied trees keep old timestamps, so Cargo could reuse a binary built from
    # other sources. Give each checkout its own build folder and refresh its sources.
    target_dir="$qa_home/target/$(printf '%s' "$project_dir" | shasum | cut -c1-12)"
    find "$project_dir/src" "$project_dir/build.rs" -type f -exec touch {} +
    PATH="$(dirname "$cargo_path"):$PATH" RUSTUP_TOOLCHAIN="$toolchain" RUSTUP_AUTO_INSTALL=0 \
        cargo build --release --locked -j 4 --target-dir "$target_dir"
    mkdir -p "$app/Contents/MacOS"
    cp "$target_dir/release/taskbar-rs" "$app/Contents/MacOS/taskbar-rs"
    cp scripts/Info.plist "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(date +%s)" "$app/Contents/Info.plist"
    codesign --force --sign - "$app" >/dev/null 2>&1
fi
xcrun swiftc -O "$harness_dir/qa-helper.swift" -o "$share/qa-helper"
codesign --force --sign - --identifier io.sharif.taskbarrust.qahelper "$share/qa-helper" >/dev/null 2>&1
cp "$harness_dir/guest.sh" "$share/guest.sh"
# The VM's shared folder cannot follow a framework's symlinks, so pass an archive.
tar -C "$share" -cf "$share/Rowla.tar" Rowla.app
rm -f "$share/config.json"
rm -f "$share/block-chrome"
[[ -z "${ROWLA_QA_BLOCK_CHROME:-}" ]] || touch "$share/block-chrome"
[[ -z "${ROWLA_QA_CONFIG:-}" ]] || cp "$ROWLA_QA_CONFIG" "$share/config.json"

# Boot the VM headless if it is not running.
if [[ "$("$tart" list --format json | python3 -c 'import json,sys;print(next((v["State"] for v in json.load(sys.stdin) if v["Name"]==sys.argv[1]),""))' "$vm")" != running ]]; then
    nohup "$tart" run "$vm" --no-graphics --no-audio --no-clipboard --dir="qa:$share" > "$qa_home/vm.log" 2>&1 &
fi
ip="$("$tart" ip "$vm" --wait 180)"
ssh_vm=(ssh -i "$key" -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$qa_home/ssh/known_hosts" -o ConnectTimeout=5 "admin@$ip")
for _ in $(seq 60); do "${ssh_vm[@]}" true 2>/dev/null && break; sleep 3; done
"${ssh_vm[@]}" "bash '/Volumes/My Shared Files/qa/guest.sh' '$label'"

results="$qa_home/results/$label"
rm -rf "$results"; mkdir -p "$results"
cp -R "$share/out/$label/." "$results/"
python3 - "$results" <<'PY'
import json, sys
out = sys.argv[1]
start = json.load(open(f"{out}/bar-start.json"))
scrolled = json.load(open(f"{out}/bar-after-scroll.json"))
opacity = json.load(open(f"{out}/opacity.json"))
before, after = (open(f"{out}/front-{k}.txt").read().strip() for k in ("before", "after"))
# Bars are full-width strips; hover previews are other windows of the same app.
def bars(snapshot):
    return [w for w in snapshot["windows"] if w["frame"][2] >= 500 and w["frame"][3] <= 64]
tasks = [b for w in bars(start) for b in w["buttons"] if b["frame"][2] >= 40 and b["title"]]
result = {
    "task_buttons": len(tasks),
    "click": {"front_before": before, "front_after": after,
              "pass": after == "com.apple.TextEdit" and before != after},
    "opacity": {**opacity, "pass": max(opacity["spread"]) < 8},
    "scroll": {"bars_before": len(bars(start)), "bars_after": len(bars(scrolled)),
               "pass": len(bars(scrolled)) >= len(bars(start)) > 0},
}
try:
    check = json.loads(open(f"{out}/self-check.json").read().strip().splitlines()[-1])
    result["self_check"] = {"pass": check.get("passed") is True,
                            "chrome_profiles": check.get("chrome_profiles", {}).get("passed")}
except (OSError, ValueError, IndexError):
    result["self_check"] = {"pass": False}
result["pass"] = all(result[k]["pass"] for k in ("click", "opacity", "scroll", "self_check"))
json.dump(result, open(f"{out}/result.json", "w"), indent=1)
print(json.dumps(result, indent=1))
PY
printf 'Results: %s\n' "$results"
python3 -c 'import json,sys;sys.exit(0 if json.load(open(sys.argv[1]))["pass"] else 1)' "$results/result.json"
