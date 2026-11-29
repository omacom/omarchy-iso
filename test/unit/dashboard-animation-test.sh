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
elif sed -n "${handoff_start},${handoff_end}p" "$CONFIGURATOR" \
  | grep -Eq '^[[:space:]]*(command[[:space:]]+)?clear([[:space:]]|$)'; then
  echo "FAIL: configurator still clears unconditionally in dashboard handoff block"
  fails=1
else
  echo "ok: configurator does not clear into a blank screen before dashboard handoff"
fi

# 6. set_now parses /proc/uptime centiseconds (incl. 08/09 and 99->00 rollover)
#    and install_progress tracks sub-second ticks, post-UKI bands, and slow paths.
progress_probe=$(
  INSTALLER_I18N="$ROOT/configs/airootfs/usr/share/omarchy-iso/i18n.sh" \
    OMARCHY_DASHBOARD_TTY=/dev/null \
    OMARCHY_PATH="$BOX/omarchy" \
    PROGRESS_ICON="$BOX/progress-icon.sh" \
    OMARCHY_UPTIME_FILE="$BOX/uptime" \
    bash -c '
      source "$1" "$2" "$3" -- true
      # Exercise set_now parser directly on 08, 09, 99 -> 100 rollover
      printf "0.08 0.00\n" >"$OMARCHY_UPTIME_FILE"; set_now; cs_08=$NOW_CS; s_08=$NOW
      printf "0.09 0.00\n" >"$OMARCHY_UPTIME_FILE"; set_now; cs_09=$NOW_CS
      printf "99.99 0.00\n" >"$OMARCHY_UPTIME_FILE"; set_now; cs_99=$NOW_CS
      printf "100.00 0.00\n" >"$OMARCHY_UPTIME_FILE"; set_now; cs_100=$NOW_CS; s_100=$NOW

      # Before state.json exists: advances within 0.40 s using real set_now
      rm -f "$STATE_FILE"
      DASH_T0=$NOW PHASE_T0_CS=$NOW_CS
      install_progress; p0=$PROGRESS_PM
      printf "100.40 0.00\n" >"$OMARCHY_UPTIME_FILE"; set_now
      install_progress; p1=$PROGRESS_PM

      # Slow no-signal install (sync LUKS / dd fallback) still advances past 6 s
      printf "{\"current_phase\":\"Installing Arch + Omarchy\",\"target\":\"%s/mnt\"}\n" "$4" >"$STATE_FILE"
      printf "200.00 0.00\n" >"$OMARCHY_UPTIME_FILE"; set_now; install_progress
      printf "206.00 0.00\n" >"$OMARCHY_UPTIME_FILE"; set_now; install_progress; p_inst6=$PROGRESS_PM
      printf "210.00 0.00\n" >"$OMARCHY_UPTIME_FILE"; set_now; install_progress; p_inst10=$PROGRESS_PM

      # Installing Arch + Omarchy with phase_progress=1.0 reaches >= 790
      printf "{\"current_phase\":\"Installing Arch + Omarchy\",\"phase_progress\":1.0,\"target\":\"%s/mnt\"}\n" "$4" >"$STATE_FILE"
      printf "211.00 0.00\n" >"$OMARCHY_UPTIME_FILE"; set_now
      install_progress; p_img=$PROGRESS_PM

      # Configuring system advances on 0.50 s tick AND keeps moving for slow DKMS (6s -> 15s)
      printf "{\"current_phase\":\"Configuring system\",\"target\":\"%s/mnt\"}\n" "$4" >"$STATE_FILE"
      printf "300.00 0.00\n" >"$OMARCHY_UPTIME_FILE"; set_now; install_progress; p_cfg0=$PROGRESS_PM
      printf "300.50 0.00\n" >"$OMARCHY_UPTIME_FILE"; set_now; install_progress; p_cfg1=$PROGRESS_PM
      printf "306.00 0.00\n" >"$OMARCHY_UPTIME_FILE"; set_now; install_progress; p_cfg6=$PROGRESS_PM
      printf "315.00 0.00\n" >"$OMARCHY_UPTIME_FILE"; set_now; install_progress; p_cfg15=$PROGRESS_PM

      # Finalizing boot and user starts >= 920, advances across slow builds (2s -> 6s), caps <= 979
      printf "{\"current_phase\":\"Finalizing boot and user\",\"target\":\"%s/mnt\"}\n" "$4" >"$STATE_FILE"
      printf "400.00 0.00\n" >"$OMARCHY_UPTIME_FILE"; set_now; install_progress; p_fin0=$PROGRESS_PM
      printf "402.00 0.00\n" >"$OMARCHY_UPTIME_FILE"; set_now; install_progress; p_fin2=$PROGRESS_PM
      printf "406.00 0.00\n" >"$OMARCHY_UPTIME_FILE"; set_now; install_progress; p_fin6=$PROGRESS_PM
      printf "1400.00 0.00\n" >"$OMARCHY_UPTIME_FILE"; set_now; install_progress; p_fin_cap=$PROGRESS_PM

      printf "%s %s %s %s %s %s %s %s %s %s %s %s %s %s %s %s %s %s %s\n" \
        "$s_08" "$cs_08" "$cs_09" "$cs_99" "$s_100" "$cs_100" \
        "$p0" "$p1" "$p_inst6" "$p_inst10" "$p_img" \
        "$p_cfg0" "$p_cfg1" "$p_cfg6" "$p_cfg15" \
        "$p_fin0" "$p_fin2" "$p_fin6" "$p_fin_cap"
    ' _ "$BOX/defs.sh" "$BOX/install.log" "$BOX/missing-state.json" "$BOX"
) || { echo "FAIL: progress_probe exited non-zero"; fails=1; progress_probe=""; }
if [[ -n $progress_probe ]]; then
  read -r s_08 cs_08 cs_09 cs_99 s_100 cs_100 p0 p1 p_inst6 p_inst10 p_img p_cfg0 p_cfg1 p_cfg6 p_cfg15 p_fin0 p_fin2 p_fin6 p_fin_cap <<<"$progress_probe"
  check "set_now parses 0.08/0.09/99.99/100.00 without octal bugs" "0 8 9 9999 100 10000" "$s_08 $cs_08 $cs_09 $cs_99 $s_100 $cs_100"
  if (( p1 > p0 )); then
    echo "ok: progress advances before state.json exists ($p0 -> $p1 in 0.40s)"
  else
    echo "FAIL: progress stalled before state.json exists ($p0 -> $p1 in 0.40s)"
    fails=1
  fi
  if (( p_inst10 > p_inst6 )); then
    echo "ok: no-signal Installing advances past 6 s ($p_inst6 -> $p_inst10)"
  else
    echo "FAIL: no-signal Installing stalled before 10 s ($p_inst6 -> $p_inst10)"
    fails=1
  fi
  if (( p_img >= 790 )); then
    echo "ok: Installing Arch + Omarchy reaches >= 790 on image completion ($p_img)"
  else
    echo "FAIL: Installing Arch + Omarchy ceiling too low ($p_img < 790)"
    fails=1
  fi
  if (( p_cfg1 > p_cfg0 && p_cfg15 > p_cfg6 && p_cfg15 < 910 )); then
    echo "ok: Configuring system advances on 0.50s tick and slow DKMS ($p_cfg0 -> $p_cfg1, 6s..15s: $p_cfg6 -> $p_cfg15)"
  else
    echo "FAIL: Configuring system curve regressed ($p_cfg0 -> $p_cfg1, 6s..15s: $p_cfg6 -> $p_cfg15)"
    fails=1
  fi
  if (( p_fin0 >= 920 && p_fin2 < 955 && p_fin6 > p_fin2 && p_fin_cap <= 979 )); then
    echo "ok: Finalizing boot and user enters >= 920, stays smooth on slow builds, caps <= 979 ($p_fin0 -> $p_fin2 -> $p_fin6 -> $p_fin_cap)"
  else
    echo "FAIL: Finalizing boot and user curve misaligned ($p_fin0 -> $p_fin2 -> $p_fin6 -> $p_fin_cap)"
    fails=1
  fi
fi

if (( fails )); then
  echo "dashboard animation test: FAILED"
  exit 1
fi
echo "dashboard animation test: PASSED"
