#!/bin/bash
#
# bin/omarchy-iso-test without a VM: its functions are taken out of the
# script and run against stubs for QEMU, QMP and OCR, so what the harness
# decides from what it sees can be checked here.

# shellcheck disable=SC2034 # the variables are read by the functions taken out of the harness

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
harness="$ROOT/bin/omarchy-iso-test"
bash -n "$harness"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# The harness is a script that starts a VM when it is run; take only the
# functions under test.
take() {
  local name
  for name; do
    eval "$(sed -n "/^$name() {\$/,/^}\$/p" "$harness")"
    declare -F "$name" >/dev/null || fail "the harness no longer has $name"
  done
}

# ------------------------------------------------- --no-network first boot
#
# With no NIC there is no SSH to wait for, so an offline install passes on
# what the screen shows. It must not pass on the Reboot Now press alone: the
# installed system has to come up to its own console login.

take install_phase wait_for_first_boot_login
GUEST_HOSTNAME="omarchy-test"
SSH_KEY="$work/id_ed25519"
BASE_DISK="$work/base.qcow2"
BASE_OVMF="$work/OVMF_VARS.fd"
OVMF_VARS_TEMPLATE="$work/OVMF_VARS.template"
RUN_DIR="$work"
ISO="$work/omarchy.iso"
BOOT_TIMEOUT=60
FREE_SPACE=false PROVISION=false NO_NETWORK=true
OEM=false
touch "$SSH_KEY" "$OVMF_VARS_TEMPLATE"

log() { :; }
qemu-img() { :; }
start_vm() { :; }
drive_configurator() { :; }
unlock_luks() { :; }
wait_for_install() { :; } # pressed Reboot Now and returned, as it does
bootstrap_ssh() { fail "bootstrap_ssh needs a network"; }
vm_running() { true; }
press() { :; }
sleep() { :; }
captured=()
capture_console() { captured+=("$1"); }
# The scripted screens in order, the last one forever. OCR runs in a
# pipeline's subshell, so where it is in the script is kept in a file.
screens() { printf '%s\n' "$@" >"$work/screens"; echo 1 >"$work/screen"; }
ocr_screen() {
  local n
  n=$(<"$work/screen")
  sed -n "${n}p" "$work/screens"
  (( n < $(wc -l <"$work/screens") )) && echo $((n + 1)) >"$work/screen"
  return 0
}

# The harness runs install_phase under set -e, outside any condition, so a
# failing step ends it there. Run it the same way: an `if` around it would
# switch set -e off inside and hide the failure.
offline_install() {
  set +e
  (set -e; install_phase; printf '%s\n' "${captured[@]}" >"$work/captured") 2>"$work/err"
  installed=$?
  set -e
}

screens "" "archiso login:"
offline_install
((installed != 0)) || fail "an offline install passed without the installed system reaching a login"

screens "Rebooting" "" "Arch Linux 6.17 (tty3)" "omarchy-test login:"
offline_install
((installed == 0)) || fail "an offline install that reached its login failed: $(cat "$work/err")"
grep -qx "success-first-boot-no-network" "$work/captured" ||
  fail "the offline install did not record its first boot"

echo "ok - an offline install passes only once the installed system reaches its login"

# ------------------------------------------------- --battery and --acpi-hid
#
# Both compile an SSDT with iasl, so the dependency setup has to bring it
# (Arch's acpica) when either is asked for, and a table that does not compile
# has to say why.

# The setup is the block of omarchy-pkg-add lines at the top level.
setup=$(sed -n '/^omarchy-pkg-add qemu-full/,/^$/p' "$harness")
[[ -n $setup ]] || fail "the harness no longer installs its dependencies with omarchy-pkg-add"
omarchy-pkg-add() { added+=("$@"); }
dependencies() { added=(); BATTERY=$1; shift; ACPI_HIDS=("$@"); eval "$setup"; }

dependencies true
[[ " ${added[*]} " == *" acpica "* ]] || fail "--battery does not install acpica: ${added[*]}"
dependencies false OVTI08F4
[[ " ${added[*]} " == *" acpica "* ]] || fail "--acpi-hid does not install acpica: ${added[*]}"
dependencies false
[[ " ${added[*]} " != *" acpica "* ]] || fail "acpica is installed with no fake ACPI device"

take start_vm
FAKE_PCI=() FAKE_PCI_PIDS=() SMBIOS=() CPU_ID="" ACPI_HIDS=() BATTERY=true
QMP_SOCK="$work/qmp.sock"
iasl() { echo "fake-acpi.dsl     3: Device (BAT0) { Name (_HID, EisaId (\"PNP0C0A\"))"; echo "Error    6126 -   syntax error ^" >&2; return 255; }
qemu-system-x86_64() { fail "QEMU started with an SSDT that did not compile"; }
set +e
(set -e; start_vm "$work/disk.qcow2" "$work/serial.log") 2>"$work/err"
started=$?
set -e
((started != 0)) || fail "start_vm went on after iasl failed"
grep -q "syntax error" "$work/err" || fail "the iasl error is hidden: $(cat "$work/err")"

echo "ok - fake ACPI devices bring iasl with them and show its errors"

# ------------------------------------------- --reuse-base and fake hardware
#
# The fake hardware changes what the install does (packages, kernel, boot
# configuration), so --reuse-base must not boot an image installed with other
# hardware, or none: each hardware setting gets its own base image, and the
# same setting finds its own again.

# The naming is the top-level block from BASE_NAME= to BASE_DIR=.
naming=$(sed -n '/^BASE_NAME="/,/^BASE_DIR=/p' "$harness")
[[ -n $naming ]] || fail "the harness no longer names its base image with BASE_NAME"
base_name() { # [VAR=value | VAR+=(value)]...
  ISO="$work/omarchy.iso" KEYBOARD_LABEL="English (US)" REPO_DIR="$work"
  PROVISION=false FREE_SPACE=false FREE_SPACE_GAP=false
  FAKE_PCI=() SMBIOS=() CPU_ID="" BATTERY=false ACPI_HIDS=() NO_NETWORK=false
  local setting
  for setting; do eval "$setting"; done
  eval "$naming"
  # shellcheck disable=SC2154 # set by the naming lines run through eval
  echo "$BASE_NAME"
}

# Every install is encrypted: its base image keeps the name encrypted ones had,
# so a saved unencrypted one is never reused for it.
[[ $(base_name) == omarchy-encrypted ]] || fail "the install's base image moved to $(base_name), so existing ones are not reused"
declare -A seen=([$(base_name)]="no fake hardware")
for setting in "FAKE_PCI+=(106b:1802:088000)" "FAKE_PCI+=(10de:2684:030000)" \
  "SMBIOS+=('manufacturer=Framework,,product=Laptop 16')" "CPU_ID=vendor=GenuineIntel,model=170" \
  "BATTERY=true" "ACPI_HIDS+=(OVTI08F4)" "NO_NETWORK=true" "FREE_SPACE=true" "FREE_SPACE=true; FREE_SPACE_GAP=true"; do
  name=$(base_name "$setting")
  [[ ! -v seen[$name] ]] || fail "$setting reuses the base image of ${seen[$name]} ($name)"
  seen[$name]=$setting
  [[ $(base_name "$setting") == "$name" ]] || fail "$setting does not find its own base image again"
done

echo "ok - each fake hardware setting installs and reuses its own base image"

# ------------------------------------------- --keep-running and --fake-pci
#
# A fake PCI device lives in its own vfio-user server process, which the VM
# reads the device from. --keep-running leaves the VM up after the suite, so
# its devices must stay up with it; without it, the VM stops first and its
# servers after it.

take cleanup
HTTP_PID="" RUN_DIR="$work"
open_screenshots() { :; }
stop_vm() {
  local pid
  for pid in "${FAKE_PCI_PIDS[@]}"; do
    kill -0 "$pid" 2>/dev/null || echo "a fake device server stopped before its VM" >>"$work/order"
  done
  rm -f "$work/vm"
}
exit_with() { # KEEP_RUNNING: start two fake device servers and a VM, then exit as the harness does
  KEEP_RUNNING=$1 FAKE_PCI_PIDS=()
  command sleep 60 & FAKE_PCI_PIDS+=($!)
  command sleep 60 & FAKE_PCI_PIDS+=($!)
  touch "$work/vm"
  : >"$work/order"
  cleanup || true
}
alive() { local pid n=0; for pid in "${FAKE_PCI_PIDS[@]}"; do ! kill -0 "$pid" 2>/dev/null || n=$((n + 1)); done; echo "$n"; }

exit_with true
kept=$(alive)
kill "${FAKE_PCI_PIDS[@]}" 2>/dev/null || true
[[ -f $work/vm ]] || fail "--keep-running stopped the VM"
((kept == 2)) || fail "--keep-running left the VM up but stopped $((2 - kept)) of its 2 fake device servers"

exit_with false
for pid in "${FAKE_PCI_PIDS[@]}"; do wait "$pid" 2>/dev/null || true; done
[[ ! -f $work/vm ]] || fail "the VM was left running without --keep-running"
[[ ! -s $work/order ]] || fail "$(head -1 "$work/order")"
(($(alive) == 0)) || fail "the fake device servers were left running after the VM stopped"

echo "ok - fake PCI devices stay up as long as their VM, and stop after it"

# ------------------------------------------------------------------- --oem
#
# An OEM ISO installs without a question, so the harness must not answer one:
# a key sent here could land in the first-boot setup that follows.

(
  take drive_configurator
  OEM=true
  press() { fail "the harness pressed $1 during an OEM install"; }
  type_text() { fail "the harness typed during an OEM install"; }
  wait_for_screen() { fail "the harness waited for an installer screen during an OEM install"; }
  drive_configurator
)

# An OEM install is always full-disk, so asking for the free-space fixture
# with it is refused before a disk is made or a package installed.
touch "$work/omarchy-oem.iso"
mkdir -p "$work/refuse"
printf '#!/bin/bash\necho reached >"%s/refuse/setup"\nexit 1\n' "$work" >"$work/refuse/omarchy-pkg-add"
chmod +x "$work/refuse/omarchy-pkg-add"
! PATH="$work/refuse:$PATH" bash "$harness" "$work/omarchy-oem.iso" --oem --free-space 2>"$work/err" ||
  fail "--oem --free-space was accepted"
grep -q -- "--oem installs over the whole disk" "$work/err" || fail "--oem --free-space was refused without saying why: $(cat "$work/err")"
[[ ! -e $work/refuse/setup ]] || fail "--oem --free-space got as far as installing dependencies"

! PATH="$work/refuse:$PATH" bash "$harness" "$work/omarchy-oem.iso" --gap 2>"$work/err" ||
  fail "--gap without --free-space was accepted"
grep -q -- "--gap builds a free-space fixture" "$work/err" || fail "--gap without --free-space was refused without saying why: $(cat "$work/err")"
[[ ! -e $work/refuse/setup ]] || fail "--gap without --free-space got as far as installing dependencies"

echo "ok - an OEM install is sent no keys, and is not asked for a free-space install"

# ------------------------------------------------------- first-boot setup
#
# First-boot setup asks the account questions in the installer's order on a
# runtime that has the language step and in its older order on one that does
# not. The driver answers whichever prompt is on screen, each once.

(
  take drive_provision_owner drive_oem_agreement wait_for_screen wait_for_screen_any
  KEYBOARD_LABEL="English (US)" GUEST_USER=owner GUEST_PASSWORD=secret
  OEM_EULA=false
  press() {
    [[ $(sed -n "$(($(<"$work/screen") - 1))p" "$work/screens") != "Let's set your timezone..." ]] ||
      fail "the harness answered the timezone heading, before the picker was up"
    echo "press $1" >>"$work/actions"
  }
  type_text() { echo "type $1" >>"$work/actions"; }
  capture_console() { [[ $1 != *finalizing-* ]] || echo "$1" >>"$work/captured-progress"; }
  # As offline_install above: an `||` around the driver would switch set -e
  # off inside it and hide a step that failed.
  drive() {
    : >"$work/actions"
    : >"$work/captured-progress"
    screens "$@"
    set +e
    (set -e; drive_provision_owner) 2>"$work/err"
    driven=$?
    set -e
  }
  driven_ok() { ((driven == 0)) || fail "first-boot setup was not driven: $(cat "$work/err")"; }

  zones="Timezone > Filter... America/Chicago Africa/Abidjan" # one line: a scripted screen is a line
  drive "Linux by DHH" "Language" "Select keyboard layout" "$zones" "Username>" "Username>" "Password>" \
    "Confirm>" "Does this look right?" "477" "" "" "48>" "desktop" "" "login:" "never read"
  driven_ok
  # OCR reads the percent sign as anything, and from a screen caught mid-redraw
  # nothing at all: the progress screen lasts until two readable screens in a
  # row are not it.
  [[ -s $work/captured-progress && $(<"$work/screen") == 17 ]] || fail "the setup progress screen was not followed to its end"
  expected="press ret,press ret,press down,press ret,press ret,type owner,press ret,type secret,press ret,type secret,press ret,press ret,"
  [[ $(tr '\n' ',' <"$work/actions") == "$expected" ]] ||
    fail "the installer's order was answered as: $(tr '\n' ' ' <"$work/actions")"

  # The older runtime names the step in a heading while it fetches its guess;
  # a Return then is lost, so only the picker itself is answered.
  drive "Linux by DHH" "Select keyboard layout" "Username>" "Password>" "Confirm>" \
    "Let's set your timezone..." "$zones" "Does this look right?" "desktop" "desktop"
  driven_ok
  expected="press ret,press down,press ret,type owner,press ret,type secret,press ret,type secret,press ret,press ret,press ret,"
  [[ $(tr '\n' ',' <"$work/actions") == "$expected" ]] ||
    fail "the older order was answered as: $(tr '\n' ' ' <"$work/actions")"

  # An OEM's agreement is the form's last question: the driver reads on, comes
  # back from Ctrl+C's reboot offer and from declining, and only then accepts.
  OEM_EULA=true
  agreement="Do you accept this agreement?"
  drive "Linux by DHH" "Language" "Select keyboard layout" "$zones" "Username>" "Password>" \
    "Confirm>" "Does this look right?" "$agreement" "Reboot this machine?" "$agreement" \
    "Shut doun this machine? Yes, shut doun No, back to the agreement" "$agreement" "50%" "desktop" "desktop"
  driven_ok
  expected="press ret,press ret,press down,press ret,press ret,type owner,press ret,type secret,press ret,type secret,press ret,press ret,"
  expected+="press pgdn,press ctrl-c,press right,press ret,press tab,press ret,press ret,press end,press ret,"
  [[ $(tr '\n' ',' <"$work/actions") == "$expected" ]] ||
    fail "the OEM's agreement was answered as: $(tr '\n' ' ' <"$work/actions")"

  # An ISO whose agreement never comes up was not built with the config named.
  drive "Linux by DHH" "Select keyboard layout" "Does this look right?" "50%"
  ((driven != 0)) && grep -q "waiting for screen: accept this agreement" "$work/err" ||
    fail "a first boot without the expected agreement passed: $(cat "$work/err")"
  OEM_EULA=false

  # A form that stops on a screen the driver cannot answer fails the run.
  drive "Linux by DHH" "Select keyboard layout" "Passwords didn't match!"
  ((driven != 0)) || fail "a first-boot form that stalled passed"

  # Setup that never leaves its progress screen, or leaves the screen black,
  # fails the run instead of waiting forever or passing unseen.
  for stuck in "50%" ""; do
    drive "Linux by DHH" "Select keyboard layout" "Does this look right?" "$stuck"
    ((driven != 0)) && grep -q "Timed out waiting for first-boot setup to finish" "$work/err" ||
      fail "first-boot setup stuck on '${stuck:-a blank screen}' did not time out: $(cat "$work/err")"
  done
)

echo "ok - first-boot setup is answered in whichever order it asks"

# ------------------------------------------------------------ --oem-config
#
# The installed machine is held to the bundle the config lays out, and the
# record of acceptance to this OEM, this agreement's text and this owner: a
# machine that asked for other terms, or recorded them, does not pass.

(
  take verify_oem_setup
  GUEST_USER=owner OEM_EULA=true RUN_DIR="$work/oem-run" OEM_BUNDLE="$work/oem-run/oem-bundle"
  guest="$work/oem-guest"
  mkdir -p "$RUN_DIR" "$guest/etc/omarchy" "$guest/var/lib/omarchy/oem"
  python3 "$ROOT/builder/oem-bundle.py" "$OEM_BUNDLE" "--config=$ROOT/test/unit/fixtures/oem/oem.json"
  log() { :; }
  # The guest's files are the ones under $guest.
  ssh_guest() {
    local command=${1//\/etc\/omarchy/$guest/etc/omarchy}
    bash -c "${command//\/var\/lib\/omarchy/$guest/var/lib/omarchy}"
  }
  accepted() {
    printf '{"oem": "%s", "sha256": "%s", "accepted_by": "%s"}\n' "$@" >"$guest/var/lib/omarchy/oem/eula-accepted.json"
  }
  verified() { (set -e; verify_oem_setup) 2>"$work/err"; }
  terms=$(sha256sum <"$OEM_BUNDLE/eula.txt" | cut -d' ' -f1)

  cp -R "$OEM_BUNDLE" "$guest/etc/omarchy/oem"
  accepted "Acme Computers" "$terms" owner
  verified || fail "a machine carrying the bundle and its accepted agreement was refused: $(cat "$work/err")"

  accepted "Acme Computers" "$(printf other | sha256sum | cut -d' ' -f1)" owner
  ! verified || fail "a record of other terms passed"
  accepted "Another OEM" "$terms" owner
  ! verified || fail "a record naming another OEM passed"
  accepted "Acme Computers" "$terms" someone-else
  ! verified || fail "a record of another account passed"
  rm "$guest/var/lib/omarchy/oem/eula-accepted.json"
  ! verified || fail "a machine with no record of acceptance passed"

  accepted "Acme Computers" "$terms" owner
  echo "older terms" >"$guest/etc/omarchy/oem/eula.txt"
  ! verified || fail "a machine carrying another agreement passed"
)

echo "ok - an OEM install is held to its config's bundle and to a record of its own agreement"

# The free-space fixture has existing partitions. Drive the real wizard
# function against the product's actual ordering, refusing an erase choice.
(
  take drive_configurator
  source "$ROOT/configs/airootfs/usr/share/omarchy-iso/disk-partitioning.sh"
  mapfile -t modes < <(install_mode_choices true false)
  FREE_SPACE=true PROVISION=false
  KEYBOARD_LABEL="English (US)" GUEST_USER=omarchy GUEST_PASSWORD=omarchy
  picking=false selected=0 choice="" on_encryption=false encryption_answered=false
  type_text() { :; }
  capture_console() { :; }
  wait_for_screen_any() {
    case $1 in
      "Encrypt the disk") SCREEN_MATCHED=$1 on_encryption=true ;;
      *) SCREEN_MATCHED="Language" ;;
    esac
  }
  wait_for_screen() {
    $on_encryption && fail "the driver went on without answering the disk encryption step"
    case $1 in
      "installation mode") picking=true ;;
      "of free space")
        [[ $choice == free_space ]] || fail "free-space harness selected $choice"
        ;;
    esac
  }
  press() {
    if $on_encryption; then
      [[ $1 == ret ]] || fail "the disk encryption step was answered with $1, not Return for the encrypted default"
      on_encryption=false encryption_answered=true
      return 0
    fi
    $picking || return 0
    case $1 in
      home) selected=0 ;;
      down) selected=$((selected+1)) ;;
      ret) choice=${modes[$selected]}; picking=false ;;
    esac
  }
  drive_configurator
  $encryption_answered || fail "the driver never answered the disk encryption step"
)
echo "ok - the free-space wizard harness preserves the fixture's existing partitions"

# wait_for_install retries Enter past ttfx celebration and transient OCR drops,
# and fails promptly if the reboot prompt stays stuck or the VM exits.
(
  take wait_for_install
  INSTALL_TIMEOUT=60 PROVISION=false
  presses=0
  press() { [[ $1 == ret ]] && ((presses += 1)); }
  # 1) Celebration title, transient blank OCR miss, button renders, then two cleared frames.
  screens "Installed Omarchy in 12.5s" "" "Reboot Now" "" ""
  wait_for_install || fail "wait_for_install did not confirm reboot after celebration"
  ((presses == 2)) || fail "expected 2 Enter presses (celebration + button), got $presses"

  # 2) Stuck reboot prompt fails closed with screenshot.
  presses=0 captured=()
  screens "Installed Omarchy in 12.5s" "Reboot Now"
  if wait_for_install 2>"$work/reboot-err"; then
    fail "wait_for_install succeeded even though Reboot Now never cleared"
  fi
  grep -q "Timed out waiting for the reboot prompt to clear" "$work/reboot-err"     || fail "unexpected stuck-reboot message: $(cat "$work/reboot-err")"
  [[ " ${captured[*]} " == *" failure-installer-reboot-stuck "* ]]     || fail "missing failure-installer-reboot-stuck capture: ${captured[*]}"

  # 3) VM exit after a cleared frame still reports exit instead of counting a stale frame.
  polls=0
  alive=1
  sleep() { ((polls += 1)); ((polls == 2)) && alive=0 || true; }
  vm_running() { ((alive)); }
  screens "Installed Omarchy in 12.5s" "" ""
  if wait_for_install 2>"$work/exit-err"; then
    fail "wait_for_install succeeded after VM exited"
  fi
  grep -q "VM exited while confirming the reboot prompt" "$work/exit-err"     || fail "unexpected VM-exit message: $(cat "$work/exit-err")"

  # 4) Failed OCR reads never count toward cleared frames (state in a file because
  # ocr_screen runs inside a command substitution subshell).
  vm_running() { true; }
  sleep() { :; }
  presses=0 captured=()
  rm -f "$work/ocr-called"
  ocr_screen() {
    if [[ ! -e $work/ocr-called ]]; then
      touch "$work/ocr-called"
      echo "Installed Omarchy in 12.5s"
      return 0
    fi
    [[ ${OCR_STRICT:-0} != 1 ]]
  }
  if wait_for_install 2>"$work/ocr-err"; then
    fail "wait_for_install counted failed OCR reads as a cleared reboot screen"
  fi
  ((presses == 1)) || fail "expected only the initial Enter across failed OCR reads, got $presses"
  grep -q "Timed out waiting for the reboot prompt to clear" "$work/ocr-err" \
    || fail "unexpected OCR-failure message: $(cat "$work/ocr-err")"

)
echo "ok - wait_for_install retries Enter until the reboot screen clears"

# ------------------------------------------------------- --gap fixture & checks
#
# --gap builds a sparse 96 GiB GPT image with slots 1, 2, 4 (slot 3 deleted),
# formatting slot 4 as WINDOWS_MORE; verify_preserved_partitions refuses lost
# slot-4 data or contiguous/wrong partition numbers.

(
  take create_free_space_disk
  RUN_DIR="$work/gap-disk"
  mkdir -p "$RUN_DIR"
  FREE_SPACE_GAP=true
  # Keep the sparse raw image instead of converting to qcow2 so parted can
  # inspect the real GPT partition table directly without root or qemu-nbd.
  mkfs.fat() { :; }
  mmd() { :; }
  mcopy() { :; }
  dd() { :; }
  mkfs.ext4() { echo "mkfs.ext4 $*" >>"$RUN_DIR/mkfs.log"; }
  qemu-img() { mv "$6" "$7"; }
  create_free_space_disk "$RUN_DIR/gap.raw"
  nums=$(parted -ms "$RUN_DIR/gap.raw" unit B print | tail -n +3 | cut -d: -f1 | sort -n | tr '\n' ' ')
  [[ $nums == "1 2 4 " ]] || fail "--gap created partition numbers '$nums', expected '1 2 4 '"
  grep -q -- '-L WINDOWS_DATA ' "$RUN_DIR/mkfs.log" || fail "--gap did not format WINDOWS_DATA"
  grep -q -- '-L WINDOWS_MORE ' "$RUN_DIR/mkfs.log" || fail "--gap did not format slot-4 WINDOWS_MORE"
)
echo "ok - --gap creates a 1, 2, 4 GPT fixture with WINDOWS_MORE in slot 4"

(
  take verify_preserved_partitions
  RUN_DIR="$work/gap-verify"
  mkdir -p "$RUN_DIR"
  FREE_SPACE_GAP=true GUEST_PASSWORD=omarchy
  log() { :; }
  capture_console() { echo "$1" >>"$RUN_DIR/shots"; }
  ssh_guest() {
    case "$*" in
      *lsblk*-o\ NAME*) echo "vda" ;;
      *WINDOWS_DATA*) return 0 ;;
      *WINDOWS_MORE*) return "${MORE_RC:-0}" ;;
      *PKNAME*) printf '%s\n' "nums=${GAP_NUMS:-1 2 3 4 5 }" "boot=${GAP_BOOT:-/dev/vda3}" "luks=${GAP_LUKS:-/dev/vda5}" ;;
    esac
  }
  (set -e; verify_preserved_partitions) 2>"$work/err" || fail "valid gap layout failed: $(cat "$work/err")"
  if MORE_RC=1 verify_preserved_partitions 2>"$work/err"; then
    fail "missing WINDOWS_MORE passed"
  fi
  grep -q "Slot-4 WINDOWS_MORE partition was not preserved" "$work/err" \
    || fail "missing WINDOWS_MORE gave wrong error: $(cat "$work/err")"
  if GAP_BOOT=/dev/vda5 GAP_LUKS=/dev/vda6 GAP_NUMS="1 2 4 5 6 " verify_preserved_partitions 2>"$work/err"; then
    fail "wrong gap numbering (5/6) passed"
  fi
  grep -q "did not create partitions 3 (/boot) and 5 (LUKS)" "$work/err" \
    || fail "wrong gap numbering gave wrong error: $(cat "$work/err")"
  if GAP_BOOT=/dev/vda5 GAP_LUKS=/dev/vda3 GAP_NUMS="1 2 3 4 5 " verify_preserved_partitions 2>"$work/err"; then
    fail "swapped gap partition roles (boot=5, luks=3) passed"
  fi
  grep -q "did not create partitions 3 (/boot) and 5 (LUKS)" "$work/err" \
    || fail "swapped gap roles gave wrong error: $(cat "$work/err")"
)
echo "ok - verify_preserved_partitions checks slot-4 survival and 3/5 gap numbering"

# ------------------------------------------------------- verify_fake_pci
#
# --fake-pci must verify the injected vendor:device:class appears in sysfs and,
# for supported NVIDIA display devices (>= 0x1340), execute the guest check so
# broken hybrid detection (omarchy-hw-nvidia-display returning 0) fails closed.

(
  take verify_fake_pci
  RUN_DIR="$work/fakepci-verify"
  guest_bin="$work/fakepci-bin"
  guest_etc="$work/fakepci-etc"
  mkdir -p "$RUN_DIR" "$guest_bin" "$guest_etc/modprobe.d" "$guest_etc/mkinitcpio.conf.d"
  echo "options nvidia_drm modeset=1" >"$guest_etc/modprobe.d/nvidia.conf"
  echo "MODULES+=(nvidia nvidia_modeset nvidia_uvm nvidia_drm)" >"$guest_etc/mkinitcpio.conf.d/nvidia.conf"
  printf '#!/bin/sh\nexit 0\n' >"$guest_bin/omarchy-hw-nvidia"
  printf '#!/bin/sh\nexit 0\n' >"$guest_bin/omarchy-hw-nvidia-gsp"
  printf '#!/bin/sh\nexit 0\n' >"$guest_bin/omarchy-hw-nvidia-without-gsp"
  printf '#!/bin/sh\nexit "${DISPLAY_RC:-1}"\n' >"$guest_bin/omarchy-hw-nvidia-display"
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>"%s/pacman.args"\nfor pkg in "$@"; do\n  case " ${PACMAN_MISSING:-} " in *" $pkg "*) exit 1 ;; esac\ndone\nexit "${PACMAN_RC:-0}"\n' "$RUN_DIR" >"$guest_bin/pacman"
  printf '#!/bin/sh\nexit 0\n' >"$guest_bin/modinfo"
  chmod +x "$guest_bin"/*
  log() { :; }
  capture_console() { :; }
  ssh_guest() {
    case "$*" in
      */sys/bus/pci/devices/*)
        [[ ${SYSFS_RC:-0} == 0 ]] || return 1
        grep -qE '0x10de.*0x(2684|1b80|1004).*0x0?38000' <<<"$*" || return 1
        ;;
      *omarchy-hw-nvidia*)
        local cmd=${1//\/usr\/share\/omarchy\/bin/$guest_bin}
        cmd=${cmd//\/etc\/modprobe.d/$guest_etc/modprobe.d}
        cmd=${cmd//\/etc\/mkinitcpio.conf.d/$guest_etc/mkinitcpio.conf.d}
        PATH="$guest_bin:$PATH" bash -c "$cmd"
        ;;
    esac
  }

  # Hybrid RTX 4090 (GSP >= 0x1e00, also exercises unpadded hex class 38000).
  FAKE_PCI=("10de:2684:38000")
  (set -e; verify_fake_pci) 2>"$work/err" || fail "valid hybrid NVIDIA fake-pci check failed: $(cat "$work/err")"
  grep -q 'linux-omarchy-nvidia-open' "$RUN_DIR/pacman.args" || fail "GSP card did not require linux-omarchy-nvidia-open"

  # Broken hybrid display detection (0 = non-hybrid, 2 = syntax error) MUST fail.
  for bad_rc in 0 2; do
    if DISPLAY_RC=$bad_rc verify_fake_pci 2>"$work/err"; then
      fail "broken hybrid detection (omarchy-hw-nvidia-display returning $bad_rc) passed"
    fi
    grep -q "Hybrid NVIDIA setup (open) failed verification" "$work/err" \
      || fail "broken hybrid detection ($bad_rc) gave wrong error: $(cat "$work/err")"
  done

  # Missing sysfs device fails with exact error.
  if SYSFS_RC=1 verify_fake_pci 2>"$work/err"; then
    fail "missing sysfs fake PCI device passed"
  fi
  grep -q "did not appear in /sys/bus/pci/devices" "$work/err" \
    || fail "missing sysfs device gave wrong error: $(cat "$work/err")"

  # Pre-Maxwell Kepler (< 0x1340) installs no driver; verify_fake_pci checks sysfs only.
  rm -f "$RUN_DIR/pacman.args"
  FAKE_PCI=("10de:1004:038000")
  (set -e; verify_fake_pci) 2>"$work/err" || fail "Kepler (< 0x1340) failed: $(cat "$work/err")"
  [[ ! -e $RUN_DIR/pacman.args ]] || fail "Kepler (< 0x1340) wrongly asserted NVIDIA driver packages"

  # Mixed GSP + Maxwell selects only the open stack (matching nvidia.sh precedence).
  rm -f "$RUN_DIR/pacman.args"
  FAKE_PCI=("10de:1b80:038000" "10de:2684:038000")
  (set -e; verify_fake_pci) 2>"$work/err" || fail "mixed NVIDIA GPUs failed: $(cat "$work/err")"
  grep -q 'linux-omarchy-nvidia-open' "$RUN_DIR/pacman.args" || fail "mixed GPUs did not prefer open stack"

  # Pre-GSP Maxwell/Pascal (0x1340..0x1dff) accepts either linux-omarchy-nvidia-580xx
  # or nvidia-580xx-dkms (stock linux kernel), and fails if both are absent.
  rm -f "$RUN_DIR/pacman.args"
  FAKE_PCI=("10de:1b80:038000")
  (set -e; PACMAN_MISSING="linux-omarchy-nvidia-580xx" verify_fake_pci) 2>"$work/err" \
    || fail "580xx DKMS install on stock linux kernel failed: $(cat "$work/err")"
  grep -q 'nvidia-580xx-dkms' "$RUN_DIR/pacman.args" || fail "580xx verifier did not accept nvidia-580xx-dkms"
  for missing in nvidia-580xx-utils nvidia-container-toolkit "linux-omarchy-nvidia-580xx nvidia-580xx-dkms"; do
    if PACMAN_MISSING="$missing" verify_fake_pci 2>"$work/err"; then
      fail "580xx install missing $missing passed"
    fi
    grep -q "Hybrid NVIDIA setup (580xx) failed verification" "$work/err" \
      || fail "missing $missing gave wrong error: $(cat "$work/err")"
  done
  echo "MODULES+=(nouveau)" >"$guest_etc/mkinitcpio.conf.d/nvidia.conf"
  if verify_fake_pci 2>"$work/err"; then
    fail "non-NVIDIA early boot modules passed"
  fi
  grep -q "Hybrid NVIDIA setup (580xx) failed verification" "$work/err" \
    || fail "wrong early boot modules gave wrong error: $(cat "$work/err")"
)
echo "ok - verify_fake_pci checks sysfs presence, NVIDIA precedence, and fail-closed hybrid detection"
