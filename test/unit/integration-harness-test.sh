#!/bin/bash
#
# test/integration.d/base-test.sh without a VM: its functions are taken out
# of the harness and run against stubs for QEMU, QMP, OCR and SSH, so what
# the harness decides from what it sees can be checked here.

# shellcheck disable=SC2034,SC2329 # the variables and stubs are used by the functions taken out of the harness

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
harness="$ROOT/test/integration.d/base-test.sh"
bash -n "$harness"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# The harness is a script that starts a VM when it is read; take only the
# functions under test.
take_from() {
  local file="$1" name
  shift
  for name; do
    eval "$(sed -n "/^$name() {\$/,/^}\$/p" "$file")"
    declare -F "$name" >/dev/null || fail "${file#"$ROOT"/} no longer has $name"
  done
}
take() { take_from "$harness" "$@"; }

# The scenarios run these under set -e, outside any condition, so a failing
# step ends the scenario there. Run them the same way: an `if` around one
# would switch set -e off inside it and hide that.
run() {
  set +e
  (set -e; "$@") >"$work/out" 2>&1
  status=$?
  set -e
}

log() { :; }
vm_running() { true; }
capture_console() { :; }
capture_vm_state() { :; }
type_text() { :; }
press() { echo "$1" >>"$work/pressed"; }
# Time passes only in sleep, and is kept in a file because the functions
# run in a subshell; SECONDS moves with it for the waits that read the
# clock. A loop that sleeps far past its budget is stopped here instead of
# hanging the test.
sleep() {
  local slept
  slept=$(($(<"$work/slept") + ${1%.*}))
  echo "$slept" >"$work/slept"
  SECONDS=$((SECONDS + ${1%.*}))
  ((slept <= 100000)) || { echo "still waiting after ${slept}s" >&2; exit 99; }
}
echo 0 >"$work/slept"

# ------------------------------------------ the guest authorizes SSH itself
#
# A factory first boot gets the harness's key from systemd credentials on the
# QEMU command line: a script, the unit that runs it, and a drop-in that
# starts the unit. No console is typed into.

take ssh_authorize_smbios
BASE_DIR="$work/base"
SSH_KEY="$work/id_ed25519"
HTTP_PORT=2323
GUEST_USER=omarchy GUEST_PASSWORD=omarchy
echo "ssh-ed25519 AAAA test" >"$SSH_KEY.pub"
mkdir -p "$work/bin"
printf '#!/bin/sh\nexit 0\n' >"$work/bin/python3" # the live bootstrap's HTTP server
chmod +x "$work/bin/python3"
PATH="$work/bin:$PATH"

mapfile -t smbios < <(ssh_authorize_smbios)
((${#smbios[@]} == 6)) || fail "expected three -smbios pairs, got: ${smbios[*]}"
# One credential, decoded.
credential() {
  local arg prefix="type=11,value=io.systemd.credential.binary:$1="
  for arg in "${smbios[@]}"; do
    [[ $arg == "$prefix"* ]] || continue
    base64 -d <<<"${arg#"$prefix"}"
    return
  done
  return 1
}
for ((i = 0; i < ${#smbios[@]}; i += 2)); do
  [[ ${smbios[i]} == -smbios ]] || fail "argument $i is not -smbios: ${smbios[i]}"
  # QEMU splits an option at each comma.
  [[ ${smbios[i + 1]#type=11,value=} != *,* ]] || fail "a credential carries a comma: ${smbios[i + 1]}"
done
script=$(credential omarchy-test.authorize-ssh) || fail "no script credential"
bash -n <<<"$script" || fail "the script credential is not valid shell"
grep -qF "$(<"$SSH_KEY.pub")" <<<"$script" || fail "the script does not carry the harness's key"
grep -q "id -u $GUEST_USER .*provisioning/pending" <<<"$script" ||
  fail "the script does not wait for the owner and the end of provisioning"
unit=$(credential systemd.extra-unit.omarchy-test-authorize-ssh.service) || fail "no unit credential"
grep -qx 'ExecStart=/bin/bash %d/omarchy-test.authorize-ssh' <<<"$unit" || fail "the unit does not run the script: $unit"
grep -qx 'ImportCredential=omarchy-test.authorize-ssh' <<<"$unit" || fail "the unit does not import the script: $unit"
dropin=$(credential "systemd.unit-dropin.multi-user.target~omarchy-test") || fail "no drop-in credential"
grep -qx 'Wants=omarchy-test-authorize-ssh.service' <<<"$dropin" || fail "nothing starts the unit: $dropin"
echo "ok - the guest is given a unit that authorizes the harness's SSH key after provisioning"

# The script itself, run as the guest would run it, against a guest's commands
# that only record what they were asked: the owner appears on the third look,
# and the script runs twice, as on the boot before a reset and the one after.
guest="$work/guest"
mkdir -p "$guest/bin"
cat >"$guest/bin/id" <<EOF
#!/bin/bash
if [[ \$1 == -gn ]]; then echo staff; exit 0; fi
echo x >>"$guest/looked"
(( \$(wc -l <"$guest/looked") >= 3 ))
EOF
cat >"$guest/bin/getent" <<EOF
#!/bin/bash
echo "$GUEST_USER:x:1000:1000::$guest/home:/bin/bash"
EOF
cat >"$guest/bin/install" <<EOF
#!/bin/bash
echo "install \$*" >>"$guest/calls"
mkdir -p "\${@: -1}" && chmod 700 "\${@: -1}"
EOF
for command in sleep chown ufw systemctl; do
  printf '#!/bin/bash\necho "%s $*" >>"%s/calls"\n' "$command" "$guest" >"$guest/bin/$command"
done
chmod +x "$guest/bin"/*
: >"$guest/calls"
for boot in 1 2; do
  PATH="$guest/bin:$PATH" bash -c "$script" >"$work/out" 2>&1 || fail "the guest's script failed on boot $boot: $(cat "$work/out")"
done
[[ $(grep -c '^sleep 1$' "$guest/calls") == 2 ]] || fail "the script did not wait for the owner: $(cat "$guest/calls")"
[[ $(cat "$guest/home/.ssh/authorized_keys") == "$(<"$SSH_KEY.pub")" ]] ||
  fail "two boots left authorized_keys as: $(cat "$guest/home/.ssh/authorized_keys")"
[[ $(stat -c %a "$guest/home/.ssh") == 700 && $(stat -c %a "$guest/home/.ssh/authorized_keys") == 600 ]] ||
  fail "the key is not private to the owner"
grep -qx "install -d -m 700 -o $GUEST_USER -g staff $guest/home/.ssh" "$guest/calls" || fail "the .ssh directory is not the owner's: $(cat "$guest/calls")"
grep -qx "chown $GUEST_USER: $guest/home/.ssh/authorized_keys" "$guest/calls" || fail "the key file is not the owner's"
grep -qx "ufw allow from 10.0.2.2 to any port 22 proto tcp" "$guest/calls" || fail "the firewall is not opened to the host"
grep -qx "systemctl enable --now sshd.service" "$guest/calls" || fail "sshd is not started"
echo "ok - the guest's script waits for the owner, installs the key once and opens SSH"

# --------------------------------------- the install wait keeps to its budget
#
# A BIOS install whose unlock prompt is typed into blind, sample after sample, still times out after INSTALL_TIMEOUT, not later.

take wait_for_unattended_install answer_luks_prompt
INSTALL_TIMEOUT=600
ssh_guest() { false; }
ocr_screen() { echo "OMARCHY"; } # the logo and nothing else, for ever

echo 0 >"$work/slept"
: >"$work/pressed"
run wait_for_unattended_install install
slept=$(<"$work/slept")
grep -qx ret "$work/pressed" || fail "the passphrase was never typed at the logo"
((status == 1)) || fail "a boot stuck at the logo did not fail (status $status): $(tail -n3 "$work/out")"
grep -q "LUKS prompt did not unlock after 5 attempts" "$work/out" || fail "no fail-fast unlock message: $(tail -n3 "$work/out")"
((slept < INSTALL_TIMEOUT)) || fail "a stuck logo prompt did not fail fast (${slept}s >= ${INSTALL_TIMEOUT}s)"
echo "ok - a boot stuck at the logo fails fast after repeated unlock attempts"

# The same for a passphrase prompt OCR can read, typed into again and again
# (a passphrase the guest keeps refusing).
ocr_screen() { echo "A password is required to access the root volume:"; }

echo 0 >"$work/slept"
: >"$work/pressed"
run wait_for_unattended_install install
slept=$(<"$work/slept")
grep -qx ret "$work/pressed" || fail "the passphrase was never typed at the prompt"
((status == 1)) || fail "a refused passphrase did not fail (status $status): $(tail -n3 "$work/out")"
grep -q "LUKS prompt did not unlock after 5 attempts" "$work/out" || fail "no fail-fast unlock message: $(tail -n3 "$work/out")"
((slept < INSTALL_TIMEOUT)) || fail "a refused passphrase did not fail fast (${slept}s >= ${INSTALL_TIMEOUT}s)"
echo "ok - a refused passphrase fails fast without burning the install timeout"

# Wall-clock budget: each poll's SSH/OCR time counts against INSTALL_TIMEOUT,
# not only the loop's sleep 10. (ssh_guest runs directly in the loop rather
# than in a subshell, so advancing SECONDS via sleep 5 mirrors ConnectTimeout
# and OCR latency in wall time.)
ssh_guest() { sleep 5; false; }
ocr_screen() { echo "Installing Omarchy"; }

echo 0 >"$work/slept"
: >"$work/pressed"
run wait_for_unattended_install install
slept=$(<"$work/slept")
((status == 1)) || fail "a slow install wait did not time out (status $status): $(tail -n3 "$work/out")"
grep -q "Timed out after ${INSTALL_TIMEOUT}s" "$work/out" || fail "no timeout message: $(tail -n3 "$work/out")"
((slept <= INSTALL_TIMEOUT + 15)) || fail "a ${INSTALL_TIMEOUT}s budget took ${slept}s with 5 s polls"
echo "ok - wait_for_unattended_install keeps to its wall-clock budget when polls take time"

# Dropping to the interactive greeter (cidata drive missed) fails fast on two
# consecutive polls, without typing the LUKS passphrase blind into the greeter.
ssh_guest() { false; }
ocr_screen() { printf '%s\n' "Beautiful, Fun & Agentic Linux by OHH" "Press Return to Start Install"; }
capture_console() { echo "$1" >>"$work/shots"; }

echo 0 >"$work/slept"
: >"$work/pressed"
: >"$work/shots"
run wait_for_unattended_install install
slept=$(<"$work/slept")
((status == 1)) || fail "falling back to the interactive greeter did not fail (status $status): $(cat "$work/out")"
((slept <= 20)) || fail "the greeter fallback waited ${slept}s instead of failing fast"
[[ ! -s $work/pressed ]] || fail "the passphrase was typed into the interactive greeter: $(paste -sd' ' "$work/pressed")"
grep -qx "failure-install-greeter" "$work/shots" || fail "no greeter failure screenshot captured: $(cat "$work/shots")"
grep -q "Unattended install fell back to the interactive greeter" "$work/out" ||
  fail "no greeter-fallback message: $(cat "$work/out")"
echo "ok - wait_for_unattended_install fails fast on interactive greeter fallback without typing"

# A single transient greeter screen on poll 0 (as after full-nvram restarts
# the installer over a stale kmscon screen) does not abort the install.
poll_count="$work/poll-count"
rm -f "$poll_count"
ssh_guest() {
  local n
  n=$(cat "$poll_count" 2>/dev/null || echo 0)
  ((n >= 2))
}
ocr_screen() {
  local n=$(($(cat "$poll_count" 2>/dev/null || echo 0) + 1))
  echo "$n" >"$poll_count"
  if ((n == 1)); then
    echo "Press Return to Start Install"
  else
    echo "Installing Omarchy"
  fi
}

echo 0 >"$work/slept"
: >"$work/pressed"
: >"$work/shots"
run wait_for_unattended_install install
((status == 0)) || fail "a single transient greeter screen aborted the install (status $status): $(cat "$work/out")"
! grep -qx "failure-install-greeter" "$work/shots" || fail "captured a greeter failure on a transient screen"
grep -qx "success-install-first-boot" "$work/shots" || fail "did not reach first-boot success: $(cat "$work/shots")"
capture_console() { :; }
echo "ok - wait_for_unattended_install tolerates a single transient greeter screen"

# Failure collection: pre-reboot timeout bounds live console bootstrap
# (LIVE_CONSOLE_TIMEOUT=24, LIVE_SSH_ATTEMPTS=1) and saves all six diagnostic
# files; greeter fallback collects unbounded; unreachable live SSH leaves no
# empty files; and a post-reboot timeout skips live collection altogether.
take collect_live_failure_artifacts installed_system_started
RUN_DIR="$work/fail-artifacts"
bootstrap_log="$work/bootstrap-calls"
ssh_live_flag="$work/live-ssh-up"
ssh_live_cmds="$work/live-ssh-cmds"
ssh_live_root() {
  if [[ ${1:-} == true ]]; then
    [[ -e $ssh_live_flag ]]
    return
  fi
  echo "$1" >>"$ssh_live_cmds"
  printf 'collected: %s\n' "$1"
}
bootstrap_live_root_ssh() {
  echo "timeout=${LIVE_CONSOLE_TIMEOUT:-default} attempts=${LIVE_SSH_ATTEMPTS:-default}" >>"$bootstrap_log"
  if [[ ${BOOTSTRAP_SUCCEEDS:-1} == 1 ]]; then
    : >"$ssh_live_flag"
    return 0
  fi
  return 1
}

# 1) Pre-reboot timeout -> bounded bootstrap + all 6 diagnostic files.
rm -rf "$RUN_DIR" "$ssh_live_flag"
mkdir -p "$RUN_DIR"
: >"$bootstrap_log"
: >"$ssh_live_cmds"
INSTALL_TIMEOUT=30
ssh_guest() { false; }
ocr_screen() { echo "Installing Omarchy"; }
run wait_for_unattended_install install
((status == 1)) || fail "timeout collection test did not fail (status $status)"
grep -qx "timeout=24 attempts=1" "$bootstrap_log" ||
  fail "timeout did not bound live console bootstrap: $(cat "$bootstrap_log")"
for artifact in omarchy-install.log state.json dmesg.txt journal-tail.txt target-state.txt live-usb-cidata.txt; do
  [[ -s $RUN_DIR/$artifact ]] || fail "timeout collection did not write $artifact"
done
grep -q "bash -c 'shopt -s nullglob;" "$ssh_live_cmds" ||
  fail "USB diagnostic did not run under bash with nullglob: $(cat "$ssh_live_cmds")"
echo "ok - timeout collects live failure artifacts with bounded console bootstrap"

# 2) Greeter fallback -> unbounded bootstrap + all 6 diagnostic files.
rm -rf "$RUN_DIR" "$ssh_live_flag"
mkdir -p "$RUN_DIR"
: >"$bootstrap_log"
: >"$ssh_live_cmds"
ocr_screen() { printf '%s\n' "Beautiful, Fun & Agentic Linux by OHH" "Press Return to Start Install"; }
run wait_for_unattended_install install
((status == 1)) || fail "greeter collection test did not fail (status $status)"
grep -qx "timeout=default attempts=default" "$bootstrap_log" ||
  fail "greeter fallback did not use default bootstrap bounds: $(cat "$bootstrap_log")"
for artifact in omarchy-install.log state.json dmesg.txt journal-tail.txt target-state.txt live-usb-cidata.txt; do
  [[ -s $RUN_DIR/$artifact ]] || fail "greeter collection did not write $artifact"
done
echo "ok - greeter fallback collects live failure artifacts"

# 3) Unreachable live SSH -> returns early without creating empty files.
rm -rf "$RUN_DIR" "$ssh_live_flag"
mkdir -p "$RUN_DIR"
: >"$bootstrap_log"
: >"$ssh_live_cmds"
BOOTSTRAP_SUCCEEDS=0 run wait_for_unattended_install install
((status == 1)) || fail "unreachable SSH collection test did not fail (status $status)"
[[ ! -s $ssh_live_cmds ]] || fail "unreachable SSH still ran collection commands: $(cat "$ssh_live_cmds")"
for artifact in omarchy-install.log state.json dmesg.txt journal-tail.txt target-state.txt live-usb-cidata.txt; do
  [[ ! -e $RUN_DIR/$artifact ]] || fail "unreachable SSH left an empty $artifact behind"
done
echo "ok - unreachable live SSH leaves no empty failure artifact files"

# 4) Post-reboot timeout -> skips live collection entirely.
rm -rf "$RUN_DIR" "$ssh_live_flag"
mkdir -p "$RUN_DIR"
: >"$bootstrap_log"
: >"$ssh_live_cmds"
serial_rebooted="$work/serial-rebooted.log"
echo 'BdsDxe: starting Boot0001 "Limine"' >"$serial_rebooted"
ocr_screen() { echo "Booting"; }
run wait_for_unattended_install install "$serial_rebooted"
((status == 1)) || fail "post-reboot timeout did not fail (status $status)"
[[ ! -s $bootstrap_log && ! -s $ssh_live_cmds ]] ||
  fail "post-reboot timeout tried to collect from the live ISO: $(cat "$bootstrap_log" "$ssh_live_cmds")"
echo "ok - post-reboot timeout skips live failure artifact collection"

# 5) Fallback UEFI reboot (full-nvram, no named Limine/Omarchy Boot entry) still
# sets first_boot_at via the second BdsDxe boot line and unlocks the disk.
serial_fallback="$work/serial-fallback.log"
printf '%s\n'   'BdsDxe: starting Boot0002 "UEFI QEMU QEMU CD-ROM "'   'BdsDxe: starting Boot0001 "UEFI Misc Device"' >"$serial_fallback"
installed_system_started "$serial_fallback" || fail "fallback UEFI reboot was not detected by installed_system_started"
echo "ok - fallback UEFI reboot (full-nvram) is detected as installed system start"
: >"$work/serial-empty.log"
err=$(installed_system_started "$work/serial-empty.log" 2>&1) && fail "empty serial log matched installed_system_started"
[[ -z $err ]] || fail "empty serial log printed error: $err"
err=$(installed_system_started "$work/serial-missing.log" 2>&1) && fail "missing serial log matched installed_system_started"
[[ -z $err ]] || fail "missing serial log printed error: $err" 

unset -f collect_live_failure_artifacts installed_system_started ssh_live_root bootstrap_live_root_ssh
unset RUN_DIR

# -------------------------------------------- typing under the guest's layout
#
# type_text sends key positions, which the guest reads through the layout
# being typed into: KB_LAYOUT on the installed system, us on the live ISO. A
# layout whose keys type_text does not know is refused before a VM starts,
# on uk the two characters that move are typed on their uk keys, and on de
# the letters are, y and z swapped, while its symbols are refused.

take kb_layout_typeable
for layout in us uk de; do
  run kb_layout_typeable "$layout"
  ((status == 0)) || fail "the $layout layout was refused: $(cat "$work/out")"
done
run kb_layout_typeable fr
((status != 0)) || fail "the fr layout was accepted, where the passphrase omarchy types as o,qrchy"
grep -q "OMARCHY_INTEGRATION_KB_LAYOUT=fr" "$work/out" || fail "the refusal does not name the setting: $(cat "$work/out")"
echo "ok - a layout the harness cannot type is refused"

# What type_text pressed for each text, under each layout.
typed() {
  : >"$work/pressed"
  run type_text "$1"
  if ((status == 0)); then paste -sd' ' "$work/pressed"; else echo "a refusal: $(cat "$work/out")"; fi
}
take type_text
KB_LAYOUT=uk TYPE_LAYOUT=uk
[[ $(typed omarchy) == "o m a r c h y" ]] || fail "the passphrase was typed under uk as $(typed omarchy)"
[[ $(typed "test@omarchy.org") == "t e s t shift-apostrophe o m a r c h y dot o r g" ]] ||
  fail "the email was typed under uk as $(typed "test@omarchy.org")"
[[ $(typed "cd ~") == "c d spc shift-backslash" ]] || fail "~ was typed under uk as $(typed "cd ~")"
TYPE_LAYOUT=us
[[ $(typed "test@omarchy.org") == "t e s t shift-2 o m a r c h y dot o r g" ]] ||
  fail "the email was typed under us as $(typed "test@omarchy.org")"
[[ $(typed "cd ~") == "c d spc shift-grave_accent" ]] || fail "~ was typed under us as $(typed "cd ~")"
echo "ok - type_text types @ and ~ on the keys of the layout being typed into"

# de: the passphrase's y is on the z key, which is what makes an encrypted de
# install's boot a test of the LUKS prompt's layout.
TYPE_LAYOUT=de
[[ $(typed omarchy) == "o m a r c h z" ]] || fail "the passphrase was typed under de as $(typed omarchy)"
[[ $(typed "Zy 9") == "shift-y z spc 9" ]] || fail "letters were typed under de as $(typed "Zy 9")"
[[ $(typed "a-b") == "a refusal: type_text: cannot type - on the de layout" ]] || fail "a de symbol was typed: $(typed "a-b")"
TYPE_LAYOUT=us
echo "ok - type_text types de's letters with y and z swapped and refuses its symbols"

# The live ISO is us whatever the install was given.
take bootstrap_live_root_ssh grub_menus_waiting
FIRMWARE=uefi KB_LAYOUT=uk TYPE_LAYOUT=uk
ocr_screen() { echo "archiso login:"; }
wait_for_screen() { true; }
wait_for_ssh() { true; }
ssh_live_root() { true; }
type_text() { echo "$TYPE_LAYOUT $1" >>"$work/typed"; }
: >"$work/typed"
run bootstrap_live_root_ssh
((status == 0)) || fail "the live root login failed: $(cat "$work/out")"
if [[ ! -s $work/typed ]] || grep -qv '^us ' "$work/typed"; then
  fail "the live ISO was typed into as: $(cat "$work/typed")"
fi
echo "ok - the live ISO is typed into as us under a uk install"

# The live boot can take the VT back for tty1's installer after the login
# prompt has shown: the bootstrap command is typed only at a root prompt, on
# the VT just selected again, and an attempt that loses its console moves to
# the next VT instead of typing into the wizard.
type_text() { echo "$(grep ctrl-alt-f "$work/pressed" | tail -n1) $1" >>"$work/typed"; }
# tty3's root prompt never shows; tty4's does.
wait_for_screen() { [[ $(grep ctrl-alt-f "$work/pressed" | tail -n1) != ctrl-alt-f3 ]]; }
ssh_live_root() { grep -q curl "$work/typed"; }
: >"$work/pressed"
: >"$work/typed"
run bootstrap_live_root_ssh
((status == 0)) || fail "a lost root prompt on tty3 ended the scenario: $(cat "$work/out")"
grep -q '^ctrl-alt-f3 curl' "$work/typed" && fail "the bootstrap command was typed where no root prompt showed"
grep -q '^ctrl-alt-f4 curl' "$work/typed" || fail "the second attempt did not type on tty4: $(cat "$work/typed")"
echo "ok - the live root bootstrap types only at a root prompt, retrying on the next VT"

# The root prompt is matched in what OCR makes of it: the red "root@" comes
# out as noise, so the pattern rests on the rest, and the login banner alone
# ("archiso login: root") must not pass for a shell.
take bootstrap_live_root_ssh grub_menus_waiting
ocr_screen() { echo "archiso login:"; }
wait_for_screen() { grep -qi "$1" <<<"$screen"; }
ssh_live_root() { grep -q curl "$work/typed"; }
type_text() { echo "$(grep ctrl-alt-f "$work/pressed" | tail -n1) $1" >>"$work/typed"; }
screen=$'Omarchy 7.2.8-9-omarchy (tty3)\narchiso login: root\n11 iGarchiso \u00a5 #'
: >"$work/pressed"; : >"$work/typed"
run bootstrap_live_root_ssh
((status == 0)) || fail "the root prompt as OCR reads it was not taken for a shell: $(cat "$work/out")"
grep -q '^ctrl-alt-f3 curl' "$work/typed" || fail "the bootstrap command was not typed at the root prompt: $(cat "$work/typed")"
screen=$'Omarchy 7.2.8-9-omarchy (tty3)\narchiso login: root'
: >"$work/pressed"; : >"$work/typed"
run bootstrap_live_root_ssh
grep -q curl "$work/typed" && fail "the bootstrap command was typed at a login banner: $(cat "$work/typed")"
echo "ok - the root prompt is recognised as OCR reads it, and a login banner is not"

# SSH that never comes up fails after tty3, tty4 and tty5, within a bounded wait.
wait_for_screen() { true; }
ssh_live_root() { false; }
echo 0 >"$work/slept"
: >"$work/pressed"
: >"$work/typed"
run bootstrap_live_root_ssh
slept=$(<"$work/slept")
((status == 1)) || fail "a live root SSH that never came up did not fail (status $status)"
[[ $(grep -c curl "$work/typed") == 3 ]] || fail "expected three bootstrap attempts: $(cat "$work/typed")"
grep -q '^ctrl-alt-f5 curl' "$work/typed" || fail "the last attempt did not use tty5: $(cat "$work/typed")"
((slept <= 300)) || fail "three failed live root logins took ${slept}s"
echo "ok - live root SSH that never comes up fails after three VTs"

# A press that lands while GRUB shows its menu stops the countdown: on a
# luks-calibration run the VM sat at the menu until the 300 s ran out. The
# menu stays until something boots its entry.
ocr_screen() {
  if grep -qx ret "$work/pressed"; then
    echo "archiso login:"
  else
    printf '%s\n' "GNU GRUB version 2:2. 18-1" "Try Qmarchy (xe 64, xf4 UEFTI"
  fi
}
wait_for_screen() { true; }
ssh_live_root() { true; }
echo 0 >"$work/slept"
: >"$work/pressed"
: >"$work/typed"
run bootstrap_live_root_ssh
((status == 0)) || fail "a stopped GRUB countdown ended the scenario: $(cat "$work/out")"
[[ $(sed -n 2p "$work/pressed") == ret ]] || fail "the menu was not booted at the first sight of it: $(paste -sd' ' "$work/pressed")"
echo "ok - the live root bootstrap boots GRUB's entry when its countdown stopped"

# OCR is no signal for that menu: on a live-misc run it read the header as
# "GHU GRUE", and the VM sat at the menu for the 300 s. GRUB draws the menu
# on the serial console too, and says there when it boots an entry.
SERIAL_LOG="$work/serial.log"
grub_serial() {
  printf '%s\r\n' 'BdsDxe: starting Boot0002 "UEFI QEMU DVD-ROM QM00011 " from PciRoot(0x0)/Pci(0x1F,0x2)/Sata(0x5,0xFFFF,0x0)' \
    'GNU GRUB  version 2:2.16-1' '*Install' ' Just try' \
    '   The highlighted entry will be executed automatically in 3s.' '   The highlighted entry will be executed automatically in 2s.' \
    '   The highlighted entry will be executed automatically in 1s.' "$@" >"$SERIAL_LOG"
}
grub_serial
# The menu, as OCR misread it, until Return boots its entry; then the boot,
# which takes a while and leaves the serial console as it was, then the
# login prompt.
count="$work/ocr-count"
ocr_screen() {
  if ! grep -qx ret "$work/pressed"; then
    printf '%s\n' "GHU GRUE wersion 2:2016-1" "Just tny"
    return
  fi
  local n=$(($(cat "$count" 2>/dev/null || echo 0) + 1))
  echo "$n" >"$count"
  if ((n > 3)); then
    [[ -f $work/login-shown ]] || { touch "$work/login-shown"; echo "(login prompt)" >>"$work/pressed"; }
    echo "archiso login:"
  else
    echo "OMARCHY"
  fi
}
rm -f "$count" "$work/login-shown"
echo 0 >"$work/slept"
: >"$work/pressed"
: >"$work/typed"
run bootstrap_live_root_ssh
((status == 0)) || fail "a stopped GRUB countdown OCR misread ended the scenario: $(cat "$work/out")"
[[ $(sed -n 2p "$work/pressed") == ret ]] || fail "the menu on the serial console was not booted: $(paste -sd' ' "$work/pressed")"
[[ $(sed '/^(login prompt)$/q' "$work/pressed" | grep -cx ret) == 1 ]] ||
  fail "Return was pressed again while the entry booted: $(paste -sd' ' "$work/pressed")"
echo "ok - the live root bootstrap boots GRUB's entry by what the serial console shows, once"

# Once GRUB has booted its entry, or never drew a menu there (a hidden one),
# Return would go to the live system instead: none is pressed, whatever OCR
# makes of the boot.
ocr_screen() {
  local n=$(($(cat "$count" 2>/dev/null || echo 0) + 1))
  echo "$n" >"$count"
  if ((n > 3)); then
    [[ -f $work/login-shown ]] || { touch "$work/login-shown"; echo "(login prompt)" >>"$work/pressed"; }
    echo "archiso login:"
  else
    echo "OMARCHY"
  fi
}
for case in booted hidden; do
  if [[ $case == booted ]]; then
    grub_serial "Booting \`Install'"
  else
    printf '%s\r\n' 'BdsDxe: starting Boot0002 "UEFI QEMU DVD-ROM QM00011 "' >"$SERIAL_LOG"
  fi
  rm -f "$count" "$work/login-shown"
  echo 0 >"$work/slept"
  : >"$work/pressed"
  : >"$work/typed"
  run bootstrap_live_root_ssh
  ((status == 0)) || fail "the live root login failed after a $case menu: $(cat "$work/out")"
  grep -qx ret < <(sed '/^(login prompt)$/q' "$work/pressed") &&
    fail "Return was pressed before the login prompt after a $case menu: $(paste -sd' ' "$work/pressed")"
done
echo "ok - no Return is pressed once GRUB has booted, or when its menu is hidden"
unset SERIAL_LOG

# pxe's NBD wait keeps to its 900 s when a load has failed and the return to
# the menu takes the menu wait's whole time. (The first wait for the menu,
# before the NBD wait starts, has its own 300 s.)
take_from "$ROOT/test/integration.d/pxe-test.sh" netboot_into_installer
SSH_KEY="$work/id_ed25519" RUN_DIR="$work/pxe-run" TFTP_ROOT="$work/tftp" CIDATA_IMG="$work/cidata.img"
mkdir -p "$RUN_DIR"
detect_packages() { :; }
build_cidata() { :; }
start_vm() { :; }
qemu-img() { :; }
nbd_dialed() { false; }
wait_for_live_root_ssh() { :; }
bootstrap_live_root_ssh() { :; }
LIVE_CIDATA_SMBIOS=()
# The wait at the menu takes all the time it is given, and the load fails
# 600 s into the NBD wait: a retry that started its own 900 s would take
# 300 + 600 + 900 s.
wait_for_screen() { sleep "$2"; }
: >"$RUN_DIR/serial.log"
nbd_dialed() {
  (($(<"$work/slept") >= 300 + 600)) && ! grep -q 'Boot failed' "$RUN_DIR/serial.log" &&
    echo "Boot failed: press a key to retry" >>"$RUN_DIR/serial.log"
  return 1
}
echo 0 >"$work/slept"
run netboot_into_installer
slept=$(<"$work/slept")
((status == 1)) || fail "a PXE boot that never dials NBD did not fail (status $status)"
grep -q "Timed out waiting for the guest to dial the NBD export" "$work/out" ||
  fail "the NBD wait was never reached: $(tail -n3 "$work/out")"
((slept <= 300 + 900 + 10)) || fail "pxe's 900 s NBD wait took ${slept}s after a failed load"
echo "ok - pxe's NBD wait keeps to 900 s after a failed load"

# The factory first boot's keyboard step takes English (US) and loads it,
# so what the form asks for next is typed as us: on uk keys, a password
# with an @ arrives with a " in its place.
take_from "$ROOT/test/integration.d/factory-reset-test.sh" drive_first_boot
take type_text
KB_LAYOUT=uk TYPE_LAYOUT=uk GUEST_HOSTNAME=omarchy-test
wait_for_screen() { true; }
printf '%s\n' "Select keyboard layout" "Username" "Password" "Confirm password" \
  "Hostname" "Timezone" "Does this look right?" >"$work/screens"
ocr_screen() { # each form screen once, in order
  head -n1 "$work/screens"
  sed -i 1d "$work/screens"
}
: >"$work/pressed"
GUEST_PASSWORD=pass@word run drive_first_boot
((status == 0)) || fail "the first-boot form stopped under uk: $(tail -n3 "$work/out")"
grep -qx shift-2 "$work/pressed" || fail "the password's @ was not typed as us after the keyboard step: $(paste -sd' ' "$work/pressed")"
! grep -qx shift-apostrophe "$work/pressed" || fail "the password's @ was typed on its uk key after the form loaded us"
echo "ok - the factory first boot is typed into as us after its keyboard step"

# ------------------------------------------- the boot wait unlocks the disk
#
# Every boot of an install stops at the LUKS prompt, scenario
# overlays included. A busybox initramfs (systemd-boot's, omarchy-splash
# Limine installs, and legacy BIOS or rebuilt Limine installs) asks
# with the splash's field or Plymouth's lock field, which OCR reads as the logo
# and nothing else; wait_for_ssh types into it as the install wait does, and
# not into a booted console.

take wait_for_ssh answer_luks_prompt type_text
KB_LAYOUT=uk TYPE_LAYOUT=uk
ssh_guest() { [[ $(paste -sd' ' "$work/pressed") == *"o m a r c h y ret"* ]]; }
for screen in "OMARCHY" "nmaeryy" "nmAgray" "$(printf 'nmAgray\nDE')" "" "A password is required to access the root volume:"; do
  ocr_screen() { printf '%s' "$screen"; }
  echo 0 >"$work/slept"
  : >"$work/pressed"
  run wait_for_ssh 300
  slept=$(<"$work/slept")
  ((status == 0)) || fail "a boot at the prompt reading \"$screen\" was not unlocked: $(tail -n3 "$work/out")"
  limit=6; [[ -n $screen ]] || limit=10
  ((slept <= limit)) || fail "wait_for_ssh took ${slept}s to unlock \"$screen\" (expected <= ${limit}s)"
done
echo "ok - wait_for_ssh unlocks shaded/garbled logo prompts fast (<= 6s)"

for non_luks in "omarchy-test login:" "login:" "Reboot Now" "Booting"; do
  ocr_screen() { echo "$non_luks"; }
  : >"$work/pressed"
  run wait_for_ssh 20
  ((status == 1)) || fail "non-LUKS screen \"$non_luks\" did not time out (status $status): $(tail -n3 "$work/out")"
  [[ ! -s $work/pressed ]] || fail "wait_for_ssh typed into \"$non_luks\": $(paste -sd' ' "$work/pressed")"
done
echo "ok - wait_for_ssh never types into login, reboot, or boot screens"

# An unattended first login must close Welcome once it is visible, then wait
# for first-run to finish and the menu to answer as on images without Welcome.
(
  take_from "$ROOT/test/integration.d/desktop-test.sh" settled_now
  pgrep() { return "$first_run_rc"; }
  omarchy-provision-first-run() { :; }
  omarchy-launch-welcome() { :; }
  timeout() {
    case "$*" in
      *"call omarchy.welcome state"*) echo "$tour" ;;
      *"hide omarchy.welcome") touch "$work/closed" ;;
      *"call omarchy.menu ping"*) echo "$menu" ;;
    esac
  }
  first_run_rc=0 tour=opening menu=ok
  if settled_now || [[ -e $work/closed ]]; then fail "interrupted Welcome before it was shown"; fi
  tour=shown
  if settled_now || [[ ! -e $work/closed ]]; then fail "did not close Welcome and keep waiting for setup"; fi
  first_run_rc=1 menu=busy
  if settled_now; then fail "settled before the menu answered"; fi
  menu=ok
  settled_now || fail "desktop did not settle after setup"
)
echo "ok - the desktop observer dismisses Welcome and waits for setup and the menu"

# ------------------------------------------ --reuse-base and the settings
#
# --reuse-base boots the base image a saved install left in BASE_DIR, so
# every setting that changes what was installed must give it its own folder:
# the firmware, the variant, the keyboard, the UKI, the disk size and the
# kernel. The default settings keep the folder encrypted installs always had,
# so the bases already saved are still found, and an unencrypted one from
# before is not.

# The naming is the top-level block from BASE_DIR= to RUN_DIR=.
naming=$(sed -n '/^BASE_DIR="/,/^RUN_DIR=/p' "$harness")
[[ -n $naming ]] || fail "the harness no longer names its base folder with BASE_DIR"
base_dir() { # [VAR=value]...
  local ROOT=/r ISO=/i/omarchy-9.9.9.iso FIRMWARE=uefi VARIANT=default KB_LAYOUT=us \
    UKI=false BOOT_LOADER="" DISK_GB=40 DISK_BUS=virtio GUEST_USER=omarchy CPU_FLAGS="" INSTALL_KERNEL=linux-omarchy SCENARIO=boot setting BASE_DIR RUN_DIR
  for setting; do eval "local $setting"; done
  eval "$naming"
  echo "$BASE_DIR"
}

[[ $(base_dir) == /r/test-runs/omarchy-9.9.9-integration-luks ]] ||
  fail "the default install's base folder moved to $(base_dir), so the saved ones are not reused"
declare -A seen=([$(base_dir)]="the default settings")
for setting in FIRMWARE=bios VARIANT=small KB_LAYOUT=uk UKI=true BOOT_LOADER=limine DISK_GB=24 DISK_BUS=nvme GUEST_USER=alice CPU_FLAGS=-aes INSTALL_KERNEL=linux; do
  dir=$(base_dir "$setting")
  [[ ! -v seen[$dir] ]] || fail "$setting reuses the base of ${seen[$dir]} ($dir)"
  seen[$dir]=$setting
  [[ $(base_dir "$setting") == "$dir" ]] || fail "$setting does not find its own base again"
done
echo "ok - each install setting saves and reuses its own base"

# ------------------------------------------- live root SSH from the cidata drive
#
# The live ISO's cloud-init reads the cidata drive as NoCloud. Its user-data
# authorizes the harness key for root, which the image's cloud.cfg would wrap
# in a "log in as the default user" command (disable_root: true), and creates
# no default user.

take cidata_cloud_init
SSH_KEY="$work/id_ed25519"
mkdir -p "$work/cidata"
run cidata_cloud_init "$work/cidata"
((status == 0)) || fail "cidata_cloud_init failed: $(cat "$work/out")"
grep -qx 'instance-id: .*' "$work/cidata/meta-data" || fail "no NoCloud meta-data on the cidata drive"
user_data=$(cat "$work/cidata/user-data")
[[ $(head -n1 <<<"$user_data") == "#cloud-config" ]] || fail "user-data is not cloud-config: $user_data"
grep -qx 'disable_root: false' <<<"$user_data" || fail "root's key would be disabled: $user_data"
grep -qx 'users: \[\]' <<<"$user_data" || fail "cloud-init would create its default user: $user_data"
grep -qxF "  - $(cat "$SSH_KEY.pub")" <<<"$user_data" || fail "the harness key is not authorized: $user_data"
grep -q 'cidata_cloud_init "\$dir"' "$harness" || fail "build_cidata does not put the cloud-init files on the drive"
echo "ok - the cidata drive authorizes the harness key for the live ISO's root"

# Both live-SSH waits keep to their budget by the clock, when each refused
# attempt itself takes ConnectTimeout (5 s).
take wait_for_live_root_ssh
ssh_live_root() { sleep 5; false; }
echo 0 >"$work/slept"
run wait_for_live_root_ssh 120
slept=$(<"$work/slept")
((status == 1)) || fail "live root SSH that never came up did not time out (status $status)"
((slept <= 120 + 10)) || fail "a 120 s live-SSH wait took ${slept}s"
take bootstrap_live_root_ssh grub_menus_waiting
wait_for_screen() { true; }
echo 0 >"$work/slept"
: >"$work/typed"
run bootstrap_live_root_ssh
slept=$(<"$work/slept")
((status == 1)) || fail "the live root bootstrap did not fail (status $status)"
((slept <= 3 * (60 + 10) + 3 * 40)) || fail "three 60 s bootstrap attempts took ${slept}s"
echo "ok - the live-SSH waits keep to their budget when each attempt takes 5 s"

# ------------------------------------------ the first boot's update units
#
# The installer marks updates as applied after its last pacman transaction,
# so an install from this tree must skip the ConditionNeedsUpdate= units on
# its first boot. A released ISO from before that change runs them; it is
# installed only to start an upgrade from, so that is noted, not failed.

take check_first_boot_update_units
units="$work/first-boot-update-units.txt"
printf 'Id=ldconfig.service\nConditionResult=no\n\nId=systemd-sysusers.service\nConditionResult=no\n' >"$units"
RELEASE_ISO=false
run check_first_boot_update_units "$units"
((status == 0)) || fail "a first boot that skipped the update units failed: $(cat "$work/out")"

printf 'Id=ldconfig.service\nConditionResult=yes\n\nId=systemd-sysusers.service\nConditionResult=no\n' >"$units"
run check_first_boot_update_units "$units"
((status == 1)) || fail "an install from this tree that ran the update units passed (status $status)"
grep -q "First boot ran the ConditionNeedsUpdate= units" "$work/out" || fail "no message: $(cat "$work/out")"

RELEASE_ISO=true
run check_first_boot_update_units "$units"
((status == 0)) || fail "a release ISO that ran the update units failed the install: $(cat "$work/out")"
grep -q "First boot ran the ConditionNeedsUpdate= units" "$work/out" || fail "the release's first boot was not noted: $(cat "$work/out")"
echo "ok - only an install from this tree fails for running the first boot's update units"

# ------------------------------------------ install fast-path regression guards
#
# Default UEFI installs from this tree must reuse the pre-built initramfs/UKI,
# install zero deferred packages in helpers/flush-packages.sh, and stay within
# the Configuring system and Finalize boot budgets.

take check_install_fast_path
inst_log="$work/omarchy-install.log"
inst_timing="$work/omarchy-install-timing.json"

write_clean_install() {
  local boot_line="${1:-    › using pre-built initramfs for linux-omarchy (92 MiB)}"
  local flush_extra="${2:-}"
  local cfg_s="${3:-0.67}"
  local boot_s="${4:-1.63}"
  cat >"$inst_log" <<LOG
[2026-12-05 20:00:00] Starting: /usr/share/omarchy/install/helpers/flush-packages.sh
${flush_extra}[2026-12-05 20:00:00] Completed: /usr/share/omarchy/install/helpers/flush-packages.sh
${boot_line}
LOG
  cat >"$inst_timing" <<JSON
{
  "duration": 21.4,
  "phases": [
    {"name": "Configuring system", "elapsed": ${cfg_s}},
    {"name": "Finalizing boot and user", "elapsed": ${boot_s}, "steps": [
      {"name": "Finalize boot", "elapsed": ${boot_s}}
    ]}
  ]
}
JSON
}

RELEASE_ISO=false FIRMWARE=uefi KB_LAYOUT=us INSTALL_KERNEL=linux-omarchy VARIANT=default PLATFORM="" OMARCHY_ISO_THROTTLE_BPS="" CPU_FLAGS=""
write_clean_install
run check_install_fast_path "$inst_log" "$inst_timing"
((status == 0)) || fail "clean systemd-boot fast-path install failed: $(cat "$work/out")"

write_clean_install "    › deployed pre-built UKI (112 MiB)"
run check_install_fast_path "$inst_log" "$inst_timing"
((status == 0)) || fail "clean Limine pre-built UKI install failed: $(cat "$work/out")"

write_clean_install "    [step] BOOT.omarchy-boot-switch install (boot images built on this machine): 6.58s"
run check_install_fast_path "$inst_log" "$inst_timing"
((status == 1)) || fail "install that rebuilt boot images locally passed (status $status)"
grep -q "did not reuse the pre-built initramfs/UKI" "$work/out" || fail "missing pre-built message: $(cat "$work/out")"

write_clean_install "    › using pre-built initramfs for linux-omarchy (92 MiB)" $'Packages (2) linux-omarchy-xpadneo-1:7.3.6-11  xpadneo-0.10.5-2\n'
run check_install_fast_path "$inst_log" "$inst_timing"
((status == 1)) || fail "install with deferred flush-packages.sh pacman passed (status $status)"
grep -q "deferred pacman packages" "$work/out" || fail "missing flush-packages message: $(cat "$work/out")"

write_clean_install "    › using pre-built initramfs for linux-omarchy (92 MiB)" "" 3.10 1.63
run check_install_fast_path "$inst_log" "$inst_timing"
((status == 1)) || fail "slow Configuring system passed (status $status)"
grep -q "Configuring system took 3.10s" "$work/out" || fail "missing config budget message: $(cat "$work/out")"

write_clean_install "    › using pre-built initramfs for linux-omarchy (92 MiB)" "" 0.67 6.58
run check_install_fast_path "$inst_log" "$inst_timing"
((status == 1)) || fail "slow Finalize boot passed (status $status)"
grep -q "Finalize boot took 6.58s" "$work/out" || fail "missing boot budget message: $(cat "$work/out")"

# Non-default layouts, BIOS, and synthetic platforms may rebuild the UKI and
# skip timing budgets, but still must not run deferred flush-packages.sh pacman.
write_clean_install "    [step] BOOT.omarchy-boot-switch install (boot images built on this machine): 6.58s" "" 0.80 6.58
KB_LAYOUT=de run check_install_fast_path "$inst_log" "$inst_timing"
((status == 0)) || fail "kb-de rebuild was rejected: $(cat "$work/out")"
FIRMWARE=bios run check_install_fast_path "$inst_log" "$inst_timing"
((status == 0)) || fail "BIOS rebuild was rejected: $(cat "$work/out")"
PLATFORM=aarch64-n1x run check_install_fast_path "$inst_log" "$inst_timing"
((status == 0)) || fail "aarch64-n1x rebuild was rejected: $(cat "$work/out")"

# Non-default variants skip timing ceilings while keeping the pre-built check.
write_clean_install "    › using pre-built initramfs for linux-omarchy (92 MiB)" "" 4.00 7.00
VARIANT=usb2-4g run check_install_fast_path "$inst_log" "$inst_timing"
((status == 0)) || fail "non-default variant was failed by default timing budgets: $(cat "$work/out")"

# Snapdragon ISOs skip the generic pre-built UKI (generic QEMU cannot use the
# Qualcomm UKI), so only deferred flush-packages.sh installs fail them.
write_clean_install "    [step] BOOT.omarchy-boot-switch install (boot images built on this machine): 97.9s" "" 0.80 97.9
ISO=/tmp/omarchy-2026-12-05-snapdragon-edge.iso run check_install_fast_path "$inst_log" "$inst_timing"
((status == 0)) || fail "Snapdragon ISO was failed on generic QEMU rebuild: $(cat "$work/out")"
write_clean_install "    [step] BOOT.omarchy-boot-switch install (boot images built on this machine): 97.9s" $'Packages (2) linux-omarchy-xpadneo-1:7.3.6-11  xpadneo-0.10.5-2\n' 0.80 97.9
ISO=/tmp/omarchy-2026-12-05-snapdragon-edge.iso run check_install_fast_path "$inst_log" "$inst_timing"
((status == 1)) || fail "Snapdragon ISO with deferred flush-packages.sh passed (status $status)"

# Binary/NUL bytes in the install log must not break pre-built log detection.
write_clean_install
printf '\0' >>"$inst_log"
ISO=/tmp/omarchy-2026-12-05-fast-edge.iso run check_install_fast_path "$inst_log" "$inst_timing"
((status == 0)) || fail "install log with NUL byte failed pre-built check: $(cat "$work/out")"

# Non-numeric, negative, and corrupt timing JSON must fail, never coerce to 0.
write_clean_install "    › using pre-built initramfs for linux-omarchy (92 MiB)" "" '"bad"' 1.63
ISO=/tmp/omarchy-2026-12-05-fast-edge.iso run check_install_fast_path "$inst_log" "$inst_timing"
((status == 1)) || fail "non-numeric timing passed (status $status)"
write_clean_install "    › using pre-built initramfs for linux-omarchy (92 MiB)" "" -1 1.63
ISO=/tmp/omarchy-2026-12-05-fast-edge.iso run check_install_fast_path "$inst_log" "$inst_timing"
((status == 1)) || fail "negative timing passed (status $status)"
printf '{not json' >"$inst_timing"
ISO=/tmp/omarchy-2026-12-05-fast-edge.iso run check_install_fast_path "$inst_log" "$inst_timing"
((status == 1)) || fail "corrupt timing JSON passed (status $status)"

# Released, stable, and rc ISOs are noted, not failed; edge and rehearsal fail.
write_clean_install "    [step] BOOT.omarchy-boot-switch install (boot images built on this machine): 6.58s" "" 4.00 7.00
ISO=/tmp/omarchy-2026-12-05-fast-rehearsal.iso run check_install_fast_path "$inst_log" "$inst_timing"
((status == 1)) || fail "rehearsal ISO did not fail fast-path guard (status $status)"
ISO=/tmp/omarchy-2026-12-05-fast-quattro.iso run check_install_fast_path "$inst_log" "$inst_timing"
((status == 0)) || fail "stable ISO failed fast-path guard: $(cat "$work/out")"
ISO=/tmp/omarchy-2026-12-05-fast-rc.iso run check_install_fast_path "$inst_log" "$inst_timing"
((status == 0)) || fail "rc ISO failed fast-path guard: $(cat "$work/out")"
RELEASE_ISO=true ISO=/tmp/omarchy-2026-12-05-fast-edge.iso run check_install_fast_path "$inst_log" "$inst_timing"
((status == 0)) || fail "release ISO failed fast-path guard: $(cat "$work/out")"
RELEASE_ISO=false ISO=""
echo "ok - check_install_fast_path catches local UKI rebuilds, deferred pacman, and phase regressions"


# ------------------------------------------ aarch64 host support in base-test.sh
#
# When run on an aarch64 host, base-test.sh must configure AAVMF firmware,
# aa64 EFI names, the ARM mirror, virtio-scsi CD-ROM, and ttyAMA0 serial
# without breaking x86_64 defaults.

take cidata_cloud_init
eval "$(sed -n '/^build_cidata() {$/,/^  mcopy -i "\$CIDATA_IMG"/p' "$harness"; echo '}')"
HOST_ARCH=aarch64
DISK_GB=40 UKI=false BOOT_LOADER="" INSTALL_KERNEL=linux-omarchy KB_LAYOUT=us
GUEST_HOSTNAME=omarchy-test SETTINGS_PACKAGE=omarchy-settings RUNTIME_PACKAGE=omarchy
CIDATA_IMG="$work/cidata-arm64.img"
printf '#!/bin/sh\nexit 0\n' >"$work/bin/mkfs.vfat"
printf '#!/bin/sh\nexit 0\n' >"$work/bin/mcopy"
chmod +x "$work/bin/mkfs.vfat" "$work/bin/mcopy"
build_cidata
arm_cfg="$BASE_DIR/cidata/user_configuration.json"
[[ $(jq -r .omarchy_install.boot.efi_binary "$arm_cfg") == limine_aa64.efi ]] \
  || fail "aarch64 build_cidata wrote wrong efi_binary: $(jq -r .omarchy_install.boot.efi_binary "$arm_cfg")"
[[ $(jq -r '.mirror_config.custom_servers[0].url' "$arm_cfg") == *"arm-mirror.omarchy.org"* ]] \
  || fail "aarch64 build_cidata did not use arm-mirror.omarchy.org"
echo "ok - build_cidata uses aa64 EFI binary and arm-mirror on aarch64"

HOST_ARCH=x86_64
build_cidata
[[ $(jq -r .omarchy_install.boot.efi_binary "$arm_cfg") == limine_x64.efi ]] \
  || fail "x86_64 build_cidata wrote wrong efi_binary: $(jq -r .omarchy_install.boot.efi_binary "$arm_cfg")"
[[ $(jq -r '.mirror_config.custom_servers[0].url' "$arm_cfg") == *'mirror.omarchy.org/$repo/os/$arch'* ]] \
  || fail "x86_64 build_cidata lost x86 mirror URL"
echo "ok - build_cidata keeps x64 EFI binary and x86 mirror on x86_64"

take start_vm
for bin in qemu-system-aarch64 qemu-system-x86_64; do
  printf '#!/bin/sh\nprintf "%%s\\n" "$0" "$@" >"%s/%s.args"\n' "$work" "$bin" >"$work/bin/$bin"
  chmod +x "$work/bin/$bin"
done
FIRMWARE=uefi OVMF_CODE="$work/code.fd" ACTIVE_OVMF="$work/vars.fd"
MEMORY=8192 DISK_CACHE="" OMARCHY_DISK_DRIVE_OPTS="" CPU_FLAGS=""
SSH_PORT=2322 NETDEV_EXTRA="" NIC_EXTRA="" QMP_SOCK="$work/qmp.sock" PIDFILE="$work/qemu.pid"

HOST_ARCH=aarch64 start_vm "$work/d.qcow2" "$work/s.log"
grep -qxF "$work/bin/qemu-system-aarch64" "$work/qemu-system-aarch64.args" || fail "start_vm did not invoke qemu-system-aarch64"
grep -qxF "virtio-gpu-pci" "$work/qemu-system-aarch64.args" || fail "start_vm missing virtio-gpu-pci on aarch64"
grep -qxF "qemu-xhci" "$work/qemu-system-aarch64.args" || fail "start_vm missing qemu-xhci on aarch64"
grep -qxF "usb-kbd" "$work/qemu-system-aarch64.args" || fail "start_vm missing usb-kbd on aarch64"
echo "ok - start_vm launches qemu-system-aarch64 with virt/xhci/virtio-gpu on aarch64"

HOST_ARCH=x86_64 start_vm "$work/d.qcow2" "$work/s.log"
grep -qxF "$work/bin/qemu-system-x86_64" "$work/qemu-system-x86_64.args" || fail "start_vm did not invoke qemu-system-x86_64"
grep -qxF "virtio-vga" "$work/qemu-system-x86_64.args" || fail "start_vm missing virtio-vga on x86_64"
echo "ok - start_vm keeps qemu-system-x86_64 with q35/virtio-vga on x86_64"

# NVMe target disk bus and custom owner username in build_cidata and start_vm.
DISK_BUS=nvme
eval "$(sed -n '/^case "\$DISK_BUS" in$/,/^esac$/p' "$harness")"
GUEST_USER=alice build_cidata
[[ $(jq -r '.disk_config.device_modifications[0].device' "$arm_cfg") == /dev/nvme0n1 ]] \
  || fail "nvme build_cidata wrote wrong device: $(jq -r '.disk_config.device_modifications[0].device' "$arm_cfg")"
[[ $(jq -r '.users[0].username' "$BASE_DIR/cidata/user_credentials.json") == alice ]] \
  || fail "custom-user build_cidata wrote wrong username: $(jq -r '.users[0].username' "$BASE_DIR/cidata/user_credentials.json")"
start_vm "$work/d.qcow2" "$work/s.log"
grep -qxF "nvme,drive=drive0,serial=omarchy0,bootindex=1" "$work/qemu-system-x86_64.args" \
  || fail "start_vm with DISK_BUS=nvme did not attach -device nvme"
! grep -qxF "virtio-blk-pci,drive=drive0,bootindex=1" "$work/qemu-system-x86_64.args" \
  || fail "start_vm with DISK_BUS=nvme still attached virtio-blk-pci"
DISK_BUS=virtio TARGET_DISK=/dev/vda
echo "ok - build_cidata and start_vm support NVMe (/dev/nvme0n1) and custom usernames"

# ------------------------------------------ parallel Secure Boot wave runner
#
# secure-boot-test.sh runs independent SB overlays in parallel waves; verify
# the wave runner aggregates pass/fail counts, catches silent non-zero exits,
# and replays worker logs cleanly.

sb_script="$ROOT/test/integration.d/secure-boot-test.sh"
bash -n "$sb_script"
take_from "$sb_script" sb_worker_limit run_sb_wave
stop_sb_vm() { :; }
SB_RUN_DIR="$work/sb-wave"
mkdir -p "$SB_RUN_DIR"
SB_BASE_PORT=2400 MEMORY=8192 FAILURES=0 KNOWN_FAILURES=0 WAVE_PIDS=()
sb_ok() { echo "ok - worker ran on port $SSH_PORT"; }
sb_fail_count() { echo "not ok - counted failure"; FAILURES=2; KNOWN_FAILURES=1; }
sb_fail_exit() { echo "boom"; exit 7; }
run_sb_wave "w1:sb_ok" "w2:sb_fail_count" "w3:sb_fail_exit" >"$work/wave.out" 2>&1
((FAILURES == 3)) || fail "run_sb_wave expected FAILURES=3 (2 counted + 1 exit), got $FAILURES"
((KNOWN_FAILURES == 1)) || fail "run_sb_wave expected KNOWN_FAILURES=1, got $KNOWN_FAILURES"
grep -q "worker ran on port 2410" "$work/wave.out" || fail "worker 1 did not get isolated SSH port: $(cat "$work/wave.out")"
grep -q "not ok - w3 exited with status 7" "$work/wave.out" || fail "worker 3 non-zero exit was not reported"
echo "ok - secure-boot run_sb_wave isolates ports and aggregates failures"

# ---------------------------------------- boot coredump and dmesg health checks
#
# Both first boot and everyday boot fail hard on any recorded coredump or any
# non-benign kernel error (dmesg --level=err,crit,alert,emerg), and fail closed
# when SSH or the guest command fails.

take filter_qemu_dmesg_errors collect_guest_coredumps collect_guest_dmesg_errors check_first_boot_health

filtered=$(printf "%s\n" \
  "[    7.251331] [      T1] virt/tdx: TDX not supported by the host platform" \
  "[    0.075172] [      T0] RDSEED32 is broken. Disabling the corresponding CPUID bit." | filter_qemu_dmesg_errors)
[[ -z $filtered ]] || fail "benign QEMU host-CPU lines were not filtered: $filtered"

filtered=$(printf "%s\n" \
  "[    7.251331] [      T1] virt/tdx: TDX not supported by the host platform" \
  "[   12.001000] [     T42] BTRFS error (device dm-0): superblock checksum mismatch" | filter_qemu_dmesg_errors)
grep -Fq "BTRFS error (device dm-0): superblock checksum mismatch" <<<"$filtered" ||
  fail "real kernel error was dropped by filter_qemu_dmesg_errors: $filtered"
! grep -Fq "virt/tdx" <<<"$filtered" || fail "benign TDX line leaked alongside real error: $filtered"

filtered=$(filter_qemu_dmesg_errors </dev/null)
[[ -z $filtered ]] || fail "empty dmesg produced filtered output: $filtered"

# collect_guest_coredumps: clean ("No coredumps found." rc=1) -> empty; crash -> captured; error -> fails closed.
ssh_sudo() { bash -c "$1"; }
mkdir -p "$work/health-bin"
cat >"$work/health-bin/coredumpctl" <<'EOF'
#!/bin/bash
case "${MOCK_COREDUMP_MODE:-clean}" in
  clean) echo "No coredumps found." >&2; exit 1 ;;
  crash) echo "Mon 2026-12-28 01:55:12 UTC 1234 1000 1000 SIGSEGV present /usr/bin/foo"; exit 0 ;;
  error) echo "Failed to open journal" >&2; exit 2 ;;
esac
EOF
chmod +x "$work/health-bin/coredumpctl"

PATH="$work/health-bin:$PATH" MOCK_COREDUMP_MODE=clean collect_guest_coredumps "$work/cd-clean.txt"
[[ ! -s $work/cd-clean.txt ]] || fail "clean coredumpctl produced non-empty file: $(cat "$work/cd-clean.txt")"

PATH="$work/health-bin:$PATH" MOCK_COREDUMP_MODE=crash collect_guest_coredumps "$work/cd-crash.txt"
grep -Fq "/usr/bin/foo" "$work/cd-crash.txt" || fail "coredump list was not recorded: $(cat "$work/cd-crash.txt")"

PATH="$work/health-bin:$PATH" MOCK_COREDUMP_MODE=error collect_guest_coredumps "$work/cd-err.txt"
grep -Fq "coredumpctl failed (rc=2)" "$work/cd-err.txt" || fail "coredumpctl error did not fail closed: $(cat "$work/cd-err.txt")"

ssh_sudo() { return 255; }
collect_guest_coredumps "$work/cd-ssh.txt"
grep -Fq "could not query coredumps over SSH" "$work/cd-ssh.txt" || fail "SSH failure did not fail closed for coredumps"

# collect_guest_dmesg_errors: benign only -> empty; real error -> recorded; SSH/dmesg failure -> fails closed.
ssh_sudo() {
  case "${MOCK_DMESG_MODE:-benign}" in
    benign) echo "[    7.251331] [      T1] virt/tdx: TDX not supported by the host platform" ;;
    real)
      echo "[    7.251331] [      T1] virt/tdx: TDX not supported by the host platform"
      echo "[   14.123456] [     T99] EXT4-fs error (device vda2): ext4_lookup"
      ;;
    fail) return 1 ;;
  esac
}
MOCK_DMESG_MODE=benign collect_guest_dmesg_errors "$work/dm-raw.txt" "$work/dm-filt.txt"
[[ ! -s $work/dm-filt.txt ]] || fail "benign-only dmesg produced non-empty filtered file: $(cat "$work/dm-filt.txt")"

MOCK_DMESG_MODE=real collect_guest_dmesg_errors "$work/dm-raw.txt" "$work/dm-filt.txt"
grep -Fq "EXT4-fs error" "$work/dm-filt.txt" || fail "real dmesg error was not recorded: $(cat "$work/dm-filt.txt")"

MOCK_DMESG_MODE=fail collect_guest_dmesg_errors "$work/dm-ssh-raw.txt" "$work/dm-ssh.txt"
grep -Fq "could not query dmesg over SSH" "$work/dm-ssh.txt" || fail "dmesg SSH failure did not fail closed"

# check_first_boot_health: clean passes; coredump, kernel error, or SSH error fails (even with RELEASE_ISO=true).
: >"$work/empty.txt"
run check_first_boot_health "$work/empty.txt" "$work/empty.txt"
((status == 0)) || fail "clean first boot health failed: $(cat "$work/out")"

run check_first_boot_health "$work/cd-crash.txt" "$work/empty.txt"
((status == 1)) || fail "first boot coredump passed (status $status)"
grep -Fq "/usr/bin/foo" "$work/out" || fail "first boot coredump output missing: $(cat "$work/out")"

run check_first_boot_health "$work/empty.txt" "$work/dm-filt.txt"
((status == 1)) || fail "first boot dmesg error passed (status $status)"
grep -Fq "EXT4-fs error" "$work/out" || fail "first boot dmesg error output missing: $(cat "$work/out")"

RELEASE_ISO=true run check_first_boot_health "$work/cd-ssh.txt" "$work/dm-ssh.txt"
((status == 1)) || fail "release ISO bypassed first boot health failure (status $status)"

grep -q 'check_first_boot_health "\$RUN_DIR/first-boot-coredumps.txt" "\$RUN_DIR/first-boot-dmesg-errors.txt"' "$harness" ||
  fail "install_phase does not enforce check_first_boot_health in RUN_DIR"
grep -q 'collect_guest_coredumps "\$RUN_DIR/coredumps.txt"' "$ROOT/test/integration.d/boot-test.sh" ||
  fail "boot-test.sh does not collect coredumps"
grep -q 'collect_guest_dmesg_errors "\$RUN_DIR/dmesg-errors.raw.txt" "\$RUN_DIR/dmesg-errors.txt"' "$ROOT/test/integration.d/boot-test.sh" ||
  fail "boot-test.sh does not collect dmesg errors"

echo "ok - boot coredump and dmesg health checks filter only benign QEMU lines and fail closed"
