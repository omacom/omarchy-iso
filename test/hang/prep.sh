#!/bin/bash
# base -> update to rc -> Passwordless Login -> "systemctl reboot" with -no-reboot: the disk is frozen at the reset
set -euo pipefail; . /w/test/hang/lib.sh
IN=$(ls -d /w/test-runs/*-integration-luks); VM=/w/hang/prep; KEY=/w/hang/key; PORT=2500
rm -rf $VM; mkdir -p $VM; install -m600 $IN/id_ed25519 $KEY
qemu-img create -qf qcow2 -b $IN/base.qcow2 -F qcow2 $VM/run.qcow2; cp $IN/OVMF_VARS.4m.fd $VM/vars.fd
vm_up $VM $VM/run.qcow2 $VM/vars.fd $PORT -no-reboot
wait_ssh 300 unlock
sshc "echo $pw | sudo -S -p '' sh -c 'printf \"%s\\n\" \"omarchy ALL=(ALL:ALL) NOPASSWD: ALL\" \"Defaults:omarchy !authenticate\" >/etc/sudoers.d/zzz-upgrade-test'" </dev/null
guest 'timeout 180 systemctl is-system-running --wait >/dev/null 2>&1 || true'; type_pw; sleep 8; qmp shot $VM/before.png
guest 'pacman -Q omarchy hyprland aquamarine quickshell; uname -r' | tee $VM/before.txt
guest "timeout 1800 env OMARCHY_UPDATE_LOGGED=1 omarchy-channel-set rc" >$VM/update.log 2>&1 && echo "update exit 0" || { echo "update exit $?"; exit 1; }
printf '%s' "$pw" | sshc 'sudo omarchy-setup-security-passwordless-login __enable always' >$VM/passwordless.log 2>&1
guest 'pacman -Q omarchy omarchy-settings hyprland aquamarine quickshell greetd sway wlroots0.20 2>&1' | tee $VM/after-update.txt
guest 'printf "\nhl.config({ debug = { disable_logs = false } })\n" >>~/.config/hypr/hyprland.lua'
guest 'sudo sed -i "s#^  hl.plugin.load(TITLEBARS)#  do return end#" /usr/share/omarchy/default/hypr/workspace-modes.lua; sed -n "/^local function titlebars()/,/^end/p" /usr/share/omarchy/default/hypr/workspace-modes.lua | head -12'
guest 'sudo pacman -Sw --noconfirm --cachedir /var/cache/pacman/pkg gdb >/dev/null 2>&1; sudo sync'
guest 'sudo systemctl reboot' >/dev/null 2>&1 || true
for _ in $(seq 1 120); do kill -0 "$(cat $VM/qemu.pid 2>/dev/null)" 2>/dev/null || break; sleep 1; done
kill -0 "$(cat $VM/qemu.pid 2>/dev/null)" 2>/dev/null && { echo "did not reset"; exit 1; }
echo "PREP DONE"
