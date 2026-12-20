#!/bin/bash
#
# Verify that the install dashboard stays tight to the real install:
# - polls state.json at 5 Hz so fast installs track 1:1
# - skips the redundant sleep 0.4 before release_target on direct installs
# - runs ttfx laseretch at a crisp frame rate (>= 500 fps)
# - reads explicit monotonic duration when present

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
DASHBOARD="$ROOT/configs/airootfs/usr/local/bin/omarchy-install-dashboard"

fails=0
check() {
  local desc=$1 want=$2 got=$3
  if [[ $got != "$want" ]]; then
    echo "FAIL: $desc (want '$want', got '$got')"; fails=1; return
  fi
  echo "ok: $desc"
}

BOX=$(mktemp -d)
trap 'rm -rf "$BOX"' EXIT
mkdir -p "$BOX/bin" "$BOX/omarchy"
printf 'OMARCHY\n' >"$BOX/omarchy/logo.txt"
printf '{"target": "%s/mnt", "started_at": 100.0, "finished_at": 103.67, "duration": 3.67}\n' "$BOX" >"$BOX/state.json"

cat >"$BOX/bin/sleep" <<'STUB'
#!/bin/bash
echo "sleep $*" >>"$BOX/events"
STUB
cat >"$BOX/bin/omarchy-release-install-target" <<'STUB'
#!/bin/bash
echo "release_target" >>"$BOX/events"
exit 0
STUB
cat >"$BOX/bin/ttfx" <<'STUB'
#!/bin/bash
echo "ttfx $*" >>"$BOX/events"
exit 0
STUB
cat >"$BOX/bin/gum" <<'STUB'
#!/bin/bash
exit 0
STUB
cat >"$BOX/bin/systemctl" <<'STUB'
#!/bin/bash
exit 0
STUB
cat >"$BOX/bin/mountpoint" <<'STUB'
#!/bin/bash
exit 1
STUB
chmod +x "$BOX"/bin/*

cat >"$BOX/progress-icon.sh" <<'STUB'
progress_icon_layout() { echo "layout" >>"$BOX/events"; }
progress_icon_static() { echo "static" >>"$BOX/events"; }
progress_icon_frame() { echo "frame $1" >>"$BOX/events"; }
progress_icon_finish() { echo "finish" >>"$BOX/events"; }
STUB

: >"$BOX/events"
: >"$BOX/tty.out"
rm -f "$BOX/tty.fifo"
mkfifo "$BOX/tty.fifo"
cat <"$BOX/tty.fifo" >>"$BOX/tty.out" &
reader=$!
(
  export BOX
  PATH="$BOX/bin:$PATH"
  exec 9>"$BOX/tty.fifo"
  INSTALLER_I18N="$ROOT/configs/airootfs/usr/share/omarchy-iso/i18n.sh" \
    OMARCHY_DASHBOARD_TTY="$BOX/tty.fifo" \
    OMARCHY_PATH="$BOX/omarchy" \
    PROGRESS_ICON="$BOX/progress-icon.sh" \
    OMARCHY_UI_INTERACTIVE=no \
    OMARCHY_UI_AUTO_REBOOT=no \
    "$DASHBOARD" "$BOX/install.log" "$BOX/state.json" -- true
)
wait "$reader"

# 1. Direct install must not sleep 0.4 between progress_icon_finish and release_target.
between=$(awk '/^finish$/{flag=1; next} /^release_target$/{flag=0} flag' "$BOX/events")
check "no sleep between progress_icon_finish and release_target on direct install" "" "$between"

# 2. ttfx laseretch frame-rate should be >= 500 fps.
fps=$(awk '/^ttfx .*laseretch/ { for (i=1; i<=NF; i++) if ($i=="--frame-rate") print $(i+1) }' "$BOX/events" | tail -n1)
if [[ -n $fps ]] && (( fps >= 500 )); then
  echo "ok: ttfx laseretch runs at >= 500 fps ($fps)"
else
  echo "FAIL: ttfx laseretch frame-rate too slow (got '${fps:-missing}')"
  fails=1
fi

# 3. Poll cadence: update_progress runs at least every 2 frames (5 Hz), not every 5 frames (2 Hz).
if grep -Eq '\(\( frame % 2 == 0 \)\)[[:space:]]*&&[[:space:]]*update_progress' "$DASHBOARD"; then
  echo "ok: dashboard polls state.json at 5 Hz (every 2 frames)"
else
  echo "FAIL: dashboard still polls state.json slower than 5 Hz"
  fails=1
fi

# 4. install_duration prefers explicit monotonic duration when present.
awk '/^\[\[ -e \$TTY_PATH \]\] \|\| exit 2$/ { exit } { print }' "$DASHBOARD" >"$BOX/defs.sh"
printf '{"started_at": 100.0, "finished_at": 3703.67, "duration": 3.67}\n' >"$BOX/skew.json"
got_dur=$(
  INSTALLER_I18N="$ROOT/configs/airootfs/usr/share/omarchy-iso/i18n.sh" \
    OMARCHY_DASHBOARD_TTY=/dev/null \
    OMARCHY_PATH="$BOX/omarchy" \
    PROGRESS_ICON="$BOX/progress-icon.sh" \
    bash -c 'source "$1" "$2" "$3" -- true; install_duration' _ "$BOX/defs.sh" "$BOX/install.log" "$BOX/skew.json"
)
check "install_duration uses monotonic duration field when present" "3.67s" "$got_dur"


# 5. Configurator must not clear the screen unconditionally between
#    select_installation and write_user_files (progress_icon_static clears).
CONFIGURATOR="$ROOT/configs/airootfs/root/configurator"
[[ -r $CONFIGURATOR ]] || { echo "FAIL: missing $CONFIGURATOR"; fails=1; }
handoff_start=$(grep -n '^[[:space:]]*select_installation$' "$CONFIGURATOR" | tail -n1 | cut -d: -f1 || true)
handoff_end=$(grep -n '^write_user_files$' "$CONFIGURATOR" | head -n1 | cut -d: -f1 || true)
if [[ -z $handoff_start || -z $handoff_end ]] || (( handoff_start >= handoff_end )); then
  echo "FAIL: configurator handoff block (select_installation..write_user_files) not found"
  fails=1
elif grep -Eq '^[[:space:]]*(command[[:space:]]+)?clear([[:space:]]|$)' \
  < <(sed -n "${handoff_start},${handoff_end}p" "$CONFIGURATOR"); then
  echo "FAIL: configurator still clears unconditionally in dashboard handoff block"
  fails=1
else
  echo "ok: configurator does not clear into a blank screen before dashboard handoff"
fi

# 6. set_now parses /proc/uptime centiseconds (incl. 08/09 and 99->00 rollover)
#    and install_progress tracks sub-second ticks, post-UKI bands, and slow paths.
if ! INSTALLER_I18N="$ROOT/configs/airootfs/usr/share/omarchy-iso/i18n.sh" \
  OMARCHY_DASHBOARD_TTY=/dev/null \
  OMARCHY_PATH="$BOX/omarchy" \
  PROGRESS_ICON="$BOX/progress-icon.sh" \
  OMARCHY_UPTIME_FILE="$BOX/uptime" \
  bash -euo pipefail -c '
    source "$1" "$2" "$3" -- true
    tick() { printf "%s 0.00\n" "$1" >"$OMARCHY_UPTIME_FILE"; set_now; }
    set_phase() {
      if [[ -n ${2:-} ]]; then
        printf "{\"current_phase\":\"%s\",\"phase_progress\":%s,\"target\":\"%s/mnt\"}\n" "$1" "$2" "$BOX_DIR" >"$STATE_FILE"
      else
        printf "{\"current_phase\":\"%s\",\"target\":\"%s/mnt\"}\n" "$1" "$BOX_DIR" >"$STATE_FILE"
      fi
    }
    assert() {
      local desc=$1 expr=$2
      if (( expr )); then echo "ok: $desc"; else echo "FAIL: $desc"; exit 1; fi
    }
    BOX_DIR=$4

    tick 0.08; assert "set_now 0.08 -> 0s/8cs" "NOW == 0 && NOW_CS == 8"
    tick 0.09; assert "set_now 0.09 -> 9cs" "NOW_CS == 9"
    tick 99.99; assert "set_now 99.99 -> 9999cs" "NOW_CS == 9999"
    tick 100.00; assert "set_now 100.00 -> 100s/10000cs" "NOW == 100 && NOW_CS == 10000"

    rm -f "$STATE_FILE"; DASH_T0=$NOW PHASE_T0_CS=$NOW_CS
    install_progress; p0=$PROGRESS_PM
    tick 100.40; install_progress
    assert "progress advances before state.json exists ($p0 -> $PROGRESS_PM)" "PROGRESS_PM > p0"

    set_phase "Installing Arch + Omarchy"
    tick 200.00; install_progress
    tick 206.00; install_progress; p6=$PROGRESS_PM
    tick 210.00; install_progress
    assert "no-signal Installing advances past 6s ($p6 -> $PROGRESS_PM)" "PROGRESS_PM > p6"

    set_phase "Installing Arch + Omarchy" 1.0
    tick 211.00; install_progress
    assert "Installing reaches >= 790 on image completion ($PROGRESS_PM)" "PROGRESS_PM >= 790"

    set_phase "Configuring system"
    tick 300.00; install_progress; c0=$PROGRESS_PM
    tick 300.50; install_progress; c1=$PROGRESS_PM
    tick 306.00; install_progress; c6=$PROGRESS_PM
    tick 315.00; install_progress
    assert "Configuring advances on 0.5s tick and slow DKMS ($c0->$c1, 6s..15s $c6->$PROGRESS_PM)" \
      "c1 > c0 && PROGRESS_PM > c6 && PROGRESS_PM < 910"

    set_phase "Finalizing boot and user"
    tick 400.00; install_progress; f0=$PROGRESS_PM
    tick 402.00; install_progress; f2=$PROGRESS_PM
    tick 406.00; install_progress; f6=$PROGRESS_PM
    tick 1400.00; install_progress
    assert "Finalizing enters >= 920, stays smooth, caps <= 979 ($f0->$f2->$f6->$PROGRESS_PM)" \
      "f0 >= 920 && f2 < 955 && f6 > f2 && PROGRESS_PM <= 979"
  ' _ "$BOX/defs.sh" "$BOX/install.log" "$BOX/missing-state.json" "$BOX"; then
  fails=1
fi
if (( fails )); then
  echo "dashboard animation test: FAILED"
  exit 1
fi
echo "dashboard animation test: PASSED"
