#!/bin/bash
# One-time setup of the disposable QA VM on the host Mac:
#   scripts/vm-qa/prepare.sh
# Needs Tart at $ROWLA_QA_HOME/bin/tart, Packer at $ROWLA_QA_HOME/packer/packer and the macOS 27.2 vanilla image
# (about 28 GB to download). Creates VM "rowla-qa" with a 1512x982 display,
# turns SIP off inside that VM only (so guest.sh can grant permissions without
# clicking), enables passwordless sudo and installs an SSH key. Nothing on the
# host changes besides files under $ROWLA_QA_HOME and Tart's VM storage.
set -euo pipefail
script_dir="$(cd "$(dirname "$0")" && pwd)"
qa_home="${ROWLA_QA_HOME:-$HOME/rowla-qa}"
vm="${ROWLA_QA_VM:-rowla-qa}"
base="${ROWLA_QA_BASE:-rowla-qa-base}"
image="${ROWLA_QA_IMAGE:-ghcr.io/cirruslabs/macos-golden-gate-vanilla:27.2}"
tart="$qa_home/bin/tart"
packer="$qa_home/packer/packer"
mkdir -p "$qa_home/ssh" "$qa_home/share"

"$tart" list --quiet | grep -qx "$base" || "$tart" clone "$image" "$base"
if ! "$tart" list --quiet | grep -qx "$vm"; then
    "$tart" clone "$base" "$vm"
    "$tart" set "$vm" --cpu 4 --memory 8192 --display 1512x982
    # Recovery-mode keystrokes that run `csrutil disable` (Cirrus Labs template).
    PACKER_PLUGIN_PATH="$qa_home/packer/plugins" PATH="$qa_home/bin:$PATH" \
        "$packer" build -var "vm_name=$vm" "$script_dir/disable-sip.pkr.hcl"
fi

[[ -f "$qa_home/ssh/id_ed25519" ]] || ssh-keygen -q -t ed25519 -N '' -f "$qa_home/ssh/id_ed25519" -C rowla-qa
nohup "$tart" run "$vm" --no-graphics --no-audio --no-clipboard --dir="qa:$qa_home/share" > "$qa_home/vm.log" 2>&1 &
ip="$("$tart" ip "$vm" --wait 180)"
askpass="$qa_home/ssh/askpass.sh"
printf '#!/bin/sh\necho admin\n' > "$askpass"; chmod 700 "$askpass"
vm_password_ssh() {
    SSH_ASKPASS="$askpass" SSH_ASKPASS_REQUIRE=force DISPLAY=none \
        ssh -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$qa_home/ssh/known_hosts" -o ConnectTimeout=5 \
        -o PubkeyAuthentication=no "admin@$ip" "$@"
}
for _ in $(seq 60); do vm_password_ssh true 2>/dev/null && break; sleep 5; done
vm_password_ssh 'mkdir -p ~/.ssh && chmod 700 ~/.ssh && cat >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys' < "$qa_home/ssh/id_ed25519.pub"
vm_password_ssh "echo admin | sudo -S sh -c 'echo \"admin ALL=(ALL) NOPASSWD: ALL\" > /etc/sudoers.d/admin-nopasswd' 2>/dev/null; csrutil status"
ssh -i "$qa_home/ssh/id_ed25519" -o IdentitiesOnly=yes -o UserKnownHostsFile="$qa_home/ssh/known_hosts" "admin@$ip" true
"$tart" stop "$vm"
printf 'Prepared VM %s. Run scripts/vm-qa/run.sh to test a checkout.\n' "$vm"
