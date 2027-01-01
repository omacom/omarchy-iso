#!/bin/bash
#
# Just try, picked on the installer's welcome, and the soft reboot into Try
# Omarchy behind it.
#
# The boot menus read keys through the firmware, which drives only keyboards
# that speak the USB boot protocol. A wired Apple Magic Keyboard does not: on
# an MSI Z690 no key reached GRUB, and its countdown booted the default entry.
# So the menus boot Install at once, and the welcome offers Just try under
# Start Install, where Linux drives every keyboard. Return installs, as
# before. Try never falls through to an install, and it starts without kexec,
# which the signed kernel lacks.

# The screens start_try draws are stubbed as functions the eval'd start_try
# calls, the stub commands are written with their variables unexpanded, for
# them to expand when they run, and the stubs go first on a PATH each run sets
# for itself.
# shellcheck disable=SC2329,SC2016,SC2030,SC2031

set -uo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
CONFIGURATOR="$ROOT/configs/airootfs/root/configurator"
TRY="$ROOT/configs/airootfs/usr/local/bin/omarchy-try"

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok - $*"; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"

# --- Just try, from the welcome ---------------------------------------------------

# The choice itself, on the welcome, is test/unit/test_greeter_choice.py.
start_try_source=$(awk '/^start_try\(\) \{/,/^\}/' "$CONFIGURATOR")
[[ -n $start_try_source ]] || fail "the configurator has no start_try"

# omarchy-try succeeds or fails as $WORK/try-status says.
cat >"$work/bin/omarchy-try" <<'EOF'
#!/bin/bash
echo run >>"$WORK/try-calls"
echo "the root image is not mounted at /run/omarchy-root/image" >&2
exit "$(<"$WORK/try-status")"
EOF
chmod +x "$work/bin/omarchy-try"
# gum is only the Back button of a Try that could not start.
printf '#!/bin/bash\necho "gum $1" >>"$WORK/screens"\n' >"$work/bin/gum"
chmod +x "$work/bin/gum"

try_console_source=$(awk '/^try_console\(\) \{/,/^\}/' "$CONFIGURATOR")
[[ -n $try_console_source ]] || fail "the configurator has no try_console"
printf '#!/bin/bash\necho "chvt $*" >>"$WORK/screens"\n' >"$work/bin/chvt"
chmod +x "$work/bin/chvt"
# The installer runs on tty3 here, as when started by hand there.
printf '#!/bin/bash\necho 3\n' >"$work/bin/fgconsole"
chmod +x "$work/bin/fgconsole"

# start_try as the configurator defines it, with the screens it draws
# stubbed. A soft reboot that is under way leaves start_try waiting until
# systemd stops it: timeout stands in for that and ends the run with 124.
run_start_try() {
  : >"$work/try-calls"
  : >"$work/screens"
  (
    export WORK=$work PATH="$work/bin:$PATH"
    t() { printf '%s' "$1"; }
    say() { echo "say $*" >>"$WORK/screens"; }
    step() { echo "step $1" >>"$WORK/screens"; }
    try_console() {
      [[ -e $WORK/no-console ]] && return 1
      echo "console" >>"$WORK/screens"; TRY_BACK_VT=3; chvt 7
    }
    eval "$start_try_source"
    start_try
  ) </dev/null >/dev/null 2>&1 &
  local pid=$! waited=0
  while kill -0 "$pid" 2>/dev/null && ((waited < 30)); do
    command sleep 0.1
    ((++waited))
  done
  if kill -0 "$pid" 2>/dev/null; then
    pkill -P "$pid" 2>/dev/null
    kill "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    return 124
  fi
  wait "$pid"
}

echo 0 >"$work/try-status"
run_start_try
status=$?
((status == 124)) || fail "start_try returned $status after Try started, so the install would run"
[[ $(wc -l <"$work/try-calls") == 1 ]] || fail "omarchy-try ran $(wc -l <"$work/try-calls") times"
[[ $(paste -sd'|' "$work/screens") == "console|chvt 7" ]] ||
  fail "the starting screen did not go straight to its own console before Try: $(paste -sd'|' "$work/screens")"
pass "Just try starts Try from a console of its own and never returns to the install"

# The installer's own starting screen, its logo at the top, showed for a
# moment before the switch to the centred one: it is drawn only when that
# console cannot be had.
touch "$work/no-console"
run_start_try
status=$?
rm "$work/no-console"
((status == 124)) || fail "start_try returned $status after Try started without its console"
[[ $(paste -sd'|' "$work/screens") == "step start.starting" ]] ||
  fail "without its console, Try did not say it was starting on the installer's: $(paste -sd'|' "$work/screens")"
pass "the installer's starting screen is drawn only when the starting console cannot be"

# Nothing it waits with is a program: one loading from the stick when the soft
# reboot's SIGTERM comes held the installer's session up 5 s and failed it.
waiting=$(sed -n '/omarchy-try 2>&1/,/^  fi$/p' <<<"$start_try_source")
grep -Eq "(^|[^a-z_])(sleep|tail|cat)( |$)" <<<"$waiting" && fail "start_try waits for the soft reboot with a program: $waiting"
pass "start_try waits for the soft reboot in bash alone"

echo 1 >"$work/try-status"
run_start_try
status=$?
((status == 0)) || fail "a Try that could not start returned $status"
grep -qx "step start.failed" "$work/screens" || fail "a Try that could not start said nothing"
[[ $(grep -n "chvt" "$work/screens" | tail -1) == *"chvt 3" ]] || fail "a Try that could not start did not go back to the installer's console: $(paste -sd'|' "$work/screens")"
grep -q "say the root image is not mounted" "$work/screens" || fail "a Try that could not start did not say why"
pass "a Try that cannot start says why and returns"

# The starting screen as it is drawn on its console: Tokyo Night's colours,
# the logo centered, the message under it, then the switch to that console.
# The console's grid changes as the screen switches to it (fbcon takes it over
# then): the screen is drawn again for the new one.
console="$work/tty7"
: >"$console"
: >"$work/screens"
(
  export WORK=$work PATH="$work/bin:$PATH"
  # shellcheck disable=SC2034 # used by the try_console under test
  LOGO_PATH="$work/logo.txt" LOGO_WIDTH=4 TRY_VT=7 TRY_CONSOLE=$console TRY_SCREEN="$work/run/console"
  printf 'AAAA\nBBBB\n' >"$LOGO_PATH"
  t() { printf '%s' "Starting"; }
  display_width() { printf '%s' "${#1}"; }
  i18n_console_font() { :; }
  i18n_needs_kmscon() { return 1; }
  stty() {
    local n
    n=$(($(cat "$WORK/stty-calls" 2>/dev/null || echo 0) + 1))
    echo "$n" >"$WORK/stty-calls"
    if ((n == 1)); then echo "24 80"; else echo "50 160"; fi
  }
  sleep() { :; }
  eval "$try_console_source"
  try_console && echo "back $TRY_BACK_VT" >>"$WORK/screens"
) || fail "try_console failed"
grep -q $'\e]P01a1b26' "$console" || fail "the starting console is not on Tokyo Night's background"
grep -q $'\e\[24;79H\e\[32mAAAA' "$console" || fail "the logo is not centered in green on the console's grid after the switch: $(od -c "$console" | head -5)"
grep -q $'\e\[27;77H\e\[0mStarting' "$console" || fail "the message is not centered under the logo"
[[ $(paste -sd'|' "$work/screens") == "chvt 7|back 3" ]] || fail "the screen did not switch to the starting console once, from the installer's: $(paste -sd'|' "$work/screens")"
cmp -s "$console" "$work/run/console" || fail "the starting screen kept in /run is not the one drawn"
pass "the starting screen is drawn on a console of its own, kept in /run, and the screen switches to it"

# A draw that fails after the switch still leaves the screen on that console:
# a Try that cannot start must switch back to tty1.
console="$work/tty7-ro"
: >"$console"
rm -f "$work/stty-calls"
(
  export WORK=$work PATH="$work/bin:$PATH"
  # shellcheck disable=SC2034 # used by the try_console under test
  LOGO_PATH="$work/logo.txt" LOGO_WIDTH=4 TRY_VT=7 TRY_CONSOLE=$console TRY_SCREEN="$work/run-ro/console"
  t() { printf '%s' "Starting"; }
  display_width() { printf '%s' "${#1}"; }
  i18n_console_font() { :; }
  i18n_needs_kmscon() { return 1; }
  stty() {
    local n
    n=$(($(cat "$WORK/stty-calls" 2>/dev/null || echo 0) + 1))
    echo "$n" >"$WORK/stty-calls"
    if ((n == 1)); then echo "24 80"; else chmod 444 "$TRY_CONSOLE"; echo "50 160"; fi
  }
  sleep() { :; }
  eval "$try_console_source"
  try_console
) 2>/dev/null || fail "try_console said the screen did not switch after it had"
pass "a draw that fails after the switch still counts as on the starting console"

# The starting console is a plain Linux VT with Terminus, not kmscon, so a
# kmscon-only language (such as the cn preset) must fall back to English there
# while keeping its loaded catalog in the caller for kmscon screens.
console="$work/tty7-cjk"
: >"$console"
(
  export WORK=$work PATH="$work/bin:$PATH" OMARCHY_KMSCON=1
  # shellcheck disable=SC2034 # used by the try_console under test
  LOGO_PATH="$work/logo.txt" LOGO_WIDTH=4 TRY_VT=7 TRY_CONSOLE=$console TRY_SCREEN="$work/run-cjk/console" language=zh-CN
  # shellcheck source=../../configs/airootfs/usr/share/omarchy-iso/i18n.sh
  source "$ROOT/configs/airootfs/usr/share/omarchy-iso/i18n.sh"
  i18n_load zh-CN
  i18n_console_font() { :; }
  stty() { echo "24 80"; }
  sleep() { :; }
  eval "$try_console_source"
  try_console
  [[ $(t start.failed) == "无法启动 Omarchy 试用。未安装任何内容。" ]] || exit 9
) || fail "try_console broke the caller catalog for a CJK language"
grep -q "Starting Omarchy from this drive\.\.\." "$console" || fail "try_console drew non-ASCII CJK text onto the plain Linux VT: $(cat "$console")"
pass "the starting console stays English for kmscon-only languages without resetting the caller catalog"

# The welcome comes back after a Try that could not start, and only Install
# carries on to the language. OEM media skip the welcome, and a cidata drive
# or a kmscon relaunch never reach this block.
# shellcheck disable=SC2016 # the configurator's text, not this shell's
grep -Pzq '(?s)if \[\[ -z \$resume_stage \]\]; then.*?if ! \$oem_install; then\n    greeter\n    while \[\[ \$greeter_choice == "try" \]\]; do\n      start_try\n      greeter\n    done\n    language_form\n  fi' "$CONFIGURATOR" ||
  fail "the configurator does not go from the welcome to Just try, or on to the language"
grep -q "start_form\|start\.header" "$CONFIGURATOR" && fail "the separate Install or Just try question is still there"
pass "the welcome leads to Just try or the install, and asks nothing else first"

# --- the soft reboot -----------------------------------------------------------

# A medium, an image mount and the commands omarchy-try runs, all recorded.
setup_try() {
  rm -rf "$work/t"
  mkdir -p "$work/t/medium" "$work/t/image/usr/lib/modules/7.2.15" "$work/t/pci" \
    "$work/t/live-modules/7.2.15-t2" "$work/t/omarchy/bin" "$work/t/bin"
  touch "$work/t/medium/omarchy-try.sfs" "$work/t/medium/omarchy-try-nvidia-open.sfs" \
    "$work/t/medium/omarchy-try-t2.sfs"
  : >"$work/t/calls"
  for command in mount umount systemctl; do
    printf '#!/bin/bash\necho "%s $*" >>"$WORK/t/calls"\n[[ " $* " == *" ${FAIL_ON:-none} "* ]] && exit 1\nexit 0\n' "$command" >"$work/t/bin/$command"
  done
  # The image is mounted; /run/nextroot is not.
  printf '#!/bin/bash\n[[ ${@: -1} == "$WORK/t/image" ]]\n' >"$work/t/bin/mountpoint"
  printf '#!/bin/bash\ncase $1 in -r) echo "${KVER:-7.2.15}" ;; -m) echo x86_64 ;; esac\n' >"$work/t/bin/uname"
  printf '#!/bin/bash\nexit "${GSP:-1}"\n' >"$work/t/omarchy/bin/omarchy-hw-nvidia-gsp"
  chmod +x "$work/t/bin/"* "$work/t/omarchy/bin/"*
}

run_try() {
  env WORK="$work" PATH="$work/t/bin:$PATH" \
    OMARCHY_TRY_MEDIUM="$work/t/medium" OMARCHY_TRY_IMAGE="$work/t/image" \
    OMARCHY_TRY_RUN="$work/t/run" OMARCHY_TRY_NEXTROOT="$work/t/nextroot" \
    OMARCHY_PCI_DEVICES_PATH="$work/t/pci" OMARCHY_TRY_LIVE_MODULES="$work/t/live-modules" \
    OMARCHY_SYSFS="$work/t/sys" OMARCHY_TRY_OFFLINE_MIRROR="$work/t/no-mirror" \
    OMARCHY_TRY_PACMAN_CONF="$work/t/pacman.conf" \
    OMARCHY_PATH="$work/t/omarchy" "$@" bash "$TRY" >"$work/t/out" 2>"$work/t/err"
}

[[ -f $TRY ]] || fail "there is no omarchy-try"

setup_try
run_try
status=$?
((status == 0)) || fail "omarchy-try failed: $(cat "$work/t/err")"
expected="systemctl stop omarchy-try-screen.service
systemctl reset-failed omarchy-try-screen.service
mount -t squashfs -o ro,loop $work/t/medium/omarchy-try.sfs $work/t/run/layer
mount -t tmpfs -o size=50%,mode=0755 omarchy-try $work/t/run/rw
mount -t overlay omarchy-try -o lowerdir=$work/t/run/layer:$work/t/image,upperdir=$work/t/run/rw/upper,workdir=$work/t/run/rw/work,index=off,metacopy=off,redirect_dir=off $work/t/nextroot
systemctl stop omarchy-mirror-verify.service omarchy-root-image-verify.service omarchy-luks-calibrate.service omarchy-target-keyring-early.service omarchy-cache-warm.service
systemctl reset-failed omarchy-mirror-verify.service omarchy-root-image-verify.service omarchy-luks-calibrate.service omarchy-target-keyring-early.service omarchy-cache-warm.service
systemctl --no-wall soft-reboot"
[[ $(<"$work/t/calls") == "$expected" ]] || fail "omarchy-try ran:
$(cat "$work/t/calls")"
grep -Eq 'kexec|systemctl (reboot|kexec)' < <(grep -v '^\s*#' "$TRY") && fail "omarchy-try reboots another way than a soft reboot"
[[ ! -s $work/t/err ]] || fail "an empty PCI bus printed: $(cat "$work/t/err")"
pass "the Try layer and a tmpfs go over the image at /run/nextroot, the installer's background work stops, and the soft reboot starts it"

# The session's hardware setup takes its packages where an install does: the
# stick's offline repository, read-only, through the live pacman.conf, with the
# hooks that build boot images masked.
setup_try
mkdir -p "$work/t/mirror"
printf '[options]\nSigLevel = Never\n\n[offline]\nServer = file://%s/\n' "$work/t/mirror" >"$work/t/pacman.conf"
run_try OMARCHY_TRY_OFFLINE_MIRROR="$work/t/mirror"
status=$?
((status == 0)) || fail "omarchy-try failed with an offline repository: $(cat "$work/t/err")"
grep -Fqx "mount --bind -o ro $work/t/mirror $work/t/nextroot$work/t/mirror" "$work/t/calls" ||
  fail "the offline repository was not given to the session: $(cat "$work/t/calls")"
[[ $(sed -n 1,5p "$work/t/run/pacman-offline.conf") == "[options]
CacheDir = $work/t/mirror/
CacheDir = /var/cache/pacman/pkg/
HookDir = /etc/pacman.d/hooks/
HookDir = /usr/local/lib/omarchy-try/pacman-hooks/" ]] ||
  fail "the session's offline pacman.conf is not the live one with the mirror and masked hooks: $(cat "$work/t/run/pacman-offline.conf")"
grep -qx '\[offline\]' "$work/t/run/pacman-offline.conf" || fail "the session's offline pacman.conf lost the offline repository"
pass "the session gets the stick's offline repository, and a pacman.conf for it with boot image hooks masked"

setup_try
mkdir -p "$work/t/pci/0000:01:00.0"
run_try GSP=0
status=$?
((status == 0)) || fail "omarchy-try failed with an NVIDIA card: $(cat "$work/t/err")"
grep -Fq "mount -t squashfs -o ro,loop $work/t/medium/omarchy-try-nvidia-open.sfs $work/t/run/driver" "$work/t/calls" ||
  fail "the NVIDIA layer was not mounted: $(cat "$work/t/calls")"
grep -Fq "lowerdir=$work/t/run/driver:$work/t/run/layer:$work/t/image," "$work/t/calls" ||
  fail "the NVIDIA layer is not on top: $(cat "$work/t/calls")"
pass "a card Omarchy's detector gives nvidia-open gets that layer on top"

setup_try
mkdir -p "$work/t/pci/0000:00:00.0" "$work/t/nextroot/usr/lib/udev/rules.d"
: >"$work/t/nextroot/usr/lib/udev/rules.d/60-xpadneo.rules"
echo 0x106b >"$work/t/pci/0000:00:00.0/vendor"
echo 0x1801 >"$work/t/pci/0000:00:00.0/device"
run_try KVER=7.2.15-t2
status=$?
((status == 0)) || fail "omarchy-try failed on a T2 Mac: $(cat "$work/t/err")"
grep -Fq "$work/t/medium/omarchy-try-t2.sfs $work/t/run/driver" "$work/t/calls" || fail "the T2 layer was not mounted: $(cat "$work/t/calls")"
grep -Fq "mount --bind $work/t/live-modules/7.2.15-t2 $work/t/nextroot/usr/lib/modules/7.2.15-t2" "$work/t/calls" ||
  fail "linux-t2's modules were not given to the session: $(cat "$work/t/calls")"
[[ $(readlink "$work/t/nextroot/etc/udev/rules.d/60-xpadneo.rules" 2>/dev/null) == /dev/null ]] ||
  fail "omarchy-try did not mask xpadneo udev rules for linux-t2"
[[ $(tail -1 "$work/t/calls") == "systemctl --no-wall soft-reboot" ]] || fail "the soft reboot is not the last step"
pass "a T2 Mac gets its layer, the live kernel's modules, and masked xpadneo udev rules"

setup_try
mkdir -p "$work/t/pci/0000:00:00.0"
echo 0x106b >"$work/t/pci/0000:00:00.0/vendor"
echo 0x1802 >"$work/t/pci/0000:00:00.0/device"
run_try KVER=7.2.15
status=$?
((status == 0)) || fail "omarchy-try failed on a T2 Mac booting the image kernel: $(cat "$work/t/err")"
grep -Fq "$work/t/medium/omarchy-try-t2.sfs $work/t/run/driver" "$work/t/calls" ||
  fail "the T2 layer was not mounted when booting the image kernel: $(cat "$work/t/calls")"
grep -Fq "mount --bind $work/t/live-modules/" "$work/t/calls" &&
  fail "live modules were bind-mounted though the image already carries them: $(cat "$work/t/calls")"
pass "a T2 Mac booting the image kernel still gets its layer without bind-mounting live modules"

setup_try
run_try FAIL_ON=overlay
status=$?
((status == 1)) || fail "a failed session mount returned $status"
grep -q "soft-reboot" "$work/t/calls" && fail "omarchy-try soft-rebooted after a failed mount"
# Each mount is recorded before it is made, so the failed one is unmounted
# too, which does nothing.
[[ $(grep '^umount' "$work/t/calls" | paste -sd'|') == "umount $work/t/nextroot|umount $work/t/run/rw|umount $work/t/run/layer" ]] ||
  fail "a failed mount left mounts behind: $(cat "$work/t/calls")"
grep -q "could not mount the session root" "$work/t/err" || fail "a failed mount gave no reason"
pass "a failed mount unmounts what it mounted, says why and does not reboot"

setup_try
run_try FAIL_ON=soft-reboot
status=$?
grep -q "^mount .* $work/t/nextroot$" "$work/t/calls" || fail "the session root was never mounted"
[[ $(tail -1 "$work/t/calls") == "umount $work/t/run/layer" ]] || fail "the last step was not taking the layers down: $(tail -1 "$work/t/calls")"

((status == 1)) || fail "a failed soft reboot returned $status"
[[ $(grep -c '^umount' "$work/t/calls") == 3 ]] || fail "a failed soft reboot left mounts behind: $(cat "$work/t/calls")"
grep -qx "systemctl start --no-block omarchy-mirror-verify.service omarchy-root-image-verify.service omarchy-luks-calibrate.service omarchy-target-keyring-early.service omarchy-cache-warm.service" "$work/t/calls" ||
  fail "a refused soft reboot left the medium checks stopped, so the install would have no verdict"
pass "a soft reboot systemd refuses unmounts the session and starts the installer's background work again"

setup_try
rm "$work/t/medium/omarchy-try.sfs"
run_try
status=$?
((status == 1)) || fail "a medium without the Try layer returned $status"
[[ ! -s $work/t/calls ]] || fail "a medium without the Try layer mounted: $(cat "$work/t/calls")"
pass "a medium without the Try layer mounts nothing"

# An earlier attempt that could not finish left the session root mounted: it
# goes before anything else, since systemctl reboot would soft-reboot into it.
setup_try
printf '#!/bin/bash\n[[ ${@: -1} == "$WORK/t/image" || ${@: -1} == "$WORK/t/nextroot" ]]\n' >"$work/t/bin/mountpoint"
run_try
status=$?
((status == 0)) || fail "a leftover session root stopped omarchy-try: $(cat "$work/t/err")"
[[ $(head -1 "$work/t/calls") == "umount -R $work/t/nextroot" ]] || fail "a leftover session root was not unmounted first: $(head -1 "$work/t/calls")"
pass "a session root left by an earlier attempt is unmounted first"

# A leftover that is busy is detached instead: still mounted, it would take
# the installer's own reboot after an install into Try.
setup_try
printf '#!/bin/bash\n[[ ${@: -1} == "$WORK/t/image" || ${@: -1} == "$WORK/t/nextroot" ]]\n' >"$work/t/bin/mountpoint"
run_try FAIL_ON="-R $work/t/nextroot"
status=$?
((status == 0)) || fail "a busy leftover session root stopped omarchy-try: $(cat "$work/t/err")"
[[ $(sed -n 2p "$work/t/calls") == "umount -R -l $work/t/nextroot" ]] || fail "a busy leftover session root was not detached: $(head -3 "$work/t/calls")"
pass "a busy leftover session root is detached, and Try goes on"

# A signal right after the session root is mounted, before it is recorded:
# the root still goes.
setup_try
printf '#!/bin/bash\necho "mount $*" >>"$WORK/t/calls"\n[[ " $* " == *" overlay "* ]] && { touch "$WORK/t/nextroot-mounted"; kill -TERM "$PPID"; }\nexit 0\n' >"$work/t/bin/mount"
printf '#!/bin/bash\n[[ ${@: -1} == "$WORK/t/image" ]] && exit 0\n[[ ${@: -1} == "$WORK/t/nextroot" && -e "$WORK/t/nextroot-mounted" ]]\n' >"$work/t/bin/mountpoint"
run_try
grep -qx "umount -R $work/t/nextroot" "$work/t/calls" || fail "a signal right after the session root's mount left it mounted: $(cat "$work/t/calls")"
pass "a signal right after the session root's mount still takes it down"

# A signal while the medium checks stop does not leave them failed: the
# install would read that as a corrupt medium.
setup_try
printf '#!/bin/bash\necho "systemctl $*" >>"$WORK/t/calls"\n[[ $1 == "stop" && $2 == "omarchy-mirror-verify.service" ]] && kill -TERM "$PPID"\nexit 0\n' >"$work/t/bin/systemctl"
run_try
grep -q "^systemctl reset-failed" "$work/t/calls" || fail "a signal while the checks stopped skipped their reset: $(cat "$work/t/calls")"
pass "a signal while the medium checks stop still resets them"

# A signal right after a backing mount, before anything else: it still goes.
setup_try
printf '#!/bin/bash\necho "mount $*" >>"$WORK/t/calls"\n[[ " $* " == *" tmpfs "* ]] && kill -TERM "$PPID"\nexit 0\n' >"$work/t/bin/mount"
run_try
grep -qx "umount $work/t/run/rw" "$work/t/calls" || fail "a signal right after the tmpfs mount left it mounted: $(cat "$work/t/calls")"
pass "a signal right after a backing mount still takes it down"

# The wireless and audio controllers the live system ran are let go right
# before the soft reboot, and taken back if it is refused; a GPU stays.
setup_try
sys="$work/t/sys/bus/pci"
for d in 0000:00:02.0:0x030000 0000:00:14.3:0x028000 0000:00:1f.3:0x040380 0000:00:1f.4:0x040100; do
  name=${d%:*}
  mkdir -p "$sys/devices/$name/driver"
  echo "${d##*:}" >"$sys/devices/$name/class"
  : >"$sys/devices/$name/driver/unbind"
done
: >"$sys/drivers_probe"
run_try
for name in 0000:00:14.3 0000:00:1f.3 0000:00:1f.4; do
  [[ $(<"$sys/devices/$name/driver/unbind") == "$name" ]] || fail "$name was not let go before the soft reboot"
done
[[ ! -s $sys/devices/0000:00:02.0/driver/unbind ]] || fail "the GPU was let go"
[[ ! -s $sys/drivers_probe ]] || fail "devices were probed again although the soft reboot was taken"
run_try FAIL_ON=soft-reboot
[[ $(<"$sys/drivers_probe") == "0000:00:1f.4" ]] || fail "a refused soft reboot did not give the released devices back: '$(<"$sys/drivers_probe")'"
pass "wireless and audio controllers are let go for the session, and taken back if the soft reboot is refused"

# A signal while systemd takes the soft reboot does not take its root away.
setup_try
printf '#!/bin/bash\necho "systemctl $*" >>"$WORK/t/calls"\n[[ " $* " == *" soft-reboot "* ]] && kill -TERM "$PPID"\nexit 0\n' >"$work/t/bin/systemctl"
run_try
status=$?
((status == 0)) || fail "a signal during the soft reboot request failed omarchy-try"
grep -q '^umount' "$work/t/calls" && fail "a signal during the soft reboot request unmounted its root: $(cat "$work/t/calls")"
pass "a signal while the soft reboot is requested leaves its root in place"

# The soft reboot ends on tty1, which getty@tty1 resets as it stops: the
# starting screen goes there from a unit that stops after getty, and only while
# the session root is mounted, so a refused soft reboot leaves the installer's
# own reboot nothing to draw.
setup_try
mkdir -p "$work/t/run"
printf 'SCREEN' >"$work/t/run/console"
printf '#!/bin/bash\nprintf "%%s\\n" "$@" >"$WORK/t/systemd-run-args"\necho systemd-run >>"$WORK/t/calls"\n' >"$work/t/bin/systemd-run"
chmod +x "$work/t/bin/systemd-run"
run_try OMARCHY_TRY_TTY1="$work/t/tty1" OMARCHY_TRY_ADOPT="$work/t/splash/adopt"
status=$?
((status == 0)) || fail "omarchy-try failed with a starting screen kept: $(cat "$work/t/err")"
[[ $(tail -2 "$work/t/calls" | paste -sd'|') == "systemd-run|systemctl --no-wall soft-reboot" ]] ||
  fail "the screen's unit was not registered right before the soft reboot: $(cat "$work/t/calls")"
grep -qx -- "--unit=omarchy-try-screen.service" "$work/t/systemd-run-args" || fail "the screen's unit has another name: $(cat "$work/t/systemd-run-args")"
grep -qx "Before=getty@tty1.service" "$work/t/systemd-run-args" || fail "the screen's unit does not stop after getty@tty1"
grep -qx "Before=user.slice" "$work/t/systemd-run-args" || fail "the screen's unit does not stop after the installer's session, kmscon in it"
# Default dependencies order it after basic.target, which comes after
# user.slice: a cycle once shutdown.target stops them all, which systemd breaks
# by dropping one of their stops.
for property in DefaultDependencies=no Conflicts=shutdown.target Before=shutdown.target After=systemd-journald.service; do
  grep -qx "$property" "$work/t/systemd-run-args" || fail "the screen's unit lacks $property"
done
# A refused soft reboot leaves the unit to stop with nothing to draw: it must
# go all the same, or a Try picked again could not make it anew.
grep -qx "CollectMode=inactive-or-failed" "$work/t/systemd-run-args" || fail "a failed screen unit would stay loaded"
stop=$(sed -n 's/^ExecStop=//p' "$work/t/systemd-run-args")
[[ $stop == -* ]] || fail "the screen's unit fails as it stops with no session root: $stop"
stop=${stop#-}
printf '#!/bin/bash\n[[ ${@: -1} == "$WORK/t/nextroot" ]]\n' >"$work/t/bin/mountpoint"
# The session's own helper puts tty1 in graphics mode.
mkdir -p "$work/t/nextroot/usr/local/lib/omarchy-try"
printf '#!/bin/bash\necho "kdmode $*" >"$WORK/t/kdmode"\n' >"$work/t/nextroot/usr/local/lib/omarchy-try/omarchy-try-kdmode"
chmod +x "$work/t/nextroot/usr/local/lib/omarchy-try/omarchy-try-kdmode"
(export WORK=$work PATH="$work/t/bin:$PATH"; eval "$stop") || fail "the screen's unit failed to draw: $stop"
[[ $(<"$work/t/tty1") == "SCREEN" ]] || fail "the screen's unit did not draw the starting screen on tty1"
[[ $(<"$work/t/kdmode") == "kdmode $work/t/tty1 graphics" ]] || fail "the screen's unit did not keep tty1 in graphics mode: $(cat "$work/t/kdmode")"
[[ -e $work/t/splash/adopt ]] || fail "the screen's unit did not offer the kept screen for adoption"
rm -r "$work/t/tty1" "$work/t/kdmode" "$work/t/splash"
printf '#!/bin/bash\nexit 1\n' >"$work/t/bin/mountpoint"
(export WORK=$work PATH="$work/t/bin:$PATH"; eval "$stop")
[[ ! -e $work/t/tty1 && ! -e $work/t/kdmode && ! -e $work/t/splash/adopt ]] || fail "the screen's unit drew with no session root mounted"
pass "the starting screen goes on tty1 in graphics mode once getty lets go of it, only for a soft reboot under way, and with no wall message"

# A Try picked again after a refused soft reboot makes the unit anew: the old
# one is stopped and forgotten first.
setup_try
run_try
[[ $(sed -n 1,2p "$work/t/calls" | paste -sd'|') == "systemctl stop omarchy-try-screen.service|systemctl reset-failed omarchy-try-screen.service" ]] ||
  fail "an earlier screen unit was not stopped and forgotten first: $(head -2 "$work/t/calls")"
pass "an earlier attempt's screen unit is stopped and forgotten before a new one"

# --- the Try layer's scripts -----------------------------------------------------

LAYER_SCRIPTS="$ROOT/builder/try-layer"

# A device a driver holds is left alone; one with none is written to its bus's
# drivers_probe, by name. Real sysfs makes each write its own probe.
sys="$work/sys"
mkdir -p "$sys/bus/pci/devices/0000:00:02.0/driver" "$sys/bus/pci/devices/0000:00:14.3" \
  "$sys/bus/usb/devices/1-2:1.0/driver"
: >"$sys/bus/pci/drivers_probe"
: >"$sys/bus/usb/drivers_probe"
mkdir -p "$work/reprobe-noop-bin" && printf '#!/bin/bash\nexit 0\n' >"$work/reprobe-noop-bin/modprobe" && chmod +x "$work/reprobe-noop-bin/modprobe"
PATH="$work/reprobe-noop-bin:$PATH" OMARCHY_SYSFS=$sys bash "$LAYER_SCRIPTS/omarchy-try-reprobe" || fail "omarchy-try-reprobe failed"
[[ $(<"$sys/bus/pci/drivers_probe") == "0000:00:14.3" ]] || fail "the driverless PCI device was not probed: '$(<"$sys/bus/pci/drivers_probe")'"
[[ ! -s $sys/bus/usb/drivers_probe ]] || fail "a USB interface with a driver was probed again"
pass "the reprobe writes each driverless device, and only those, to its bus"

# The framebuffer console lets go of the card before nouveau is unloaded.
sys="$work/sys2"
mkdir -p "$sys/class/vtconsole/vtcon0" "$sys/class/vtconsole/vtcon1" "$work/handover-bin"
echo "(S) dummy device" >"$sys/class/vtconsole/vtcon0/name"
echo "(M) frame buffer device" >"$sys/class/vtconsole/vtcon1/name"
echo 1 >"$sys/class/vtconsole/vtcon0/bind"
echo 1 >"$sys/class/vtconsole/vtcon1/bind"
printf '#!/bin/bash\necho "modprobe $* after bind=$(<"%s")" >"%s"\n' "$sys/class/vtconsole/vtcon1/bind" "$work/handover-modprobe" >"$work/handover-bin/modprobe"
chmod +x "$work/handover-bin/modprobe"
PATH="$work/handover-bin:$PATH" OMARCHY_SYSFS=$sys bash "$LAYER_SCRIPTS/omarchy-try-nvidia-handover" || fail "the handover failed"
[[ $(<"$sys/class/vtconsole/vtcon0/bind") == 1 ]] || fail "the handover unbound the dummy console"
[[ $(<"$work/handover-modprobe") == "modprobe -r nouveau after bind=0" ]] || fail "nouveau was unloaded before the console let go: $(<"$work/handover-modprobe")"
pass "the NVIDIA handover unbinds the framebuffer console, then unloads nouveau"

# Only the installer's units, which this system does not have, are forgotten.
mkdir -p "$work/forget-bin"
cat >"$work/forget-bin/systemctl" <<'EOF'
#!/bin/bash
if [[ $1 == "list-units" ]]; then
  printf '%s\n' "pacman-init.service not-found failed failed pacman-init.service" \
    "omarchy-root-image-verify.service not-found failed failed omarchy-root-image-verify.service" \
    'systemd-fsck@dev-disk-by\x2dlabel-ARCH.service not-found failed failed systemd-fsck@dev-disk-by\x2dlabel-ARCH.service' \
    "greetd.service loaded failed failed Greeter daemon"
else
  echo "systemctl $*" >>"$WORK/forget-calls"
fi
EOF
chmod +x "$work/forget-bin/systemctl"
: >"$work/forget-calls"
WORK=$work PATH="$work/forget-bin:$PATH" bash "$LAYER_SCRIPTS/omarchy-try-forget-installer" || fail "omarchy-try-forget-installer failed"
[[ $(<"$work/forget-calls") == 'systemctl reset-failed -- pacman-init.service omarchy-root-image-verify.service systemd-fsck@dev-disk-by\x2dlabel-ARCH.service' ]] ||
  fail "the wrong units were forgotten: $(<"$work/forget-calls")"
pass "the installer's failed units are forgotten, and this system's are kept"

# systemd expands $ in ExecStart= itself: the units run these scripts, with no
# shell code of their own.
layer="$ROOT/builder/build-try-layer.sh"
grep -qx 'ExecStart=/usr/local/lib/omarchy-try/omarchy-try-reprobe' "$layer" || fail "the reprobe unit does not run its script"
grep -qx 'ExecStart=/usr/local/lib/omarchy-try/omarchy-try-nvidia-handover' "$layer" || fail "the handover unit does not run its script"
grep -qx 'ExecStart=/usr/local/lib/omarchy-try/omarchy-try-forget-installer' "$layer" || fail "the forget unit does not run its script"
grep -qx 'ExecStart=/usr/local/lib/omarchy-try/omarchy-try-hardware --system' "$layer" || fail "the hardware unit does not run its script"
grep -qx 'ExecStart=/usr/local/lib/omarchy-try/omarchy-try-hardware --user' "$layer" || fail "the user hardware unit does not run its script"
grep -qx 'ExecStart=/usr/local/lib/omarchy-try/omarchy-try-welcome' "$layer" || fail "the welcome unit does not run its script"
grep -E '^ExecStart=.*\$' "$layer" | grep -v '\$\$' && fail "a unit in the Try layer has a \$ systemd would expand"
pass "the layer's units run their scripts, with nothing for systemd to expand"

# The live system's omarchy-try runs the session's omarchy-try-kdmode, which
# the layer must put where omarchy-try looks.
grep -q '\$nextroot/usr/local/lib/omarchy-try/omarchy-try-kdmode' "$TRY" || fail "omarchy-try does not run the session's omarchy-try-kdmode"
grep -q '"$merged/usr/local/lib/omarchy-try/omarchy-try-kdmode"' "$layer" || fail "the layer does not install omarchy-try-kdmode where omarchy-try runs it"
pass "the layer carries the helper omarchy-try runs"

# The welcome goes as soon as the shell takes notifications, without waiting
# on a first-run that is still running.
wl="$work/welcome"
mkdir -p "$wl/bin" "$wl/home/.local/state/omarchy" "$wl/install/user/first-run"
printf '#!/bin/bash\nexit 0\n' >"$wl/bin/omarchy-notification-wait"
# The session's sudo needs no password; here it runs the command as is.
printf '#!/bin/bash\n[[ $1 == -n ]] && shift\nexec "$@"\n' >"$wl/bin/sudo"
printf '#!/bin/bash\necho "send $*" >>"$WL/calls"\n' >"$wl/bin/omarchy-notification-send"
chmod +x "$wl/bin/"*
printf 'sleep 5\n' >"$wl/install/user/first-run/wifi.sh"
run_welcome() {
  : >"$wl/calls"
  local status
  : >"$wl/adopt"
  env WL="$wl" HOME="$wl/home" XDG_STATE_HOME= PATH="$wl/bin:$PATH" \
    OMARCHY_TRY_ADOPT="$wl/adopt" bash "$LAYER_SCRIPTS/omarchy-try-welcome"
  status=$?
  [[ ! -e $wl/adopt ]] || fail "the session left the starting screen's adopt flag for a later compositor"
  return "$status"
}
bash "$wl/install/user/first-run/wifi.sh" &
first_run=$!
started=$SECONDS
run_welcome || fail "the welcome failed"
((SECONDS - started <= 2)) || fail "the welcome waited for first-run"
grep -q 'send .* Try Omarchy!' "$wl/calls" || fail "the welcome was not sent: $(cat "$wl/calls")"
run_welcome || fail "the welcome failed once already said"
[[ ! -s $wl/calls ]] || fail "the welcome was said twice in one session"
kill "$first_run" 2>/dev/null
wait "$first_run" 2>/dev/null
pass "the welcome comes once, as soon as the shell takes notifications"

# pacman for the session's hardware setup: a kernel, its headers and a DKMS
# module, told by their files, are recorded without them; the rest installs.
pw="$work/pw"
mkdir -p "$pw/pkgs"
mkpkg() { # name, a file in it
  mkdir -p "$pw/build/$1/${2%/*}"
  : >"$pw/build/$1/$2"
  bsdtar -cf "$pw/pkgs/$1.pkg.tar" -C "$pw/build/$1" "${2%%/*}"
}
mkpkg linux-t2 usr/lib/modules/7.2.15-t2/vmlinuz
mkpkg linux-t2-headers usr/lib/modules/7.2.15-t2/build/Makefile
mkpkg foo-dkms usr/src/foo-1.0/dkms.conf
mkpkg linux-firmware-marvell usr/lib/firmware/mrvl/sd8897_uapsta.bin
cat >"$pw/pacman" <<'EOF'
#!/bin/bash
if [[ $1 == -Sp ]]; then
  echo "file://$PW/pkgs/${*: -1}.pkg.tar"
  # Without --nodeps --nodeps, pacman lists the dependencies it would pull too.
  [[ " $* " == *" --nodeps --nodeps "* ]] || echo "file://$PW/pkgs/a-dependency.pkg.tar"
  exit 0
fi
echo "$*" >>"$PW/calls"
EOF
chmod +x "$pw/pacman"
PW=$pw OMARCHY_TRY_PACMAN="$pw/pacman" bash "$LAYER_SCRIPTS/live-bin/pacman" \
  -S --noconfirm --needed -- linux-t2 linux-firmware-marvell linux-t2-headers foo-dkms 2>/dev/null ||
  fail "the hardware setup's pacman failed"
[[ $(<"$pw/calls") == "-S --dbonly --nodeps --nodeps --noconfirm --needed -- linux-t2 linux-t2-headers foo-dkms
-S --noconfirm --needed -- linux-firmware-marvell" ]] || fail "the hardware setup's pacman ran: $(cat "$pw/calls")"
: >"$pw/calls"
PW=$pw OMARCHY_TRY_PACMAN="$pw/pacman" bash "$LAYER_SCRIPTS/live-bin/pacman" -Q linux-t2
[[ $(<"$pw/calls") == "-Q linux-t2" ]] || fail "a query did not reach pacman as it was: $(cat "$pw/calls")"
pass "the hardware setup records kernels, headers and DKMS modules without their files, and installs the rest"

# The hardware setup an install runs, run in the session: Omarchy's own entry
# point as root, then the per-user hardware steps install/user/all.sh lists,
# and what changed applied as a boot would.
hw="$work/hw"
mkdir -p "$hw/root/etc/udev/rules.d" "$hw/omarchy/bin" "$hw/omarchy/install/user" "$hw/lib/live-bin"
printf '#!/bin/bash\necho "omarchy-try-reprobe" >>"$HW/calls"\n' >"$hw/lib/omarchy-try-reprobe"
chmod +x "$hw/lib/omarchy-try-reprobe"
cat >"$hw/omarchy/install/user/all.sh" <<'EOF'
run_logged "$OMARCHY_INSTALL/user/theme.sh"
run_logged "$OMARCHY_INSTALL/user/hardware/asus/fix-mic.sh"
run_logged "$OMARCHY_INSTALL/user/hardware/dell/xps13-text-scaling.sh"
EOF
cat >"$hw/omarchy/bin/systemctl" <<'EOF'
#!/bin/bash
echo "systemctl $*" >>"$HW/calls"
# The session is up from the check after SESSION_AFTER of them.
if [[ " $* " == *" is-active -q graphical-session.target "* ]]; then
  echo >>"$HW/session-checks"
  (($(wc -l <"$HW/session-checks") > ${SESSION_AFTER:-0}))
elif [[ " $* " == *" is-active -q wireplumber.service "* || " $* " == *" is-active -q pipewire.service "* ]]; then
  [[ -n ${AUDIO_ACTIVE:-} ]]
fi
EOF
chmod +x "$hw/omarchy/bin/systemctl"
cat >"$hw/omarchy/bin/omarchy-apply-hardware" <<'EOF'
#!/bin/bash
echo "omarchy-apply-hardware $*" >>"$HW/calls"
if [[ -n ${CHANGE:-} ]]; then
  # One for the boot, one for hibernation, which only a hibernation starts.
  mkdir -p "$HW/root/etc/systemd/system/multi-user.target.wants" "$HW/root/etc/systemd/system/hibernate.target.wants"
  ln -sfn /usr/lib/systemd/system/new-haptics.service "$HW/root/etc/systemd/system/multi-user.target.wants/new-haptics.service"
  ln -sfn /usr/lib/systemd/system/pre-hibernate.service "$HW/root/etc/systemd/system/hibernate.target.wants/pre-hibernate.service"
  if [[ -n ${FIRMWARE:-} ]]; then
    # Under updates/, as ath12k-board-fallback puts board data, in a folder
    # that was there, with an old mtime, as pacman keeps a packaged file's.
    : >"$HW/root/usr/lib/firmware/updates/ath12k/WCN7850/hw2.0/board-2.bin.zst"
    touch -d 2020-01-01 "$HW/root/usr/lib/firmware/updates/ath12k/WCN7850/hw2.0/board-2.bin.zst"
  fi
  if [[ -n ${QCC2072_FW:-} ]]; then
    # The ASUS Zenbook A16's chip, which ath12k drives and does not name.
    mkdir -p "$HW/root/usr/lib/firmware/ath12k/QCC2072/hw1.0"
    : >"$HW/root/usr/lib/firmware/ath12k/QCC2072/hw1.0/board.bin.xz"
    touch -d 2020-01-01 "$HW/root/usr/lib/firmware/ath12k/QCC2072/hw1.0/board.bin.xz"
  fi
  if [[ -n ${IPU:-} ]]; then
    mkdir -p "$HW/root/usr/lib/firmware/intel/ipu"
    : >"$HW/root/usr/lib/firmware/intel/ipu/ipu7ptl_fw.bin"
  fi
  if [[ -n ${UCM:-} ]]; then
    mkdir -p "$HW/root/usr/share/alsa/ucm2/conf.d/x1e80100"
    echo "SectionUseCase.HiFi {}" >"$HW/root/usr/share/alsa/ucm2/conf.d/x1e80100/board.conf"
  fi
  if [[ -n ${USERUNIT:-} ]]; then
    # A drop-in in a folder that was there before.
    : >"$HW/root/usr/lib/systemd/user/pipewire.service.d/10-camera.conf"
  fi
  # As dell-xps-touchpad-haptics ships it, as gb10/cpuidle.sh writes it, and
  # lines an add event does not reach.
  printf '%s\n' '# power' \
    'ACTION=="add", SUBSYSTEM=="pci", KERNEL=="0000:00:19.0", ATTR{power/control}="on"' \
    'ACTION=="add", SUBSYSTEM=="platform", KERNEL=="i2c_designware.0|i2c_designware.1", ATTR{power/control}="on"' \
    'ACTION=="add|online", SUBSYSTEM=="cpu", TEST=="cpuidle/state1", RUN+="/usr/bin/true"' \
    'ACTION=="online", SUBSYSTEM=="cpu", ATTR{online}="1"' \
    'ACTION=="change", SUBSYSTEM=="power_supply", RUN+="/usr/bin/true"' \
    >"$HW/root/etc/udev/rules.d/99-new.rules"
  [[ -z ${ANYDEVICE:-} ]] || echo 'ACTION=="add", ATTRS{idVendor}=="06cb", TAG+="uaccess"' >"$HW/root/etc/udev/rules.d/98-any.rules"
fi
EOF
printf '#!/bin/bash\necho "runuser ${*: -1}" >>"$HW/calls"\n' >"$hw/omarchy/bin/runuser"
printf '#!/bin/bash\necho "udevadm $*" >>"$HW/calls"\n' >"$hw/omarchy/bin/udevadm"
printf '#!/bin/bash\necho "pacman $*" >>"$HW/calls"\n' >"$hw/omarchy/bin/pacman"
# The firmware each module names and the modules it needs, as Linux 7.3's
# modules carry them: ath12k's PCI driver, ath12k_wifi7, names none itself.
cat >"$hw/omarchy/bin/modinfo" <<'EOF'
#!/bin/bash
case "$2 ${*: -1}" in
"firmware ath12k") printf '%s\n' 'ath12k/WCN7850/hw2.0/*' 'ath12k/QCN9274/hw2.0/*' ;;
"depends ath12k_wifi7") echo ath12k,mac80211,mhi,cfg80211 ;;
"firmware snd_sof_pci_intel_ptl") printf '%s\n' 'intel/sof-ipc4/ptl/sof-ptl.ri' ;;
esac
EOF
chmod +x "$hw/omarchy/bin/"*
run_hardware() {
  : >"$hw/calls"
  rm -f "$hw/session-checks"
  HW=$hw OMARCHY_TRY_USER=$(id -un) OMARCHY_TRY_ROOT="$hw/root" OMARCHY_PATH="$hw/omarchy" \
    OMARCHY_TRY_LIB="$hw/lib" OMARCHY_SYSFS="$hw/no-sys" "$@"
}
mkdir -p "$hw/root/etc/systemd/system/graphical.target.wants" "$hw/root/usr/lib/firmware/updates/ath12k/WCN7850/hw2.0" \
  "$hw/root/usr/lib/systemd/user/pipewire.service.d"
ln -sfn /usr/lib/systemd/system/greetd.service "$hw/root/etc/systemd/system/graphical.target.wants/greetd.service"
run_hardware env CHANGE=1 bash "$LAYER_SCRIPTS/omarchy-try-hardware" --system || fail "the session's hardware setup failed"
[[ $(<"$hw/calls") == "pacman -Syy --noconfirm
omarchy-apply-hardware --install-user $(id -un)
systemctl daemon-reload
udevadm control --reload
udevadm trigger --action=add --subsystem-match=pci --sysname-match=0000:00:19.0
udevadm trigger --action=add --subsystem-match=platform --sysname-match=i2c_designware.0 --sysname-match=i2c_designware.1
udevadm trigger --action=add --subsystem-match=cpu
udevadm settle --timeout=30
systemctl start --no-block new-haptics.service
omarchy-try-reprobe" ]] || fail "the session's hardware setup ran: $(cat "$hw/calls")"
# A rule that names no device could match any: everything is never
# triggered, and the run says the rule waits for the next boot.
rm -f "$hw/root/etc/udev/rules.d/"*.rules
run_hardware env CHANGE=1 ANYDEVICE=1 bash "$LAYER_SCRIPTS/omarchy-try-hardware" --system 2>"$hw/err" ||
  fail "the session's hardware setup failed with a rule for any device"
grep -q 'udevadm trigger --action=add$' "$hw/calls" && fail "every device was triggered: $(cat "$hw/calls")"
grep -q '98-any.rules names no device' "$hw/err" || fail "a rule that names no device was skipped without a word: $(cat "$hw/err")"
# Backslash-continued rules, repeated subsystem matches, and USB vendor/product
# rules (such as 90-asus-zenbook-a16-power.rules) are joined, deduplicated, and
# scoped by idVendor/idProduct so unrelated USB devices like the boot stick are
# not re-triggered.
rm -f "$hw/root/etc/udev/rules.d/"*.rules
: >"$hw/err"
cat >"$hw/omarchy/bin/omarchy-apply-hardware-multi" <<'EOF'
#!/bin/bash
cat >"$HW/root/etc/udev/rules.d/90-multiline.rules" <<'RULES'
ACTION=="add|bind|change", SUBSYSTEM=="platform", DRIVER=="dwc3-qcom", \
  ATTR{power/control}="auto"
ACTION=="add|bind|change", SUBSYSTEM=="platform", DRIVER=="xhci-hcd", \
  ATTR{power/control}="auto"
ACTION=="add|change", SUBSYSTEM=="usb", ATTR{idVendor}=="0bda", ATTR{idProduct}=="0329", \
  ATTR{power/control}="auto"
ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="04b4|05ac", ATTR{power/control}="auto"
ACTION=="add|bind", SUBSYSTEM=="pci", ATTR{vendor}=="0x17cb", ATTR{device}=="0x1107", \
  TEST=="link/l1_aspm", ATTR{link/l1_aspm}="0"
ACTION=="add", SUBSYSTEM=="pci", ATTRS{vendor}=="0x1234", ATTR{device}=="0xabcd|0xef01", ATTR{power/control}="auto"
RULES
EOF
chmod +x "$hw/omarchy/bin/omarchy-apply-hardware-multi"
mv "$hw/omarchy/bin/omarchy-apply-hardware" "$hw/omarchy/bin/omarchy-apply-hardware.orig"
mv "$hw/omarchy/bin/omarchy-apply-hardware-multi" "$hw/omarchy/bin/omarchy-apply-hardware"
run_hardware bash "$LAYER_SCRIPTS/omarchy-try-hardware" --system 2>"$hw/err" ||
  fail "the session's hardware setup failed on multi-line USB, PCI and platform rules"
mv "$hw/omarchy/bin/omarchy-apply-hardware.orig" "$hw/omarchy/bin/omarchy-apply-hardware"
[[ ! -s $hw/err ]] || fail "multi-line udev rules printed unexpected warnings: $(cat "$hw/err")"
[[ $(grep -c '^udevadm trigger --action=add --subsystem-match=platform$' "$hw/calls") == 1 ]] ||
  fail "duplicate platform triggers were not deduplicated: $(cat "$hw/calls")"
grep -qx 'udevadm trigger --action=add --subsystem-match=usb --attr-match=idVendor=0bda --attr-match=idProduct=0329' "$hw/calls" ||
  fail "USB rule was not scoped by idVendor/idProduct: $(cat "$hw/calls")"
grep -qx 'udevadm trigger --action=add --subsystem-match=usb --attr-match=idVendor=04b4 --attr-match=idVendor=05ac' "$hw/calls" ||
  fail "pipe-separated idVendor values were not split: $(cat "$hw/calls")"
[[ $(grep '^udevadm trigger --action=add --subsystem-match=pci' "$hw/calls") == \
"udevadm trigger --action=add --subsystem-match=pci --attr-match=vendor=0x17cb --attr-match=device=0x1107
udevadm trigger --action=add --subsystem-match=pci --attr-match=device=0xabcd --attr-match=device=0xef01" ]] ||
  fail "PCI replay lost a device match or applied a parent match to the device: $(cat "$hw/calls")"
rm -f "$hw/root/etc/udev/rules.d/90-multiline.rules"
# Pure GOTO/LABEL flow-control guards (such as 90-asus-zenbook-14-ux3480qa-power.rules)
# are skipped silently, while action-bearing rules without SUBSYSTEM/KERNEL still warn.
: >"$hw/err"
cat >"$hw/omarchy/bin/omarchy-apply-hardware-goto" <<'EOF'
#!/bin/bash
cat >"$HW/root/etc/udev/rules.d/90-goto.rules" <<'RULES'
ATTR{[dmi/id]sys_vendor}=="ASUS*", ATTR{[dmi/id]board_name}=="UX3480QA*", GOTO="ux_start"
GOTO = "ux_end", ENV{FOO}=="1"
SUBSYSTEM=="pci", ENV{FOO}==i"bar", GOTO="ux_end"
DRIVER=="snd_hda_intel", GOTO="ux_end"
LABEL="ux_start"
ACTION=="add|change", SUBSYSTEM=="pci", ATTR{power/control}="auto"
LABEL="ux_end"
RULES
EOF
chmod +x "$hw/omarchy/bin/omarchy-apply-hardware-goto"
mv "$hw/omarchy/bin/omarchy-apply-hardware" "$hw/omarchy/bin/omarchy-apply-hardware.orig"
mv "$hw/omarchy/bin/omarchy-apply-hardware-goto" "$hw/omarchy/bin/omarchy-apply-hardware"
run_hardware bash "$LAYER_SCRIPTS/omarchy-try-hardware" --system 2>"$hw/err" ||
  fail "the session's hardware setup failed on GOTO/LABEL rules"
mv "$hw/omarchy/bin/omarchy-apply-hardware.orig" "$hw/omarchy/bin/omarchy-apply-hardware"
[[ ! -s $hw/err ]] || fail "GOTO/LABEL flow-control lines printed unexpected warnings: $(cat "$hw/err")"
grep -qx 'udevadm trigger --action=add --subsystem-match=pci' "$hw/calls" ||
  fail "guarded PCI rule after LABEL was not replayed: $(cat "$hw/calls")"
rm -f "$hw/root/etc/udev/rules.d/90-goto.rules"
# Action-bearing rules combined with GOTO (without SUBSYSTEM/KERNEL) must still warn.
: >"$hw/err"
cat >"$hw/omarchy/bin/omarchy-apply-hardware-goto-act" <<'EOF'
#!/bin/bash
cat >"$HW/root/etc/udev/rules.d/90-goto-act.rules" <<'RULES'
RUN{program}+="/usr/bin/true", GOTO="ux_end"
SYSCTL{kernel/sysrq}="1", GOTO="ux_end"
IMPORT{builtin}=="hwdb", GOTO="ux_end"
PROGRAM!="/usr/bin/false", GOTO="ux_end"
ENV{FOO} = "bar", GOTO="ux_end"
RULES
EOF
chmod +x "$hw/omarchy/bin/omarchy-apply-hardware-goto-act"
mv "$hw/omarchy/bin/omarchy-apply-hardware" "$hw/omarchy/bin/omarchy-apply-hardware.orig"
mv "$hw/omarchy/bin/omarchy-apply-hardware-goto-act" "$hw/omarchy/bin/omarchy-apply-hardware"
run_hardware bash "$LAYER_SCRIPTS/omarchy-try-hardware" --system 2>"$hw/err" ||
  fail "the session's hardware setup failed on action+GOTO rules"
mv "$hw/omarchy/bin/omarchy-apply-hardware.orig" "$hw/omarchy/bin/omarchy-apply-hardware"
[[ $(grep -c '90-goto-act.rules names no device' "$hw/err") == 5 ]] ||
  fail "action-bearing GOTO rules were silently skipped: $(cat "$hw/err")"
rm -f "$hw/root/etc/udev/rules.d/90-goto-act.rules"
rm -rf "$hw/root/etc/systemd/system/multi-user.target.wants" "$hw/root/etc/systemd/system/hibernate.target.wants"
run_hardware bash "$LAYER_SCRIPTS/omarchy-try-hardware" --system || fail "the session's hardware setup failed with nothing to do"
[[ $(<"$hw/calls") == "pacman -Syy --noconfirm
omarchy-apply-hardware --install-user $(id -un)
systemctl daemon-reload
omarchy-try-reprobe" ]] || fail "a hardware setup that changed nothing still reloaded or started: $(cat "$hw/calls")"
# Firmware the setup brought, a package's or what its hook wrote, binds a
# Wi-Fi or audio controller again when its own module names it; others, and
# a controller whose module names other firmware, are left alone. On a Dell
# XPS 16 the IPU7 camera's firmware unbound the SOF audio mid-probe.
sys="$hw/sys"
mkdir -p "$sys/drivers/ath12k_wifi7_pci" "$sys/drivers/sof-audio-pci-intel-ptl" "$sys/module/ath12k_wifi7" \
  "$sys/module/snd_sof_pci_intel_ptl" "$sys/bus/pci/devices/0000:01:00.0" "$sys/bus/pci/devices/0000:00:1f.3" \
  "$sys/bus/pci/devices/0000:00:02.0"
for driver in ath12k_wifi7_pci sof-audio-pci-intel-ptl; do
  : >"$sys/drivers/$driver/unbind"
  : >"$sys/drivers/$driver/bind"
done
ln -sfn "$sys/module/ath12k_wifi7" "$sys/drivers/ath12k_wifi7_pci/module"
ln -sfn "$sys/module/snd_sof_pci_intel_ptl" "$sys/drivers/sof-audio-pci-intel-ptl/module"
ln -sfn "$sys/drivers/ath12k_wifi7_pci" "$sys/bus/pci/devices/0000:01:00.0/driver"
ln -sfn "$sys/drivers/sof-audio-pci-intel-ptl" "$sys/bus/pci/devices/0000:00:1f.3/driver"
ln -sfn "$sys/drivers/ath12k_wifi7_pci" "$sys/bus/pci/devices/0000:00:02.0/driver"
echo 0x028000 >"$sys/bus/pci/devices/0000:01:00.0/class"
echo 0x040100 >"$sys/bus/pci/devices/0000:00:1f.3/class"
echo 0x030000 >"$sys/bus/pci/devices/0000:00:02.0/class"
run_hardware env OMARCHY_SYSFS="$sys" CHANGE=1 FIRMWARE=1 bash "$LAYER_SCRIPTS/omarchy-try-hardware" --system ||
  fail "the session's hardware setup failed with firmware"
[[ $(<"$sys/drivers/ath12k_wifi7_pci/unbind") == "0000:01:00.0" && $(<"$sys/drivers/ath12k_wifi7_pci/bind") == "0000:01:00.0" ]] ||
  fail "the Wi-Fi controller was not bound again after its board data came: '$(<"$sys/drivers/ath12k_wifi7_pci/unbind")'"
[[ ! -s $sys/drivers/sof-audio-pci-intel-ptl/unbind ]] || fail "the audio controller was unbound for firmware that is not its own"
grep -qx 'udevadm settle --timeout=30' "$hw/calls" || fail "a controller was bound again before udev settled: $(cat "$hw/calls")"
: >"$sys/drivers/ath12k_wifi7_pci/unbind"
: >"$sys/drivers/ath12k_wifi7_pci/bind"
run_hardware env OMARCHY_SYSFS="$sys" CHANGE=1 QCC2072_FW=1 bash "$LAYER_SCRIPTS/omarchy-try-hardware" --system ||
  fail "the session's hardware setup failed with QCC2072 firmware"
[[ $(<"$sys/drivers/ath12k_wifi7_pci/unbind") == "0000:01:00.0" && $(<"$sys/drivers/ath12k_wifi7_pci/bind") == "0000:01:00.0" ]] ||
  fail "QCC2072 Wi-Fi controller was not bound again after its board.bin came: '$(<"$sys/drivers/ath12k_wifi7_pci/unbind")'"
: >"$sys/drivers/ath12k_wifi7_pci/unbind"
: >"$sys/drivers/ath12k_wifi7_pci/bind"
run_hardware env OMARCHY_SYSFS="$sys" CHANGE=1 IPU=1 bash "$LAYER_SCRIPTS/omarchy-try-hardware" --system ||
  fail "the session's hardware setup failed with the camera's firmware"
[[ ! -s $sys/drivers/ath12k_wifi7_pci/unbind && ! -s $sys/drivers/sof-audio-pci-intel-ptl/unbind ]] ||
  fail "a controller was bound again for the camera's firmware"
run_hardware env OMARCHY_SYSFS="$sys" CHANGE=1 bash "$LAYER_SCRIPTS/omarchy-try-hardware" --system ||
  fail "the session's hardware setup failed without firmware"
[[ ! -s $sys/drivers/ath12k_wifi7_pci/unbind ]] || fail "a controller was bound again though no firmware came"
# User units the setup brought reach the user manager by a reload once the
# session is up, never pacman's hook's re-execution (masked for the run).
run_hardware env CHANGE=1 USERUNIT=1 SESSION_AFTER=1 bash "$LAYER_SCRIPTS/omarchy-try-hardware" --system ||
  fail "the session's hardware setup failed with a user unit"
[[ $(grep -c "^systemctl --user -M $(id -un)@ " "$hw/calls") == 3 &&
  $(grep "^systemctl --user -M $(id -un)@ " "$hw/calls" | tail -1) == "systemctl --user -M $(id -un)@ daemon-reload" ]] ||
  fail "the user manager was not reloaded after the session came up: $(cat "$hw/calls")"
# Board ALSA UCM2 / audio configs brought after WirePlumber starts trigger a
# user audio restart once the session is up so real speakers replace Dummy Output.
run_hardware env CHANGE=1 UCM=1 SESSION_AFTER=1 bash "$LAYER_SCRIPTS/omarchy-try-hardware" --system ||
  fail "the session's hardware setup failed with an ALSA UCM2 profile"
[[ $(grep "^systemctl --user -M $(id -un)@ " "$hw/calls" | tail -1) == "systemctl --user -M $(id -un)@ try-restart pipewire.service wireplumber.service" ]] ||
  fail "pipewire/wireplumber were not restarted after ALSA UCM2 came: $(cat "$hw/calls")"
rm -rf "$hw/root/usr/share/alsa/ucm2"
# Even if graphical-session.target is inactive, active wireplumber/pipewire still gets restarted.
run_hardware env CHANGE=1 UCM=1 SESSION_AFTER=999 AUDIO_ACTIVE=1 bash "$LAYER_SCRIPTS/omarchy-try-hardware" --system ||
  fail "the session's hardware setup failed when audio was active without graphical-session.target"
[[ $(grep "^systemctl --user -M $(id -un)@ " "$hw/calls" | tail -1) == "systemctl --user -M $(id -un)@ try-restart pipewire.service wireplumber.service" ]] ||
  fail "pipewire/wireplumber were not restarted without graphical-session.target: $(cat "$hw/calls")"
# On T2 Macs, apple-bcm-firmware-fetcher is preinstalled in omarchy-try-t2.sfs
# on a non-Apple builder, so its post_install never extracted firmware. Run it
# once here (before reprobe), skip it once installed-files exists, and continue
# if macOS is absent.
mkdir -p "$hw/root/usr/bin"
cat >"$hw/root/usr/bin/apple-bcm-firmware-fetcher" <<'EOF'
#!/bin/bash
echo "apple-bcm-firmware-fetcher" >>"$HW/calls"
if [[ -n ${T2_FW_FAIL:-} ]]; then
  exit 1
fi
mkdir -p "$HW/root/var/lib/apple-bcm-firmware-fetcher"
echo "brcmfmac4377b3-pcie.apple,hawaii.bin" >"$HW/root/var/lib/apple-bcm-firmware-fetcher/installed-files"
EOF
chmod +x "$hw/root/usr/bin/apple-bcm-firmware-fetcher"
run_hardware bash "$LAYER_SCRIPTS/omarchy-try-hardware" --system 2>"$hw/err" ||
  fail "the session's hardware setup failed fetching T2 Broadcom firmware"
[[ $(grep -E "^(omarchy-apply-hardware|apple-bcm-firmware-fetcher|omarchy-try-reprobe)" "$hw/calls" | paste -sd"|") == "omarchy-apply-hardware --install-user $(id -un)|apple-bcm-firmware-fetcher|omarchy-try-reprobe" ]] ||
  fail "apple-bcm-firmware-fetcher did not run between hardware setup and reprobe: $(cat "$hw/calls")"
# Second run skips extraction because installed-files is already non-empty.
run_hardware bash "$LAYER_SCRIPTS/omarchy-try-hardware" --system 2>"$hw/err" ||
  fail "the session's hardware setup failed when T2 firmware was already extracted"
grep -qx "apple-bcm-firmware-fetcher" "$hw/calls" &&
  fail "apple-bcm-firmware-fetcher ran again though installed-files was already present: $(cat "$hw/calls")"
# Missing macOS volume (fetcher exits 1) warns and does not fail hardware setup.
rm -f "$hw/root/var/lib/apple-bcm-firmware-fetcher/installed-files"
: >"$hw/err"
run_hardware env T2_FW_FAIL=1 bash "$LAYER_SCRIPTS/omarchy-try-hardware" --system 2>"$hw/err" ||
  fail "the session's hardware setup failed when T2 firmware could not be fetched"
grep -q "Broadcom firmware" "$hw/err" ||
  fail "failed T2 firmware fetch printed no warning: $(cat "$hw/err")"
rm -rf "$hw/root/usr/bin/apple-bcm-firmware-fetcher" "$hw/root/var/lib/apple-bcm-firmware-fetcher"
run_hardware bash "$LAYER_SCRIPTS/omarchy-try-hardware" --user || fail "the session's user hardware setup failed"
[[ $(<"$hw/calls") == "runuser $hw/omarchy/install/user/hardware/asus/fix-mic.sh
runuser $hw/omarchy/install/user/hardware/dell/xps13-text-scaling.sh" ]] ||
  fail "the session's user hardware setup ran: $(cat "$hw/calls")"
pass "the session runs the install's hardware setup and its user steps, and applies what they changed"

# omarchy-try-reprobe also probes unbound platform audio devices (Snapdragon
# ASoC sound cards whose topology firmware was trimmed in the live installer)
# without touching unrelated unbound platform devices.
reprobe_sys="$work/reprobe-sys"
mkdir -p "$reprobe_sys/bus/pci/devices/0000:00:1f.3"          "$reprobe_sys/bus/usb/devices/1-1"          "$reprobe_sys/bus/platform/devices/sound"          "$reprobe_sys/bus/platform/devices/6800000.remoteproc"          "$reprobe_sys/bus/platform/devices/bound-sound/driver"
printf 'of:NsoundT(null)Cqcom,x1e80100-sndcard\n' >"$reprobe_sys/bus/platform/devices/sound/modalias"
printf 'of:NremoteprocT(null)Cqcom,x1e80100-adsp-pas\n' >"$reprobe_sys/bus/platform/devices/6800000.remoteproc/modalias"
: >"$reprobe_sys/bus/pci/drivers_probe"
: >"$reprobe_sys/bus/usb/drivers_probe"
: >"$reprobe_sys/bus/platform/drivers_probe"
PATH="$work/reprobe-noop-bin:$PATH" OMARCHY_SYSFS="$reprobe_sys" bash "$LAYER_SCRIPTS/omarchy-try-reprobe" || fail "omarchy-try-reprobe failed"
[[ $(<"$reprobe_sys/bus/platform/drivers_probe") == "sound" ]] || fail "platform sound device was not reprobed: $(cat "$reprobe_sys/bus/platform/drivers_probe")"
rm -rf "$reprobe_sys/bus/platform/devices/sound"
: >"$reprobe_sys/bus/platform/drivers_probe"
PATH="$work/reprobe-noop-bin:$PATH" OMARCHY_SYSFS="$reprobe_sys" bash "$LAYER_SCRIPTS/omarchy-try-reprobe" || fail "omarchy-try-reprobe failed without sound device"
[[ ! -s "$reprobe_sys/bus/platform/drivers_probe" ]] || fail "reprobe must not probe bound or non-audio platform devices: $(cat "$reprobe_sys/bus/platform/drivers_probe")"
echo "ok - omarchy-try-reprobe probes unbound Snapdragon platform sound devices only"

# Unbound PCI, USB, and platform audio/video devices whose drivers were
# blacklisted only in the live installer (e.g. Intel SOF audio, USB Bluetooth,
# qcom_iris) are loaded via `modprobe -qb` before falling back to drivers_probe.
reprobe_mod="$work/sys-modprobe"
mkdir -p \
  "$reprobe_mod/bus/pci/devices/0000:00:1f.3" \
  "$reprobe_mod/bus/pci/devices/0000:00:14.3" \
  "$reprobe_mod/bus/pci/devices/0000:00:02.0/driver" \
  "$reprobe_mod/bus/usb/devices/1-2:1.0" \
  "$reprobe_mod/bus/platform/devices/sound" \
  "$reprobe_mod/bus/platform/devices/aa00000.video-codec" \
  "$reprobe_mod/bus/platform/devices/30000000.remoteproc" \
  "$work/reprobe-mod-bin"
echo "pci:v00008086d0000E428sv00001028sd00000DBAbc04sc03i80" >"$reprobe_mod/bus/pci/devices/0000:00:1f.3/modalias"
echo "pci:v00008086d00002725sv00008086sd00000024bc02sc80i00" >"$reprobe_mod/bus/pci/devices/0000:00:14.3/modalias"
echo "pci:v00008086d0000E400sv00001028sd00000DBAbc03sc00i00" >"$reprobe_mod/bus/pci/devices/0000:00:02.0/modalias"
echo "usb:v8087p0033d0000dcE0dsc01dp01icE0isc01ip01in00" >"$reprobe_mod/bus/usb/devices/1-2:1.0/modalias"
echo "of:NsoundT(null)Cqcom,x1e80100-sndcard" >"$reprobe_mod/bus/platform/devices/sound/modalias"
echo "of:Nvideo-codecT(null)Cqcom,x1e80100-irisCqcom,sm8550-iris" >"$reprobe_mod/bus/platform/devices/aa00000.video-codec/modalias"
echo "of:NremoteprocT(null)Cqcom,x1e80100-pas" >"$reprobe_mod/bus/platform/devices/30000000.remoteproc/modalias"
: >"$reprobe_mod/bus/pci/drivers_probe"
: >"$reprobe_mod/bus/usb/drivers_probe"
: >"$reprobe_mod/bus/platform/drivers_probe"
: >"$work/reprobe-mod-calls"
cat >"$work/reprobe-mod-bin/modprobe" <<'MOCK'
#!/bin/bash
printf '%s\n' "$*" >>"$REPROBE_MOD_LOG"
# Simulate snd_sof_pci_intel_ptl binding 0000:00:1f.3 on load; 0000:00:14.3 stays
# unbound so drivers_probe must still run for it.
if [[ $* == *v00008086d0000E428* ]]; then
  mkdir -p "$OMARCHY_SYSFS/bus/pci/devices/0000:00:1f.3/driver"
fi
MOCK
chmod +x "$work/reprobe-mod-bin/modprobe"
REPROBE_MOD_LOG="$work/reprobe-mod-calls" PATH="$work/reprobe-mod-bin:$PATH" OMARCHY_SYSFS=$reprobe_mod \
  bash "$LAYER_SCRIPTS/omarchy-try-reprobe" || fail "omarchy-try-reprobe with modprobe failed"
grep -Fxq -- "-qb pci:v00008086d0000E428sv00001028sd00000DBAbc04sc03i80" "$work/reprobe-mod-calls" ||
  fail "SOF PCI audio modalias not loaded: $(cat "$work/reprobe-mod-calls")"
grep -Fxq -- "-qb usb:v8087p0033d0000dcE0dsc01dp01icE0isc01ip01in00" "$work/reprobe-mod-calls" ||
  fail "USB Bluetooth modalias not loaded: $(cat "$work/reprobe-mod-calls")"
grep -Fxq -- "-qb of:NsoundT(null)Cqcom,x1e80100-sndcard" "$work/reprobe-mod-calls" ||
  fail "platform sound modalias not loaded: $(cat "$work/reprobe-mod-calls")"
grep -Fxq -- "-qb of:Nvideo-codecT(null)Cqcom,x1e80100-irisCqcom,sm8550-iris" "$work/reprobe-mod-calls" ||
  fail "platform video-codec modalias not loaded: $(cat "$work/reprobe-mod-calls")"
grep -Fq "0000E400" "$work/reprobe-mod-calls" && fail "already-bound PCI device was modprobed"
grep -Fq "remoteproc" "$work/reprobe-mod-calls" && fail "unrelated remoteproc platform device was modprobed"
[[ $(<"$reprobe_mod/bus/pci/drivers_probe") == "0000:00:14.3" ]] ||
  fail "drivers_probe should receive only the still-unbound PCI device: '$(<"$reprobe_mod/bus/pci/drivers_probe")'"
[[ $(<"$reprobe_mod/bus/usb/drivers_probe") == "1-2:1.0" ]] ||
  fail "drivers_probe should receive the still-unbound USB device: '$(<"$reprobe_mod/bus/usb/drivers_probe")'"
# Test remoteproc in isolation so earlier writes cannot mask a spurious probe.
rm -rf "$reprobe_mod/bus/platform/devices/sound" "$reprobe_mod/bus/platform/devices/aa00000.video-codec"
: >"$reprobe_mod/bus/platform/drivers_probe"
: >"$work/reprobe-mod-calls"
REPROBE_MOD_LOG="$work/reprobe-mod-calls" PATH="$work/reprobe-mod-bin:$PATH" OMARCHY_SYSFS=$reprobe_mod \
  bash "$LAYER_SCRIPTS/omarchy-try-reprobe" || fail "omarchy-try-reprobe remoteproc isolation check failed"
[[ ! -s "$reprobe_mod/bus/platform/drivers_probe" ]] ||
  fail "unrelated remoteproc platform device was probed: $(cat "$reprobe_mod/bus/platform/drivers_probe")"
grep -Fq "remoteproc" "$work/reprobe-mod-calls" && fail "unrelated remoteproc platform device was modprobed"
pass "omarchy-try-reprobe loads live-blacklisted PCI, USB, and platform audio/video drivers via modprobe -qb"

# On Apple T2 Macs, the live installer blacklists applesmc because linux-t2's
# copy oopses on pre-T2 Macs. applesmc binds via DMI rather than PCI, so
# omarchy-try-reprobe must load it when a T2 bridge is present and leave it
# untouched on non-T2 (including pre-T2) machines.
grep -Fxq -- "-qb applesmc" "$work/reprobe-mod-calls" &&
  fail "applesmc was modprobed without an Apple T2 bridge: $(cat "$work/reprobe-mod-calls")"
mkdir -p "$reprobe_mod/bus/pci/devices/0000:04:00.1/driver"
echo 0x106b >"$reprobe_mod/bus/pci/devices/0000:04:00.1/vendor"
echo 0x1801 >"$reprobe_mod/bus/pci/devices/0000:04:00.1/device"
: >"$work/reprobe-mod-calls"
REPROBE_MOD_LOG="$work/reprobe-mod-calls" PATH="$work/reprobe-mod-bin:$PATH" OMARCHY_SYSFS=$reprobe_mod \
  bash "$LAYER_SCRIPTS/omarchy-try-reprobe" || fail "omarchy-try-reprobe failed on a T2 bridge"
grep -Fxq -- "-qb applesmc" "$work/reprobe-mod-calls" ||
  fail "applesmc was not modprobed on an Apple T2 Mac: $(cat "$work/reprobe-mod-calls")"
pass "omarchy-try-reprobe loads applesmc on Apple T2 Macs only"

# VirtIO and Hyper-V VMBus GPUs live on /sys/bus/virtio/devices and
# /sys/bus/vmbus/devices. When loading the native KMS driver evicts
# simple-framebuffer, omarchy-try-reprobe settles udev and replays the Try
# starting screen onto tty1 so Hyprland can adopt it without racing udev.
reprobe_gpu="$work/sys-virtio-handover"
mkdir -p \
  "$reprobe_gpu/bus/virtio/devices/virtio0" \
  "$reprobe_gpu/bus/vmbus/devices/vmbus0" \
  "$reprobe_gpu/bus/platform/drivers/simple-framebuffer/simple-framebuffer.0" \
  "$work/reprobe-gpu-bin"
echo "virtio:d00000010v00001AF4" >"$reprobe_gpu/bus/virtio/devices/virtio0/modalias"
echo "vmbus:02780ada77e3ac4a8e770558eb1073f8" >"$reprobe_gpu/bus/vmbus/devices/vmbus0/modalias"
: >"$reprobe_gpu/bus/virtio/drivers_probe"
: >"$reprobe_gpu/bus/vmbus/drivers_probe"
printf 'TRY-SCREEN' >"$work/try-console"
: >"$work/try-tty1"
: >"$work/try-adopt"
: >"$work/reprobe-gpu-calls"
cat >"$work/reprobe-gpu-bin/modprobe" <<'MOCK'
#!/bin/bash
printf 'modprobe %s\n' "$*" >>"$REPROBE_GPU_LOG"
if [[ $* == *virtio:d00000010* ]]; then
  mkdir -p "$OMARCHY_SYSFS/bus/virtio/devices/virtio0/driver"
  rm -rf "$OMARCHY_SYSFS/bus/platform/drivers/simple-framebuffer/simple-framebuffer.0"
elif [[ $* == *vmbus:02780ada* ]]; then
  mkdir -p "$OMARCHY_SYSFS/bus/vmbus/devices/vmbus0/driver"
fi
MOCK
cat >"$work/reprobe-gpu-bin/udevadm" <<'MOCK'
#!/bin/bash
printf 'udevadm %s\n' "$*" >>"$REPROBE_GPU_LOG"
MOCK
cat >"$work/reprobe-gpu-bin/kdmode" <<'MOCK'
#!/bin/bash
printf 'kdmode %s\n' "$*" >>"$REPROBE_GPU_LOG"
MOCK
chmod +x "$work/reprobe-gpu-bin"/*
REPROBE_GPU_LOG="$work/reprobe-gpu-calls" \
  PATH="$work/reprobe-gpu-bin:$PATH" \
  OMARCHY_SYSFS="$reprobe_gpu" \
  OMARCHY_TRY_KDMODE="$work/reprobe-gpu-bin/kdmode" \
  OMARCHY_TRY_CONSOLE="$work/try-console" \
  OMARCHY_TRY_TTY1="$work/try-tty1" \
  OMARCHY_SPLASH_ADOPT="$work/try-adopt" \
  bash "$LAYER_SCRIPTS/omarchy-try-reprobe" || fail "omarchy-try-reprobe virtio handover failed"
grep -Fxq "modprobe -qb virtio:d00000010v00001AF4" "$work/reprobe-gpu-calls" ||
  fail "virtio GPU modalias not loaded: $(cat "$work/reprobe-gpu-calls")"
grep -Fxq "modprobe -qb vmbus:02780ada77e3ac4a8e770558eb1073f8" "$work/reprobe-gpu-calls" ||
  fail "vmbus GPU modalias not loaded: $(cat "$work/reprobe-gpu-calls")"
grep -Fxq "udevadm settle --timeout=10" "$work/reprobe-gpu-calls" ||
  fail "udevadm settle did not run after simple-framebuffer eviction: $(cat "$work/reprobe-gpu-calls")"
grep -Fxq "kdmode $work/try-tty1 text" "$work/reprobe-gpu-calls" ||
  fail "kdmode did not switch tty1 to text to repaint: $(cat "$work/reprobe-gpu-calls")"
grep -Fxq "kdmode $work/try-tty1 graphics" "$work/reprobe-gpu-calls" ||
  fail "kdmode did not return tty1 to graphics: $(cat "$work/reprobe-gpu-calls")"
[[ $(<"$work/try-tty1") == "TRY-SCREEN" ]] ||
  fail "Try starting screen was not replayed onto tty1: '$(<"$work/try-tty1")'"
# A second run (after simple-framebuffer is gone) must not touch tty1.
: >"$work/reprobe-gpu-calls"
REPROBE_GPU_LOG="$work/reprobe-gpu-calls" \
  PATH="$work/reprobe-gpu-bin:$PATH" \
  OMARCHY_SYSFS="$reprobe_gpu" \
  OMARCHY_TRY_KDMODE="$work/reprobe-gpu-bin/kdmode" \
  OMARCHY_TRY_CONSOLE="$work/try-console" \
  OMARCHY_TRY_TTY1="$work/try-tty1" \
  OMARCHY_SPLASH_ADOPT="$work/try-adopt" \
  bash "$LAYER_SCRIPTS/omarchy-try-reprobe" || fail "omarchy-try-reprobe second run failed"
[[ ! -s $work/reprobe-gpu-calls ]] ||
  fail "reprobe touched tty1 or udevadm after simple-framebuffer was already gone: $(cat "$work/reprobe-gpu-calls")"
pass "omarchy-try-reprobe probes virtio devices and replays the Try screen on simpledrm handover"
