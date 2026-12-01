#!/bin/bash
# one.sh <n> <port>: the first boot after the update, through firmware and Limine, from a fresh overlay
set -uo pipefail; . /w/test/hang/lib.sh
n=$1 PORT=$2 P=/w/hang/prep KEY=/w/hang/key; VM=/w/hang/runs/$n; rm -rf $VM; mkdir -p $VM; E=/w/upgrade-evidence/$n
qemu-img create -qf qcow2 -b $P/run.qcow2 -F qcow2 $VM/run.qcow2; cp $P/vars.fd $VM/vars.fd
vm_up $VM $VM/run.qcow2 $VM/vars.fd $PORT || exit 3
wait_ssh 150 || { mkdir -p $E; qmp shot $E/stuck.png; echo "$n NOSSH"; kill "$(cat $VM/qemu.pid)"; sleep 1; rm -rf $VM; exit 0; }
guest 'timeout 180 systemctl is-system-running --wait >/dev/null 2>&1 || true'
type_pw; sleep 8; qmp shot $VM/shot1.png
ok=0
for _ in $(seq 1 45); do
  pids=$(guest 'pgrep -x quickshell | paste -sd" "' 2>/dev/null)
  if [[ $pids == +([0-9]) ]] && guest "sudo journalctl -b _PID=$pids -q --no-pager | grep -q 'Configuration Loaded'"; then ok=1; break; fi
  sleep 1
done
t=$(guest "sudo journalctl -b -o short-monotonic -q --no-pager | awk '{t=\$2; sub(/\]/,\"\",t)} /startup-cover.*Launching/{a=t} /Started Portal service\\.\$/{p=t} /startup-cover.*Configuration Loaded/{b=t} /omarchy-shell.*Configuration Loaded/{c=t} END{print \"cover@\" a \" portal@\" p \" coverloaded@\" b \" shellloaded@\" c}'" 2>/dev/null)
h=$(guest "cat /run/user/1000/hypr/*/hyprland.log | grep -oE 'Startup hold (released|timed out)|replaces its adopted picture: .*|Startup hold: monitors' | paste -sd';'" 2>/dev/null)
if (( ok )); then echo "$n OK $t | $h"; kill "$(cat $VM/qemu.pid)"; sleep 1; rm -rf $VM; exit 0; fi
mkdir -p $E; qmp shot $E/shot2.png; cp $VM/shot1.png $E/
echo "$n HANG quickshells=$pids $t | $h"
guest 'sudo journalctl -b -o short-monotonic --no-pager' >$E/journal.txt 2>&1
guest 'cat /run/user/1000/hypr/*/hyprland.log' >$E/hyprland.log 2>&1
guest 'ps -eo pid,ppid,user,stat,etimes,wchan:30,args --forest' >$E/ps.txt 2>&1
guest 'sudo dmesg' >$E/dmesg.txt 2>&1
guest 'for p in $(pgrep -x "quickshell|Hyprland|sway|seatd|greetd|xdg-desktop-por|folio"); do echo "##### $p $(tr "\0" " " </proc/$p/cmdline)"; sudo readlink /proc/$p/root; sudo cat /proc/$p/cgroup; for t in /proc/$p/task/*; do echo "-- $(cat $t/comm) state=$(sudo awk "/^State/{print \$2}" $t/status) wchan=$(sudo cat $t/wchan) syscall=$(sudo cat $t/syscall)"; sudo cat $t/stack; done; sudo ls -l /proc/$p/fd | grep -E "dri|tty|socket|pipe|event"; done' >$E/tasks.txt 2>&1
for _ in 1 2 3; do guest 'for p in $(pgrep -x "quickshell|Hyprland"); do echo $p $(cut -d" " -f14,15 /proc/$p/stat); done'; sleep 2; done >$E/cpu.txt 2>&1
guest 'for d in /sys/kernel/debug/dri/*; do echo "== $d"; sudo cat $d/state $d/clients $d/framebuffer 2>/dev/null; done' >$E/drm.txt 2>&1
guest 'sudo cat /run/omarchy-splash/session.log /run/omarchy-splash/ui.log; ls -laR /run/omarchy-splash*; cat /run/omarchy-splash-progress; loginctl; systemctl status greetd omarchy-splash-stop omarchy-splash-hold --no-pager -l' >$E/splash.txt 2>&1
guest 'export XDG_RUNTIME_DIR=/run/user/1000 HYPRLAND_INSTANCE_SIGNATURE=$(ls /run/user/1000/hypr | head -1); timeout 5 hyprctl -j monitors; echo "exit $?"; timeout 5 hyprctl layers; echo "exit $?"' >$E/hyprctl.txt 2>&1
guest 'sudo pacman -S --noconfirm gdb >/dev/null 2>&1; for p in $(pgrep -x "Hyprland|quickshell"); do echo "##### $p $(tr "\0" " " </proc/$p/cmdline)"; sudo timeout 90 gdb -batch -ex "set pagination off" -ex "set debuginfod enabled off" -ex "thread apply all bt 40" -p $p 2>/dev/null | grep -E "^(Thread|#)"; done' >$E/gdb.txt 2>&1
echo "--- $n evidence"; cat $E/cpu.txt $E/hyprctl.txt; grep -A14 "Hyprland" $E/tasks.txt | head -70; head -150 $E/gdb.txt; tail -40 $E/hyprland.log; echo "--- $n end"
kill "$(cat $VM/qemu.pid)"; sleep 1; rm -rf $VM
