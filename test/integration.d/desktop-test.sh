#!/bin/bash
#
# Desktop smoke: after a real first-boot provisioning, prove the graphical
# session comes up and Omarchy's primary keybindings actually drive it --
# launcher surfaces, terminals, tiling, floating, and workspaces -- checked
# through Hyprland's own IPC (hyprctl/jq) rather than screenshots. Ported from
# bin/omarchy-iso-test's shortcut_smoke_phase into the base-image framework so
# it runs per-PR alongside the install matrix.
#
# Runs on the default variant only: desktop behaviour does not vary by disk
# size, encryption, or bootloader, and the smoke is expensive. The universal
# clipboard sub-phase (opens the default browser) runs too.

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

base_image_ready || { echo "No base image; run this through ./test/integration" >&2; exit 1; }

if [[ ${VARIANT:-default} != default ]]; then
  log "Desktop smoke runs on the default variant only; skipping for ${VARIANT:-default}"
  exit 0
fi

# ------------------------------------------------------ session-scoped helpers

# Run a command inside the graphical user's session: export the Wayland and
# Hyprland environment the login session owns, so hyprctl/wl-clipboard talk to
# the running compositor rather than a bare SSH shell.
ssh_session() {
  local command="$1"

  ssh_guest "export XDG_RUNTIME_DIR=/run/user/\$(id -u); \
    export DBUS_SESSION_BUS_ADDRESS=unix:path=\$XDG_RUNTIME_DIR/bus; \
    export LANG=\$(systemctl --user show-environment | sed -n 's/^LANG=//p' | head -1); \
    export LANG=\${LANG:-C.UTF-8}; \
    export HYPRLAND_INSTANCE_SIGNATURE=\$(ls -t \$XDG_RUNTIME_DIR/hypr | head -1); \
    export WAYLAND_DISPLAY=\$(find \$XDG_RUNTIME_DIR -maxdepth 1 -name 'wayland-*' ! -name '*.lock' -printf '%f\\n' | head -1); \
    export OMARCHY_PATH=/usr/share/omarchy; \
    export PATH=\$OMARCHY_PATH/bin:\$PATH; \
    $command" </dev/null
}

# Poll a guest predicate until it holds; records the result as a tap-style
# assertion so it lands in the run tally and in FAILURES (which finish reads).
wait_for_guest_state() {
  local description="$1" timeout="$2"
  shift 2
  local deadline=$((SECONDS + timeout))

  until "$@" >/dev/null 2>&1; do
    if ((SECONDS >= deadline)); then
      printf 'not ok - %s\n' "$description"
      ((FAILURES += 1))
      return 1
    fi
    sleep 1
  done

  printf 'ok - %s\n' "$description"
}

# The browser the installed Omarchy opens links with, read the way its own
# launcher reads it: xdg-settings names the desktop entry, and the entry's
# Exec= names the command. 4.5 ships Chromium and quattro Google Chrome
# (omacom/omarchy#18240), so the test names neither. BROWSER and the
# desktop-specific list route back to omarchy-browser.desktop, which only
# hands links to that launcher, so xdg-settings reads neither. Both browsers
# are Chromium builds: windows and cores still match "chrom", and the profile
# lives under the name omarchy-launch-browser focuses by.
read_default_browser() {
  local answer

  answer=$(ssh_session 'entry=$(env -u BROWSER XDG_CURRENT_DESKTOP= xdg-settings get default-web-browser) &&
    for dir in ~/.local/share /usr/local/share /usr/share; do
      [[ -f $dir/applications/$entry ]] || continue
      printf "%s %s\n" "$entry" "$(sed -n "s/^Exec=\([^ ]*\).*/\1/p" "$dir/applications/$entry" | head -1)"
      break
    done' 2>/dev/null)
  read -r BROWSER_ENTRY BROWSER_COMMAND <<<"$answer"
  BROWSER_NAME=$(basename "${BROWSER_COMMAND:-none}" -stable)
  log "Default browser: ${BROWSER_ENTRY:-none} runs ${BROWSER_COMMAND:-nothing}"
  check "xdg-settings names a default browser and its command" test -n "$BROWSER_COMMAND"
}

guest_layer_present() {
  local namespace="$1"

  ssh_session "hyprctl -j layers | jq -e --arg namespace '$namespace' \
    '[.. | objects | select(.namespace? == \$namespace)] | length > 0'"
}

guest_layer_absent() {
  ! guest_layer_present "$1"
}

# Close every shortcut surface, so one left open by a failed check cannot hold
# the keyboard for the checks after it. The dock's app picker has no hide
# command; its apps command toggles it.
close_shortcut_surfaces() {
  ssh_session 'for plugin in omarchy.menu omarchy.emojis omarchy.clipboard omarchy.audio; do
    omarchy-shell shell hide "$plugin" >/dev/null 2>&1 || true
  done
  if hyprctl -j layers | jq -e '\''[.. | objects | select(.namespace? == "omarchy-dock-apps")] | length > 0'\'' >/dev/null; then
    omarchy-shell omarchy.dock apps >/dev/null 2>&1 || true
  fi' >/dev/null 2>&1 || true
}

cleanup_shortcut_state() {
  close_shortcut_surfaces
  ssh_session 'while read -r address; do
    hyprctl dispatch "hl.dsp.window.close({ window = \"address:$address\" })" >/dev/null 2>&1 ||
      hyprctl dispatch closewindow "address:$address" >/dev/null 2>&1 || true
  done < <(hyprctl -j clients | jq -r '\''.[] | select(.class == "foot") | .address'\'')
  hyprctl dispatch workspace 1 >/dev/null 2>&1 || true' >/dev/null 2>&1 || true
}

verify_surface_shortcut() {
  local name="$1" chord="$2" namespace="$3"

  press "$chord"
  if ! wait_for_guest_state "$name shortcut opens" 15 guest_layer_present "$namespace"; then
    capture_console "failure-shortcut-$name-open"
    close_shortcut_surfaces
    return 1
  fi
  capture_console "success-shortcut-$name"

  press esc
  if ! wait_for_guest_state "$name shortcut surface closes" 15 guest_layer_absent "$namespace"; then
    capture_console "failure-shortcut-$name-close"
    close_shortcut_surfaces
    return 1
  fi
}

verify_desktop_shortcuts() {
  cleanup_shortcut_state

  press meta_l-ret
  if ! wait_for_guest_state "terminal shortcut opens a window" 30 \
    ssh_session "hyprctl -j clients | jq -e '[.[] | select(.class == \"foot\")] | length == 1'"; then
    capture_console "failure-shortcut-terminal-open"
    return 1
  fi

  press meta_l-ret
  if ! wait_for_guest_state "terminal shortcut opens a second window" 30 \
    ssh_session "hyprctl -j clients | jq -e '[.[] | select(.class == \"foot\")] | length == 2'"; then
    capture_console "failure-shortcut-terminal-second-window"
    return 1
  fi
  capture_console "success-shortcut-desktop-01-two-tiled-terminals"

  press meta_l-t
  if ! wait_for_guest_state "floating shortcut floats the active window" 15 \
    ssh_session "hyprctl -j activewindow | jq -e '.class == \"foot\" and .floating == true'"; then
    capture_console "failure-shortcut-window-float"
    return 1
  fi
  capture_console "success-shortcut-desktop-02-floating-terminal"

  press meta_l-t
  if ! wait_for_guest_state "floating shortcut returns the window to tiling" 15 \
    ssh_session "hyprctl -j activewindow | jq -e '.class == \"foot\" and .floating == false'"; then
    capture_console "failure-shortcut-window-retile"
    return 1
  fi

  press meta_l-shift-2
  if ! wait_for_guest_state "move shortcut follows the window to workspace 2" 15 \
    ssh_session "hyprctl -j activeworkspace | jq -e '.id == 2' && \
      hyprctl -j activewindow | jq -e '.class == \"foot\" and .workspace.id == 2'"; then
    capture_console "failure-shortcut-window-workspace-2"
    return 1
  fi
  capture_console "success-shortcut-desktop-03-terminal-on-workspace-2"

  press meta_l-1
  if ! wait_for_guest_state "workspace shortcut returns to workspace 1" 15 \
    ssh_session "hyprctl -j activeworkspace | jq -e '.id == 1'"; then
    capture_console "failure-shortcut-workspace-1"
    return 1
  fi
  capture_console "success-shortcut-desktop-04-workspace-1"

  press meta_l-w
  if ! wait_for_guest_state "close shortcut closes the workspace 1 terminal" 15 \
    ssh_session "hyprctl -j clients | jq -e '[.[] | select(.class == \"foot\")] | length == 1'"; then
    capture_console "failure-shortcut-close-workspace-1"
    return 1
  fi

  press meta_l-2
  if ! wait_for_guest_state "workspace shortcut visits workspace 2" 15 \
    ssh_session "hyprctl -j activeworkspace | jq -e '.id == 2'"; then
    capture_console "failure-shortcut-visit-workspace-2"
    return 1
  fi
  press meta_l-w
  if ! wait_for_guest_state "close shortcut closes the workspace 2 terminal" 15 \
    ssh_session "hyprctl -j clients | jq -e '[.[] | select(.class == \"foot\")] | length == 0'"; then
    capture_console "failure-shortcut-close-workspace-2"
    return 1
  fi
}

verify_universal_clipboard_shortcuts() {
  local copy_token paste_token terminal_token
  copy_token="OmarchyUniversalCopy$(date +%s)"
  paste_token="OmarchyUniversalPaste$(date +%s)"
  terminal_token="OmarchyTerminalPaste$(date +%s)"
  local terminal_result="/tmp/omarchy-universal-terminal-paste"

  cleanup_shortcut_state
  ssh_session "systemd-run --user --quiet --collect --unit=omarchy-browser-smoke-clipboard-\$RANDOM \
    uwsm-app -- '$BROWSER_COMMAND' --new-window about:blank"
  if ! wait_for_guest_state "universal clipboard test opens the default browser" 45 \
    ssh_session "hyprctl -j clients | jq -e '[.[] | select(.class | test(\"(?i)chrom\"))] | length == 1'"; then
    capture_console "failure-shortcut-universal-clipboard-browser"
    return 1
  fi

  press ctrl-l
  type_text "$copy_token"
  press ctrl-a
  press meta_l-c
  if ! wait_for_guest_state "universal copy uses the active GUI application" 15 \
    ssh_session "[[ \$(wl-paste --no-newline) == '$copy_token' ]]"; then
    capture_console "failure-shortcut-universal-copy"
    return 1
  fi

  ssh_session "setsid -f bash -c 'printf \"%s\" \"$paste_token\" | wl-copy' >/dev/null 2>&1"
  if ! wait_for_guest_state "universal paste clipboard is seeded" 15 \
    ssh_session "[[ \$(wl-paste --no-newline) == '$paste_token' ]]"; then
    capture_console "failure-shortcut-universal-paste-seed"
    return 1
  fi
  press ctrl-l
  press meta_l-v
  sleep 1
  press ctrl-a
  press ctrl-c
  if ! wait_for_guest_state "universal paste uses the active GUI application" 15 \
    ssh_session "[[ \$(wl-paste --no-newline) == '$paste_token' ]]"; then
    capture_console "failure-shortcut-universal-paste-gui"
    return 1
  fi
  capture_console "success-shortcut-universal-copy-paste-gui"
  ssh_session 'while read -r address; do
    hyprctl dispatch "hl.dsp.window.close({ window = \"address:$address\" })" >/dev/null 2>&1 ||
      hyprctl dispatch closewindow "address:$address" >/dev/null 2>&1 || true
  done < <(hyprctl -j clients | jq -r '\''.[] | select(.class | test("(?i)chrom")) | .address'\'')' || true

  ssh_session "rm -f '$terminal_result'; \
    setsid -f bash -c 'printf \"%s\" \"$terminal_token\" | wl-copy' >/dev/null 2>&1; \
    setsid -f foot --app-id=foot -e bash -c 'read -r value; printf \"%s\" \"\$value\" > \"$terminal_result\"; sleep 30' >/dev/null 2>&1"
  if ! wait_for_guest_state "terminal paste clipboard is seeded" 15 \
    ssh_session "[[ \$(wl-paste --no-newline) == '$terminal_token' ]]"; then
    capture_console "failure-shortcut-universal-paste-terminal-seed"
    return 1
  fi
  if ! wait_for_guest_state "universal clipboard test opens a terminal" 30 \
    ssh_session "hyprctl -j clients | jq -e '[.[] | select(.class == \"foot\")] | length == 1'"; then
    capture_console "failure-shortcut-universal-clipboard-terminal"
    return 1
  fi

  press meta_l-v
  sleep 1
  press ret
  if ! wait_for_guest_state "universal paste uses the terminal-safe shortcut" 15 \
    ssh_session "[[ \$(cat '$terminal_result' 2>/dev/null) == '$terminal_token' ]]"; then
    capture_console "failure-shortcut-universal-paste-terminal"
    return 1
  fi
  capture_console "success-shortcut-universal-paste-terminal"
  cleanup_shortcut_state
}

shortcut_smoke_phase() {
  log "Exercising primary desktop shortcuts through the VM keyboard"

  local name chord namespace apps_namespace=omarchy-menu
  # Super+Alt+Space opens the dock's app picker since omacom/omarchy#15263
  # and the menu before it. Expect whichever the installed Omarchy binds.
  if ssh_session "grep -q 'omarchy\.dock[ .]apps' /usr/share/omarchy/default/hypr/bindings/utilities.lua"; then
    apps_namespace=omarchy-dock-apps
  fi
  local shortcuts="menu|meta_l-spc|omarchy-menu
apps|meta_l-alt-spc|$apps_namespace
emojis|meta_l-ctrl-e|omarchy-emojis
clipboard|meta_l-ctrl-v|omarchy-clipboard
audio-panel|meta_l-ctrl-a|omarchy-keyboard-panel"

  cleanup_shortcut_state
  while IFS='|' read -r name chord namespace; do
    verify_surface_shortcut "$name" "$chord" "$namespace" || true
  done <<<"$shortcuts"

  verify_desktop_shortcuts || true
  verify_universal_clipboard_shortcuts || true
  cleanup_shortcut_state
}

# ---------------------------------------------------------- browser launches

# The browser the way the session starts it for a link (xdg-open, a login
# flow, a notification): a transient user unit running uwsm-app with a URL,
# on a profile that has never been used. On real hardware that exact launch
# died once with SIGSEGV 2.2 s in, before any window (first boot of a fresh
# install). 24 such launches in VMs were clean, so this guards
# the path rather than reproduces the crash: a window must appear and no
# core may be recorded, each time on a fresh profile.
browser_launch_phase() {
  local launches=${OMARCHY_BROWSER_LAUNCHES:-3} i out failed=0

  # Without a command there is nothing to launch, and the profile path below
  # would be the whole of ~/.config. read_default_browser has failed already.
  [[ -n $BROWSER_COMMAND ]] || return

  for ((i = 1; i <= launches; i++)); do
    out=$(ssh_session "systemctl --user stop 'omarchy-browser-smoke-*' 2>/dev/null; sleep 1; \
      rm -rf ~/.config/$BROWSER_NAME ~/.cache/$BROWSER_NAME; \
      before=\$(coredumpctl list --no-legend 2>/dev/null | grep -c chrom); \
      systemd-run --user --quiet --collect --unit=omarchy-browser-smoke-$i-\$RANDOM uwsm-app -- '$BROWSER_COMMAND' 'https://example.com/?omarchy-smoke=$i'; \
      sleep 9; \
      after=\$(coredumpctl list --no-legend 2>/dev/null | grep -c chrom); \
      windows=\$(hyprctl -j clients | jq '[.[] | select(.class | test(\"(?i)chrom\"))] | length'); \
      echo \"cores \$before->\$after windows \$windows\"" 2>/dev/null)
    echo "    fresh-profile launch $i: ${out:-no answer}"
    [[ $out =~ ^cores\ ([0-9]+)-\>([0-9]+)\ windows\ ([0-9]+)$ ]] &&
      [[ ${BASH_REMATCH[1]} == "${BASH_REMATCH[2]}" && ${BASH_REMATCH[3]} -ge 1 ]] || ((failed += 1))
  done
  check "the default browser opens a link on a fresh profile, $launches times, without a core dump (failed: $failed)" test "$failed" -eq 0
  ssh_session "systemctl --user stop 'omarchy-browser-smoke-*'" >/dev/null 2>&1 || true
}

# ------------------------------------------------------- reaching the desktop

# The base was provisioned at install time (cidata created the owner), so it
# boots straight to a graphical login -- the Omarchy logo over a password field
# -- rendered by a Wayland greeter running as its own user, not the first-boot
# wizard. It can take input once any Wayland compositor is up.
login_ready() {
  ssh_guest "ls /run/user/*/wayland-* >/dev/null 2>&1 \
    || systemctl is-active greetd >/dev/null 2>&1 \
    || pgrep -x Hyprland >/dev/null 2>&1"
}

# Ground truth for when a wait above times out: what is actually running, who is
# logged in, and where the Wayland/Hypr sockets live. Lands in the artifact.
diagnose_login() {
  {
    echo "### ps (user,comm) ###";       ssh_guest "ps -eo user:16,comm --no-headers | sort -u"
    echo "### loginctl ###";             ssh_guest "loginctl list-sessions; echo; loginctl list-users"
    echo "### /run/user ###";            ssh_guest "ls -la /run/user/*/ 2>&1; echo; ls /run/user/*/wayland-* /run/user/*/hypr 2>&1"
    echo "### graphical/greeter units ###"; ssh_guest "systemctl --no-legend --state=running list-units | grep -iE 'greet|display|hypr|seatd|ly|sddm|gdm|uwsm|getty'"
  } >"$RUN_DIR/login-diagnostics.txt" 2>&1 || true
  log "Captured login diagnostics to $RUN_DIR/login-diagnostics.txt"
}

# --- begin desktop startup observer ---
ssh_guest_timed() {
  local secs="$1"
  shift
  timeout --foreground "$secs" ssh -i "$SSH_KEY" -p "$SSH_PORT" "${GUEST_SSH_OPTS[@]}" \
    -o ServerAliveInterval=15 \
    -o ServerAliveCountMax=3 \
    "$GUEST_USER@127.0.0.1" "$@"
}

# Poll inside the guest on /proc/uptime to measure login -> Hyprland,
# visible desktop (bar up, startup cover gone), and first-login settle without
# per-poll SSH jitter. The first login's omarchy-provision-first-run runs beside
# startup and its Superwhisper step (omacom/omarchy#17286) reloads shell plugins,
# dropping open menus; settlement waits for that command to finish and the menu
# ping to answer ok together. Bar visibility and startup-cover exit are required
# for the desktop startup check.
observe_desktop_startup() {
  local t0="${1:-}"
  ssh_guest_timed 270 "LOGIN_T0=${t0@Q} bash -s" <<'GUEST'
set -u
uid=$(id -u)
XDG_RUNTIME_DIR="/run/user/$uid"
DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
OMARCHY_PATH=/usr/share/omarchy
PATH="$OMARCHY_PATH/bin:$PATH"
export XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS OMARCHY_PATH PATH

uptime_now() { local u _; read -r u _ </proc/uptime; printf '%s\n' "$u"; }
delta_s() { awk -v a="$1" -v b="$2" 'BEGIN{d=a-b; if(d<0) d=0; printf "%.3f", d}'; }
hyprlock_absent() { local rc=0; pgrep -x hyprlock >/dev/null 2>&1 || rc=$?; (( rc == 1 )); }

refresh_compositor_env() {
  local sig way
  sig=$(find "$XDG_RUNTIME_DIR/hypr" -mindepth 1 -maxdepth 1 -type d -printf '%T@ %f\n' 2>/dev/null \
    | sort -nr | awk 'NR==1{print $2}' || true)
  [[ -n $sig ]] || return 1
  way=$(find "$XDG_RUNTIME_DIR" -maxdepth 1 -name 'wayland-*' ! -name '*.lock' -printf '%f\n' 2>/dev/null | head -1 || true)
  HYPRLAND_INSTANCE_SIGNATURE="$sig" WAYLAND_DISPLAY="$way" timeout 5 hyprctl -j monitors >/dev/null 2>&1 || return 1
  HYPRLAND_INSTANCE_SIGNATURE="$sig" WAYLAND_DISPLAY="$way"
  export HYPRLAND_INSTANCE_SIGNATURE WAYLAND_DISPLAY
}

# Desktop is visible once startup-cover.qml has exited and every monitor has
# omarchy-bar on level 2 with no omarchy-background overlay cover on level 3
# (covers both still wallpapers and OWE video intros).
desktop_visible() {
  local cover_rc=0 layers
  pgrep -f "[s]tartup-cover.qml" >/dev/null 2>&1 || cover_rc=$?
  (( cover_rc == 1 )) && hyprlock_absent || return 1
  layers=$(timeout 2 hyprctl -j layers 2>/dev/null || true)
  [[ -n $layers ]] && jq -e '
    (to_entries | length > 0) and
    (to_entries | all(
      (.value.levels?."2"? // [] | any(.namespace == "omarchy-bar")) and
      (.value.levels?."3"? // [] | all(.namespace != "omarchy-background"))
    ))
  ' <<<"$layers" >/dev/null 2>&1
}

settled_now() {
  local fr_rc=0
  pgrep -f "[o]marchy-provision-first-run" >/dev/null 2>&1 || fr_rc=$?
  # First run waits for someone to close Welcome. An encrypted install can
  # autologin before SSH is up, so dismiss the tour once it is on screen.
  if (( fr_rc == 0 )) && command -v omarchy-launch-welcome >/dev/null 2>&1 &&
    [[ $(timeout 2 omarchy-shell shell call omarchy.welcome state "" 2>/dev/null) == shown ]]; then
    timeout 2 omarchy-shell -q shell hide omarchy.welcome >/dev/null 2>&1 || true
  fi
  (( fr_rc == 1 )) && command -v "omarchy-provision-first-"run >/dev/null 2>&1 &&
    [[ $(timeout 2 omarchy-shell shell call omarchy.menu ping "" 2>/dev/null || true) == ok ]]
}

t0="${LOGIN_T0:-}"
has_t0=0
[[ $t0 =~ ^[0-9]+(\.[0-9]+)?$ ]] && has_t0=1

hypr_seen=0 unlocked_seen=0 desktop_seen=0 settled_seen=0
t_hypr="" t_desktop="" t_settled=""

vis_file=$(mktemp)
vis_pid=""
stop_vis() {
  if [[ -n $vis_pid ]]; then
    pkill -P "$vis_pid" 2>/dev/null || true
    kill "$vis_pid" 2>/dev/null || true
    wait "$vis_pid" 2>/dev/null || true
    vis_pid=""
  fi
}
cleanup_vis() { stop_vis; rm -f "$vis_file"; }
trap cleanup_vis EXIT

hypr_deadline=$((SECONDS + 90))
unlock_deadline=0
settle_deadline=0

while true; do
  if (( ! hypr_seen )); then
    if refresh_compositor_env; then
      hypr_seen=1
      (( has_t0 )) && t_hypr=$(uptime_now)
      unlock_deadline=$((SECONDS + 30))
    elif (( SECONDS >= hypr_deadline )); then
      break
    fi
  fi

  if (( hypr_seen && ! unlocked_seen )); then
    if hyprlock_absent; then
      unlocked_seen=1
      settle_deadline=$((SECONDS + 120))
      (
        vis_stop=0
        trap 'vis_stop=1' TERM
        while (( ! vis_stop )); do
          if desktop_visible; then
            uptime_now >"$vis_file"
            exit 0
          fi
          (( vis_stop )) || sleep 0.25
        done
      ) >/dev/null 2>&1 &
      vis_pid=$!
    elif (( SECONDS >= unlock_deadline )); then
      break
    fi
  fi

  if (( unlocked_seen )); then
    if settled_now; then
      settled_seen=1
      (( has_t0 )) && t_settled=$(uptime_now)
      break
    fi
    if (( SECONDS >= settle_deadline )); then
      break
    fi
  fi
  sleep 0.25
done

if (( settled_seen )) && [[ -n $vis_pid && ! -s $vis_file ]]; then
  vis_wait=$((SECONDS + 10))
  while [[ ! -s $vis_file ]] && kill -0 "$vis_pid" 2>/dev/null && (( SECONDS < vis_wait )); do
    sleep 0.1
  done
fi
stop_vis
if [[ -s $vis_file ]]; then
  cand=$(<"$vis_file")
  if [[ $cand =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    desktop_seen=1
    (( has_t0 )) && t_desktop="$cand"
  fi
fi

printf 'hypr_seen=%d\nunlocked_seen=%d\ndesktop_seen=%d\nsettled_seen=%d\n' \
  "$hypr_seen" "$unlocked_seen" "$desktop_seen" "$settled_seen"
printf 'hypr=%s\ndesktop=%s\nsettled=%s\n' \
  "${t_hypr:+$(delta_s "$t_hypr" "$t0")}" \
  "${t_desktop:+$(delta_s "$t_desktop" "$t0")}" \
  "${t_settled:+$(delta_s "$t_settled" "$t0")}"
GUEST
}

is_num() { [[ ${1:-} =~ ^[0-9]+(\.[0-9]+)?$ ]]; }

check_desktop_startup() {
  local obs_rc="$1" raw="$2"
  local hypr_seen="0" unlocked_seen="0" desktop_seen="0" settled_seen="0"
  local hypr="" desktop="" settled="" line
  while IFS= read -r line; do
    case "$line" in
      hypr_seen=*)     hypr_seen="${line#hypr_seen=}" ;;
      unlocked_seen=*) unlocked_seen="${line#unlocked_seen=}" ;;
      desktop_seen=*)  desktop_seen="${line#desktop_seen=}" ;;
      settled_seen=*)  settled_seen="${line#settled_seen=}" ;;
      hypr=*)          hypr="${line#hypr=}" ;;
      desktop=*)       desktop="${line#desktop=}" ;;
      settled=*)       settled="${line#settled=}" ;;
    esac
  done <<<"$raw"

  is_num "$hypr" || hypr=""
  is_num "$desktop" || desktop=""
  is_num "$settled" || settled=""

  if [[ -n $hypr || -n $desktop || -n $settled ]]; then
    if ! jq -n --arg h "$hypr" --arg d "$desktop" --arg s "$settled" '{
      login_to_hyprland_s: ($h | if . == "" then null else tonumber end),
      login_to_desktop_s: ($d | if . == "" then null else tonumber end),
      login_to_settled_s: ($s | if . == "" then null else tonumber end)
    }' >"$RUN_DIR/desktop-timing.json"; then
      rm -f "$RUN_DIR/desktop-timing.json"
      printf 'not ok - %s\n' "wrote desktop-timing.json"
      ((FAILURES += 1)); return 1
    fi
    log "Desktop startup: hyprland=${hypr:-?}s desktop=${desktop:-?}s settled=${settled:-?}s"
  fi

  if [[ $obs_rc != 0 ]]; then
    printf 'not ok - %s\n' "the desktop startup observer exited cleanly (rc=$obs_rc)"
    ((FAILURES += 1)); diagnose_login; return 1
  fi
  if [[ $hypr_seen == 1 ]]; then
    printf 'ok - %s\n' "the owner logs in to a Hyprland session"
  else
    printf 'not ok - %s\n' "the owner logs in to a Hyprland session"
    ((FAILURES += 1)); diagnose_login; return 1
  fi
  if [[ $unlocked_seen == 1 ]]; then
    printf 'ok - %s\n' "the session unlocks for the owner"
  else
    printf 'not ok - %s\n' "the session unlocks for the owner"
    ((FAILURES += 1)); return 1
  fi
  local failed=0
  if [[ $desktop_seen == 1 ]]; then
    printf 'ok - %s\n' "the desktop bar is visible and the startup cover is gone"
  else
    printf 'not ok - %s\n' "the desktop bar is visible and the startup cover is gone"
    ((FAILURES += 1))
    failed=1
    capture_console "failure-desktop-visible"
    ssh_guest_timed 15 'pgrep -af "[s]tartup-cover.qml|[h]yprlock"; timeout 5 hyprctl -i 0 -j layers' \
      </dev/null >"$RUN_DIR/desktop-visible.txt" 2>&1 || true
  fi
  if [[ $settled_seen == 1 ]]; then
    printf 'ok - %s\n' "the desktop settles after the first login's setup"
  else
    printf 'not ok - %s\n' "the desktop settles after the first login's setup"
    ((FAILURES += 1))
    failed=1
    capture_console "failure-desktop-settle"
    ssh_guest "cat ~/.local/state/omarchy/first-run.log" >"$RUN_DIR/first-run.txt" 2>&1 || true
    ssh_session 'pgrep -af "[o]marchy-provision-first-run"; omarchy-shell shell call omarchy.menu ping ""' \
      >"$RUN_DIR/desktop-settle.txt" 2>&1 || true
    ssh_sudo 'journalctl -b -t omarchy-shell --no-pager' >>"$RUN_DIR/desktop-settle.txt" 2>&1 || true
  fi
  (( failed == 0 ))
}
# --- end desktop startup observer ---

reach_desktop() {
  log "Booting the installed system and logging the owner in"
  start_vm_from_base

  if wait_for_ssh "$BOOT_TIMEOUT"; then
    printf 'ok - %s\n' "the installed system boots and answers SSH"
  else
    printf 'not ok - %s\n' "the installed system boots and answers SSH"
    ((FAILURES += 1))
    return 1
  fi
  if ! wait_for_guest_state "the graphical login is ready" 300 login_ready; then
    diagnose_login
    return 1
  fi

  sleep 3
  type_text "$GUEST_PASSWORD"
  # Capture the login screen before submitting so the 1s screenshot sleep never
  # delays the post-submit observer below.
  capture_console "success-desktop-00-login"
  local login_t0=""
  login_t0=$(ssh_guest_timed 10 'cut -d" " -f1 /proc/uptime' 2>/dev/null | tr -dc '0-9.' || true)
  [[ -n $login_t0 ]] || log "Warning: could not read guest uptime before login; skipping desktop timing"
  press ret

  local timing_out="" obs_rc=0
  timing_out=$(observe_desktop_startup "$login_t0") || obs_rc=$?
  if (( obs_rc == 255 )); then
    log "Warning: desktop startup observer lost SSH (rc=255); retrying readiness check without timing"
    sleep 2
    obs_rc=0
    timing_out=$(observe_desktop_startup "") || obs_rc=$?
  fi
  if ! check_desktop_startup "$obs_rc" "$timing_out"; then
    return 1
  fi
  capture_console "success-desktop-01-session"
}

# ---------------------------------------------------------------------- main

if reach_desktop; then
  read_default_browser
  shortcut_smoke_phase
  browser_launch_phase
fi
finish
