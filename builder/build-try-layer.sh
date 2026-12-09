#!/bin/bash
#
# Build the Try layer: what turns the root image into a live Omarchy session
# when the installer soft-reboots into it for Try Omarchy
# (configs/airootfs/usr/local/bin/omarchy-try). The image itself stays
# exactly the bytes an install writes; this layer goes on top of it,
# read-only, under a tmpfs.
#
# Usage: build-try-layer.sh <image root> <output.sfs> [channel] [pacman.conf]
#
#   image root   The image's subvolume, mounted (build-root-image.sh's $root).
#   output.sfs   Where to write the layer.
#   channel      The pacman channel of the session: stable (default), rc, edge.
#   pacman.conf  The image's offline repository: with it, the driver layers
#                are built next to output.sfs as well (see the end).
#
# It runs, once, the parts of an install that a live session needs, against an
# overlay of the image, and keeps the overlay's upper directory:
#
#   - user omarchy with no password, sudo without one, greetd logging it in;
#   - omarchy-provision-user for it, as the installer runs it;
#   - the services an installed system enables for its desktop and network;
#   - pacman as an install leaves it: the channel's repositories and mirrors,
#     and a keyring of the session's own, made at boot;
#   - nothing that touches a disk: no Snapper or Limine timers, no mdraid or
#     LVM autoassembly, no automount of other disks.
#
# Needs a privileged environment: an overlay mount and arch-chroot.

set -euo pipefail

image_root="${1:-}"
output="${2:-}"
channel="${3:-stable}"
pacman_conf="${4:-}"
if [[ -z $image_root || -z $output ]]; then
  echo "Usage: build-try-layer.sh <image root> <output.sfs> [channel] [pacman.conf]" >&2
  exit 1
fi
case $channel in
stable | rc | edge) ;;
*)
  echo "build-try-layer.sh: unknown channel '$channel'" >&2
  exit 1
  ;;
esac

TRY_USER=omarchy
# The scripts the layer's own units run (builder/try-layer/).
scripts=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/try-layer

work=$(mktemp -d /tmp/omarchy-try-layer.XXXXXX)
upper="$work/upper"
merged="$work/merged"

try_bg_pids=()
stop_pid_tree() {
  local pid=$1 child
  for child in $(pgrep -P "$pid" 2>/dev/null || true); do
    stop_pid_tree "$child"
  done
  kill -TERM "$pid" 2>/dev/null || true
}
cleanup() {
  local status=$? pid
  set +e
  if (( ${#try_bg_pids[@]} > 0 )); then
    for pid in "${try_bg_pids[@]}"; do
      stop_pid_tree "$pid"
    done
    wait "${try_bg_pids[@]}" 2>/dev/null || true
  fi
  if mountpoint -q "$work" 2>/dev/null; then
    umount -R "$work" || { sleep 0.2; umount -R "$work" || { echo "WARNING: $work is still mounted; leaving it" >&2; return $status; }; }
  fi
  rm -rf "$work"
  return $status
}
trap cleanup EXIT
trap 'exit 143' TERM INT

# On a tmpfs of its own: overlayfs refuses an upper directory on another
# overlay, which is what /tmp is inside the build container.
mount -t tmpfs -o mode=0755 omarchy-try-layer "$work"
mkdir -p "$upper" "$work/work" "$merged"

# index, metacopy and redirect_dir off: the upper directory then holds plain
# files and whiteouts only, nothing that refers back to this particular lower
# layer, so it stays valid when it is mounted over the image again at boot.
mount -t overlay try-layer \
  -o "lowerdir=$image_root,upperdir=$upper,workdir=$work/work,index=off,metacopy=off,redirect_dir=off" \
  "$merged"

in_try() {
  # Avoid ~27 arch-chroot mount/unmount cycles for offline unit enable/disable/mask.
  if [[ ${1:-} == systemctl ]] && command -v systemctl >/dev/null 2>&1; then
    shift
    systemctl --root="$merged" "$@"
    return
  fi
  arch-chroot "$merged" "$@"
}

# The image carries no /etc/.updated (the installer stamps the installed
# system), so systemd's ConditionNeedsUpdate= units would run at every Try
# boot: ldconfig alone took 3.7 s from a USB stick on an MSI Z690, all of it
# before sysinit.target. Pacman and its hooks did their work when the
# packages went in; stamp each layer as the installer and the live system
# (customize_airootfs.sh) do.
mark_updated() {
  if [[ -n ${SOURCE_DATE_EPOCH:-} ]]; then
    touch -m -d "@$SOURCE_DATE_EPOCH" "$1/usr"
  fi
  arch-chroot "$1" /usr/lib/systemd/systemd-update-done
}

# The user. passwd -d: no password, as most live sessions have; the
# session's sudo needs none either.
in_try useradd -m -G wheel -s /bin/bash "$TRY_USER"
in_try passwd -d "$TRY_USER" >/dev/null
install -d -m 0750 "$merged/etc/sudoers.d"
# Omarchy's bar shows passwordless sudo as a warning (omarchy-sudo-passwordless
# --active asks sudo whether its own __status runs without authentication),
# and it is no warning here: the user has no password. sudo takes the last
# rule that matches, so that one command needs a password; every other runs
# without one.
printf '%s ALL=(ALL:ALL) NOPASSWD: ALL\n%s ALL=(ALL:ALL) PASSWD: /usr/bin/omarchy-sudo-passwordless\n' \
  "$TRY_USER" "$TRY_USER" >"$merged/etc/sudoers.d/10-omarchy-try"
chmod 0440 "$merged/etc/sudoers.d/10-omarchy-try"

# The user's desktop, as the installer's run_chroot_finalizer makes it
# (orchestrator/phases_impl.py), offline as there. A runtime from before
# Omarchy installed Node lazily unpacks the ISO's bundled Node tarball while
# it does: the installer binds /opt/packages into the target for it
# (_prepare_target_setup), and so does this, for the run only.
#
# Isolate from the build host's hardware: omarchy-provision-user prepends
# $OMARCHY_PATH/bin to PATH and runs install/user/all.sh hardware tweaks
# (vm-no-animations, asus, dell, framework, fix-nouveau-cursor), and
# post-install/pacman.sh checks host platform/PCI. Bind-mount stub scripts
# directly over the real detector files in $merged (outside $merged so nothing
# leaks into $upper; check both /usr/bin and /usr/share/omarchy/bin without
# following absolute chroot symlinks) so building inside a CI VM or on a laptop
# never bakes host-specific toggles (like no-animations.lua) into Try.
host_stubs="$work/host-stubs"
mkdir -p "$host_stubs"
bound_stubs=()
bind_host_stub() {
  local stub=$1 cmd=$2 target
  for target in "$merged/usr/bin/$cmd" "$merged/usr/share/omarchy/bin/$cmd"; do
    if [[ -f $target && ! -L $target ]]; then
      mount --bind "$stub" "$target"
      bound_stubs+=("$target")
    fi
  done
}
for hw_cmd in omarchy-hw-vm omarchy-hw-asus-rog omarchy-hw-match omarchy-hw-pci; do
  printf '#!/bin/sh\nexit 1\n' >"$host_stubs/$hw_cmd"
  chmod 0755 "$host_stubs/$hw_cmd"
  bind_host_stub "$host_stubs/$hw_cmd" "$hw_cmd"
done
for noop_cmd in lspci pactl; do
  printf '#!/bin/sh\nexit 0\n' >"$host_stubs/$noop_cmd"
  chmod 0755 "$host_stubs/$noop_cmd"
  bind_host_stub "$host_stubs/$noop_cmd" "$noop_cmd"
done

node_dir=${OMARCHY_TRY_NODE_DIR:-}
if [[ -d $node_dir ]]; then
  mkdir -p "$merged/opt/packages"
  mount --bind "$node_dir" "$merged/opt/packages"
fi
in_try runuser -u "$TRY_USER" -- env \
  HOME="/home/$TRY_USER" USER="$TRY_USER" LOGNAME="$TRY_USER" \
  OMARCHY_PATH=/usr/share/omarchy OMARCHY_INSTALL=/usr/share/omarchy/install \
  OMARCHY_INSTALL_USER="$TRY_USER" MISE_OFFLINE=1 \
  OMARCHY_PCI_DEVICES_PATH=/dev/null \
  OMARCHY_NOUVEAU_DRIVER_PATH=/dev/null \
  /usr/bin/omarchy-provision-user --force --first-install
if mountpoint -q "$merged/opt/packages"; then
  umount "$merged/opt/packages"
  rmdir "$merged/opt/packages" 2>/dev/null || true
fi

# Baseline system configs the installer writes for an installed machine:
# UTF-8 locale (en_US.UTF-8 is compiled into the root image), a hostname,
# and Chromium/Chrome browser policies & initial_preferences (so Try skips
# Chromium's first-run EULA/ToS prompt and follows the desktop theme).
printf 'LANG=en_US.UTF-8\n' >"$merged/etc/locale.conf"
printf 'omarchy\n' >"$merged/etc/hostname"
for cfg_script in browser-policy.sh theme-system.sh; do
  if [[ -f "$merged/usr/share/omarchy/install/config/$cfg_script" ]]; then
    in_try env OMARCHY_PATH=/usr/share/omarchy OMARCHY_INSTALL=/usr/share/omarchy/install \
      PATH=/usr/share/omarchy/bin:/usr/bin \
      bash -c "source \"\$OMARCHY_INSTALL/config/$cfg_script\"" >/dev/null
  fi
done

# Idle as an install idles: Omarchy's screensaver, then its idle lock, which
# turns itself down here because Try ships no lock screen PAM file
# (omarchy-lock-password), so nobody is locked out of a session with no
# password.

# No lock before a suspend (a closed lid). Try ships no lock screen PAM file,
# so omarchy-system-sleep-lock could only send a critical notification at
# every suspend that it had not locked. The unit stays enableable: first-run
# enables it, and a mask would fail that step and rerun first-run at every
# login.
install -Dm644 /dev/stdin "$merged/etc/systemd/user/omarchy-sleep-lock.service.d/10-omarchy-try.conf" <<'EOF'
[Unit]
ConditionPathExists=/etc/pam.d/omarchy-lock-password
EOF

# The clock. An install turns NTP on and takes its timezone from the setup
# form, which suggests what geo.omarchy.org answers (Omarchy's
# install/provisioning/setup-form.sh). Try asks nothing, so it keeps NTP on
# and takes that answer itself once a network is up. Until then, and without
# a network, the session runs on UTC.
#
# Try must leave the machine's clock alone. With an RTC in UTC, timesyncd lets
# the kernel write the system time to the RTC every 11 minutes, and Windows
# keeps its RTC in local time. Declaring the RTC local makes timesyncd keep
# the kernel from writing it (systemd's timesyncd-manager.c). timedated would
# then write the RTC on set-timezone, so the dispatcher script links
# /etc/localtime itself and restarts a running timedated, which would keep
# reporting the zone it read at start. It runs from no-wait.d, so its retries
# hold up no other dispatcher script.
in_try systemctl enable systemd-timesyncd.service >/dev/null
# Try runs no systemd-networkd, but it starts by a soft reboot from the live
# system, which does, and /run comes along. The live system's networkd state
# (/run/systemd/netif) then tells what the network was before Try: off, on a
# laptop whose Wi-Fi the live system has no firmware for. timesyncd reads it
# (sd_network) and waits for that network, which never comes, so the clock
# never synchronized on a Dell XPS 16. None of it is Try's: removed at boot,
# and systemd's own tmpfiles make the directory again, empty. timesyncd waits
# for that: it starts before tmpfiles otherwise, reads the old state, and
# notices its removal only through an inotify watch the removal itself drops.
install -Dm644 /dev/stdin "$merged/etc/tmpfiles.d/omarchy-try-netif.conf" <<'EOF'
R /run/systemd/netif
EOF
install -Dm644 /dev/stdin "$merged/etc/systemd/system/systemd-timesyncd.service.d/10-omarchy-try.conf" <<'EOF'
[Unit]
After=systemd-tmpfiles-setup.service
EOF
printf '0.0 0 0\n0\nLOCAL\n' >"$merged/etc/adjtime"
install -Dm755 /dev/stdin "$merged/etc/NetworkManager/dispatcher.d/no-wait.d/50-omarchy-try-timezone" <<'EOF'
#!/bin/bash
# Try Omarchy: the timezone from geo.omarchy.org, the first time a network
# comes up (builder/build-try-layer.sh).
action=$2
[[ $action == "up" || ($action == "connectivity-change" && ${CONNECTIVITY_STATE:-} == "FULL") ]] || exit 0
[[ -e /etc/localtime ]] && exit 0
timezone=""
for attempt in 1 2 3 4 5 6; do
  # One whole answer per attempt: curl's own retries would append to a part.
  if answer=$(curl -fsS --max-time 5 https://geo.omarchy.org/ 2>/dev/null) &&
    timezone=$(jq -r '.timezone // empty' <<<"$answer" 2>/dev/null) && [[ -n $timezone ]]; then
    break
  fi
  timezone=""
  ((attempt < 6)) && sleep 5
done
[[ $timezone =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$ && -f /usr/share/zoneinfo/$timezone ]] || exit 0
# The user may have picked a timezone during the lookup.
[[ -e /etc/localtime ]] && exit 0
ln -s "../usr/share/zoneinfo/$timezone" /etc/localtime
systemctl try-restart systemd-timedated.service
exit 0
EOF
ln -s no-wait.d/50-omarchy-try-timezone "$merged/etc/NetworkManager/dispatcher.d/50-omarchy-try-timezone"

# Devices the live installer ran without what they need: no radio firmware,
# no SOF audio, live-only modprobe blacklists. omarchy-try lets wireless and
# audio controllers go before its soft reboot, which keeps the kernel's drivers
# and leaves systemd-udev-trigger.service active (exited), so udev coldplug
# does not run again. Load unblacklisted modules and probe every PCI, USB, and
# platform audio/video device that still has no driver, with the session's
# firmware and modprobe settings in place (builder/try-layer/).
install -Dm755 "$scripts/omarchy-try-reprobe" "$merged/usr/local/lib/omarchy-try/omarchy-try-reprobe"
install -Dm644 /dev/stdin "$merged/etc/systemd/system/omarchy-try-reprobe.service" <<'EOF'
[Unit]
Description=Try Omarchy: probe the devices the installer's drivers left
DefaultDependencies=no
After=systemd-udev-trigger.service systemd-modules-load.service omarchy-try-nvidia-handover.service
Before=sysinit.target network-pre.target

[Service]
Type=oneshot
ExecStart=/usr/local/lib/omarchy-try/omarchy-try-reprobe

[Install]
WantedBy=sysinit.target
EOF
in_try systemctl enable omarchy-try-reprobe.service >/dev/null

# The installer's starting screen stays on screen until the desktop is up.
# omarchy-try draws it on tty1, where the soft reboot ends, and leaves tty1 in
# graphics mode with this layer's omarchy-try-kdmode, so nothing written on the
# console reaches the screen, greetd's clear included. Hyprland then adopts
# the picture it finds lit until its startup cover is up, as an install's does
# its boot splash's last frame, by the flag omarchy-try sets with it.
install -Dm755 "$scripts/omarchy-try-kdmode" "$merged/usr/local/lib/omarchy-try/omarchy-try-kdmode"
# With tty1 in graphics mode, a shell that takes the console needs it back in
# text mode, as an install's boot splash arranges for emergency.service.
for unit in emergency.service rescue.service; do
  install -Dm644 /dev/stdin "$merged/etc/systemd/system/$unit.d/10-omarchy-try.conf" <<'EOF'
[Service]
TTYReset=yes
EOF
done

# The soft reboot carries the installer's units over, and one it stopped
# mid-run (a keyring, a hash) comes over failed. Those units do not exist in
# this system, so their state is the installer's, not Try's: cleared at boot.
install -Dm755 "$scripts/omarchy-try-forget-installer" "$merged/usr/local/lib/omarchy-try/omarchy-try-forget-installer"
install -Dm644 /dev/stdin "$merged/etc/systemd/system/omarchy-try-forget-installer.service" <<'EOF'
[Unit]
Description=Try Omarchy: forget the installer's failed units
DefaultDependencies=no
Before=sysinit.target

[Service]
Type=oneshot
ExecStart=/usr/local/lib/omarchy-try/omarchy-try-forget-installer

[Install]
WantedBy=sysinit.target
EOF
in_try systemctl enable omarchy-try-forget-installer.service >/dev/null

# The hardware setup an install runs for this machine, run in the session on
# the machine itself (omarchy-try-hardware), with packages from the stick's
# offline repository, which omarchy-try hands over with a pacman.conf for it.
# The system unit alone reads that pacman.conf: the session's own stays the
# channel's. For the run, the tools that build boot images and kernel modules
# do nothing, and pacman records kernels, headers and DKMS modules without
# their files: they could only take effect after a reboot. The system part
# runs beside the desktop's start; the per-user part, before it.
install -Dm755 "$scripts/omarchy-try-hardware" "$merged/usr/local/lib/omarchy-try/omarchy-try-hardware"
install -Dm755 "$scripts/live-bin/pacman" "$merged/usr/local/lib/omarchy-try/live-bin/pacman"
for tool in mkinitcpio dkms limine-entry-tool limine-update ukify; do
  install -Dm755 /dev/stdin "$merged/usr/local/lib/omarchy-try/live-bin/$tool" <<'EOF'
#!/bin/sh
echo "Try Omarchy: ${0##*/} left out: Try keeps the kernel and boot image it started with" >&2
EOF
done
install -d "$merged/usr/local/lib/omarchy-try/pacman-hooks"
# 30-systemd-daemon-reload-user.hook reloads user@*.service, which re-executes
# the user manager: under a session that is starting it stopped Hyprland on a
# Dell XPS 16. The run reloads the user manager itself, once the session is up.
for hook in 60-mkinitcpio-remove.hook 60-limine-mkinitcpio-remove-pre.hook 80-limine-efi-deploy.hook \
  90-limine-mkinitcpio-remove-post.hook 90-mkinitcpio-install.hook 30-systemd-daemon-reload-user.hook; do
  ln -sf /dev/null "$merged/usr/local/lib/omarchy-try/pacman-hooks/$hook"
done
install -Dm644 /dev/stdin "$merged/etc/systemd/system/omarchy-try-hardware.service" <<'EOF'
[Unit]
Description=Try Omarchy: this machine's hardware setup, as an install runs it
ConditionPathExists=/run/omarchy-try/pacman-offline.conf

# exec, not oneshot: a target waits for a oneshot it wants to finish, and
# graphical.target and what follows it would wait out the whole run.
[Service]
Type=exec
BindReadOnlyPaths=/run/omarchy-try/pacman-offline.conf:/etc/pacman.conf
ExecStart=/usr/local/lib/omarchy-try/omarchy-try-hardware --system
RuntimeMaxSec=10min

[Install]
WantedBy=multi-user.target
EOF
install -Dm644 /dev/stdin "$merged/etc/systemd/system/omarchy-try-hardware-user.service" <<'EOF'
[Unit]
Description=Try Omarchy: this machine's hardware setup for the session's user
ConditionPathExists=/run/omarchy-try/pacman-offline.conf
Before=display-manager.service

[Service]
Type=oneshot
ExecStart=/usr/local/lib/omarchy-try/omarchy-try-hardware --user

[Install]
WantedBy=multi-user.target
EOF
in_try systemctl enable omarchy-try-hardware.service omarchy-try-hardware-user.service >/dev/null

# What this session is, said once when the desktop first shows.
install -Dm755 "$scripts/omarchy-try-welcome" "$merged/usr/local/lib/omarchy-try/omarchy-try-welcome"
install -Dm644 /dev/stdin "$merged/etc/systemd/user/omarchy-try-welcome.service" <<'EOF'
[Unit]
Description=Try Omarchy: say what this session is
After=graphical-session.target

[Service]
Type=oneshot
ExecStart=/usr/local/lib/omarchy-try/omarchy-try-welcome

[Install]
WantedBy=graphical-session.target
EOF
in_try systemctl --global enable omarchy-try-welcome.service >/dev/null

# Ship the Try-only custom-install skill for coding agents (Antigravity, Claude,
# Codex, OpenCode, Pi, etc.) using Omarchy's own skill symlink layout.
install -Dm644 "$scripts/skills/custom-install/SKILL.md" \
  "$merged/usr/local/share/omarchy-try/skills/custom-install/SKILL.md"
for skill_dir in \
  ".agents/skills" \
  ".claude/skills" \
  ".codex/skills" \
  ".hermes/skills" \
  ".pi/agent/skills" \
  ".gemini/config/skills"; do
  in_try install -d -o "$TRY_USER" -g "$TRY_USER" "/home/$TRY_USER/$skill_dir"
  ln -sfn /usr/local/share/omarchy-try/skills/custom-install \
    "$merged/home/$TRY_USER/$skill_dir/custom-install"
done

# No hardware watchdog for a reboot from Try. systemd arms it for the reboot
# (RebootWatchdogSec, 10 minutes by default) and systemd-shutdown closes it
# without stopping it, on purpose, so the kernel prints "watchdog did not
# stop!" at critical level; systemd-shutdown also raises the console level to
# show warnings (src/shutdown/shutdown.c). Nothing covers the console in Try
# then (plymouth.enable=0 stays from the installer's kernel command line), so
# the message printed over the screen at every reboot from Try.
install -Dm644 /dev/stdin "$merged/etc/systemd/system.conf.d/90-omarchy-try.conf" <<'EOF'
[Manager]
RebootWatchdogSec=0
EOF

# The NVIDIA layer's driver can only take a card no driver holds. Try starts
# from the live installer by a soft reboot, and the kernel keeps what the
# installer loaded: nouveau, bound to the card and to the console. Before udev
# loads the NVIDIA driver, give the card up: the console first, then nouveau.
# Only with the NVIDIA layer, the one place /etc/modprobe.d/nvidia.conf comes
# from (builder/try-layer/).
install -Dm755 "$scripts/omarchy-try-nvidia-handover" "$merged/usr/local/lib/omarchy-try/omarchy-try-nvidia-handover"
install -Dm644 /dev/stdin "$merged/etc/systemd/system/omarchy-try-nvidia-handover.service" <<'EOF'
[Unit]
Description=Try Omarchy: hand the NVIDIA card from nouveau to the NVIDIA driver
DefaultDependencies=no
ConditionPathExists=/etc/modprobe.d/nvidia.conf
ConditionPathExists=/sys/module/nouveau
Before=systemd-udev-trigger.service sysinit.target

[Service]
Type=oneshot
ExecStart=/usr/local/lib/omarchy-try/omarchy-try-nvidia-handover

[Install]
WantedBy=sysinit.target
EOF
in_try systemctl enable omarchy-try-nvidia-handover.service >/dev/null

# Guard Hyprland's NVIDIA env script for cards that run Try on nouveau
# (Maxwell-Volta GPUs, which have no 580xx layer, and non-T2 Macs booting
# linux-t2). default/hypr/nvidia.lua checks sysfs PCI IDs rather than the
# loaded driver, so without a guard it exports __GLX_VENDOR_LIBRARY_NAME=nvidia
# and NVD_BACKEND=egl when nvidia-utils is absent. The guard asks the kernel
# whether nvidia_drm is loaded: a layer on the disk is no driver on the card.
nvidia_lua="$merged/usr/share/omarchy/default/hypr/nvidia.lua"
if [[ -f $nvidia_lua ]]; then
  mv "$nvidia_lua" "$merged/usr/share/omarchy/default/hypr/nvidia_upstream.lua"
  cat >"$nvidia_lua" <<'EOF'
-- Try Omarchy guard: only apply proprietary NVIDIA environment variables when
-- the NVIDIA driver runs. Otherwise NVIDIA GPUs run Try on nouveau (e.g.
-- Maxwell-Volta without 580xx, Macs booting linux-t2, or a card nouveau kept
-- when the handover from the installer failed), where exporting
-- __GLX_VENDOR_LIBRARY_NAME=nvidia breaks GLX and hardware cursors can be
-- invisible.
local f = io.open("/sys/module/nvidia_drm/initstate", "r")
if f then
  f:close()
  require("default.hypr.nvidia_upstream")
else
  local paths = require("default.hypr.paths")
  if o.shell_succeeds(o.shell_quote(paths.omarchy_path .. "/bin/omarchy-hw-nvidia")) then
    hl.config({
      cursor = {
        no_hardware_cursors = true,
      },
    })
  end
end
EOF
fi

# Services Omarchy's install/config/enable-services.sh and hardware/bluetooth.sh
# enable that a live desktop needs. Not cups, avahi or docker: nothing to print
# to, browse or run. Retire systemd-networkd (enabled by systemd's default
# preset in the root image) so it does not compete with NetworkManager.
for unit in systemd-resolved.service NetworkManager.service power-profiles-daemon.service \
  greetd.service systemd-oomd.service bluetooth.service; do
  in_try systemctl enable "$unit" >/dev/null 2>&1 || echo "WARNING: could not enable $unit" >&2
done
for unit in systemd-networkd.service systemd-networkd.socket \
  systemd-networkd-wait-online.service; do
  in_try systemctl disable "$unit" >/dev/null 2>&1 || true
done
for unit in NetworkManager-wait-online.service systemd-networkd-wait-online.service; do
  in_try systemctl mask "$unit" >/dev/null 2>&1 || true
done
ln -sf ../run/systemd/resolve/stub-resolv.conf "$merged/etc/resolv.conf"

# pacman. The image has no mirrorlist (pacstrap -M) and no keyring (-G); an
# install gets both at its end. The channel's pacman.conf and mirrorlist come
# from the step that gives an install them, the image's own
# install/post-install/pacman.sh, which renders them from Omarchy's templates
# with no network, whichever runtime the channel carries. On aarch64 that
# step also makes the keyring, which here is the session's own job (below):
# OMARCHY_KEYRING_MANAGED_BY_ISO=1 leaves it out, as build-root-image.sh
# patches the image's pacman-keyring.sh to allow.
in_try env OMARCHY_PATH=/usr/share/omarchy OMARCHY_INSTALL=/usr/share/omarchy/install \
  OMARCHY_MIRROR="$channel" OMARCHY_KEYRING_MANAGED_BY_ISO=1 \
  PATH=/usr/share/omarchy/bin:/usr/bin \
  OMARCHY_PCI_DEVICES_PATH=/dev/null \
  bash -c 'source "$OMARCHY_INSTALL/post-install/pacman.sh"' >/dev/null
if [[ -e $merged/etc/pacman.d/gnupg/trustdb.gpg ]]; then
  echo "build-try-layer.sh: the Try layer would carry a pacman keyring, which every session would share" >&2
  exit 1
fi
for bound_stub in "${bound_stubs[@]}"; do
  umount "$bound_stub"
done
rm -rf "$host_stubs"
# The keyring is made at boot, so no two sessions share a master key, as no
# two installs do. Keep the package sync databases that ship-sync-databases.sh
# already placed in the root image: they match the exact package versions in
# omarchy-root.sfs, whereas running `pacman -Sy` at boot overwrites them with
# newer indexes (causing partial-upgrade breakage on aged ISOs, lock contention,
# and spurious "Update System" prompts).
#
# Type=exec, not oneshot: multi-user.target does not wait for gpg keygen, and
# neither does power-profiles-daemon (After=multi-user.target), which the
# Omarchy shell waits for at start.
install -Dm644 /dev/stdin "$merged/etc/systemd/system/omarchy-try-keyring.service" <<'EOF'
[Unit]
Description=Try Omarchy: a pacman keyring of this session's own
ConditionPathExists=!/etc/pacman.d/gnupg/trustdb.gpg

[Service]
Type=exec
ExecStart=/usr/bin/bash -c 'pacman-key --init && pacman-key --populate'

[Install]
WantedBy=multi-user.target
EOF
in_try systemctl enable omarchy-try-keyring.service >/dev/null 2>&1

# greetd logs the user in at boot, as configure_login has it do for every
# install. When the session ends, Omarchy's login screen asks for
# the user's password, and Enter, with none, logs back in.
in_try omarchy-system-login "$TRY_USER" --autologin

# Nothing in Try touches a disk or the host OS's boot/hibernate state.
#   - Snapper and limine-snapper-sync work on the installed btrfs and its ESP;
#     / here is an overlay.
#   - systemd-hibernate-clear.service deletes the host OS's HibernateLocation
#     EFI variable on boot, destroying resume state on a hibernated machine.
#   - lvm2-monitor.service / lvm2-lvmpolld.socket run `lvm vgchange --monitor y`
#     even with 69-dm-lvm.rules masked.
#   - systemd-boot-random-seed.service writes to the ESP when chainloaded from
#     systemd-boot.
for unit in snapper-timeline.timer snapper-cleanup.timer snapper-boot.timer \
  limine-snapper-sync.service systemd-hibernate-clear.service \
  lvm2-monitor.service lvm2-lvmpolld.socket systemd-boot-random-seed.service; do
  in_try systemctl mask "$unit" >/dev/null 2>&1 || true
done
#   systemd-gpt-auto-generator mounts the ESP the boot loader names, and swap
#   on the disk / is on. Try starts by a soft reboot, which keeps the
#   installer's kernel command line, so systemd.gpt_auto=0 cannot be passed
#   there: the generator is turned off here instead.
install -d "$merged/etc/systemd/system-generators"
ln -sf /dev/null "$merged/etc/systemd/system-generators/systemd-gpt-auto-generator"
#   mdadm's udev rule assembles RAID members it finds, and assembly can write
#   to them (a resync); LVM activates volume groups on its own.
install -d "$merged/etc/udev/rules.d"
ln -sf /dev/null "$merged/etc/udev/rules.d/64-md-raid-assembly.rules"
ln -sf /dev/null "$merged/etc/udev/rules.d/69-dm-lvm.rules"
#   Hyprland autostart runs omarchy-drive-automount via uwsm-app, with
#   /usr/share/omarchy/bin prepended ahead of /usr/local/bin on PATH. Replace
#   the script with a no-op so Try neither mounts/unlocks drives nor leaves an
#   idle watcher or failed transient unit behind.
for target in "$merged/usr/bin/omarchy-drive-automount" "$merged/usr/share/omarchy/bin/omarchy-drive-automount"; do
  [[ -f $target && ! -L $target ]] || continue
  install -Dm755 /dev/stdin "$target" <<'EOF'
#!/bin/sh
exit 0
EOF
done
#   Older runtimes before omarchy-drive-automount ran `udiskie --automount`,
#   where a command line option beats udiskie's config file.
if [[ -x $merged/usr/bin/udiskie ]]; then
  install -Dm755 /dev/stdin "$merged/usr/local/bin/udiskie" <<'EOF'
#!/bin/bash
args=()
for arg in "$@"; do
  case $arg in
  -a | --automount) args+=(--no-automount) ;;
  *) args+=("$arg") ;;
  esac
done
exec /usr/bin/udiskie "${args[@]}"
EOF
fi

# The audio firmware an install adds only where the sound hardware needs it
# (per_machine_packages in build-iso.sh), so the image leaves it out. A Try
# session runs on whatever machine boots it: without SOF's firmware an Intel
# laptop whose audio runs on its DSP has no sound.
if [[ -n $pacman_conf ]]; then
  pacstrap -C "$pacman_conf" -c -G -M "$merged" sof-firmware alsa-firmware >/dev/null
fi

# Try is an ephemeral live session that resets on reboot, so pre-installed
# Neovim plugins need their working trees, not ~23 MiB of git history.
rm -rf "$merged/home/$TRY_USER"/.local/share/nvim/lazy/*/.git

# omarchy-provision-user copies the default theme's wallpapers and intro video
# into the Try user's state directory. Replace files that match the image's
# /usr/share/omarchy/themes/ copy byte-for-byte with symlinks so Try keeps
# every wallpaper and intro (omarchy-theme-bg-next follows symlinks via find -L)
# without duplicating ~16 MiB of media inside omarchy-try.sfs.
try_theme_bgs="$merged/home/$TRY_USER/.local/state/omarchy/current/theme/backgrounds"
if [[ -d $try_theme_bgs && -d $merged/usr/share/omarchy/themes ]]; then
  command -v cmp >/dev/null || { echo "build-try-layer.sh: cmp is required to deduplicate theme backgrounds" >&2; exit 1; }
  while IFS= read -r -d '' bg; do
    rel=${bg#"$try_theme_bgs/"}
    for src in "$merged"/usr/share/omarchy/themes/*/backgrounds/"$rel"; do
      if [[ -f $src && ! -L $src ]] && cmp -s "$bg" "$src"; then
        ln -sfn "${src#"$merged"}" "$bg"
        break
      fi
    done
  done < <(find "$try_theme_bgs" -type f -print0)
fi

# Built on the build host's clock and identity; the session makes its own.
: >"$merged/etc/machine-id"

mark_updated "$merged"
umount -R "$merged"
rm -f "$upper/var/cache/ldconfig/aux-cache" "$upper/var/log/pacman.log" "$upper/var/lib/lastlog/lastlog2.db"
if [[ -n ${SOURCE_DATE_EPOCH:-} ]]; then
  keyring="$upper/home/$TRY_USER/.local/share/keyrings/Default_keyring.keyring"
  if [[ -f $keyring ]]; then
    sed -i "s/^ctime=[0-9]*/ctime=$SOURCE_DATE_EPOCH/" "$keyring"
  fi
  icons_rev="$upper/home/$TRY_USER/.local/state/omarchy/current/icons.revision"
  if [[ -f $icons_rev ]]; then
    printf '%s000000\t%s000000\n' "$SOURCE_DATE_EPOCH" "$SOURCE_DATE_EPOCH" >"$icons_rev"
  fi
  theme_gen="$upper/home/$TRY_USER/.local/state/omarchy/current/theme.generation"
  if [[ -f $theme_gen ]]; then
    printf '0-%s000000\n' "$SOURCE_DATE_EPOCH" >"$theme_gen"
  fi
fi

try_zstd_level=19
[[ ${OMARCHY_FAST_COMPRESSION:-} == 1 ]] && try_zstd_level=1
# Cap mksquashfs threads and cache when Try and its driver layers compress
# concurrently with the root image copy so 32 GiB CI runners stay below their
# RAM ceiling while still exceeding mksquashfs -b 1M minimum memory (~32M/proc).
try_mksquashfs_procs=$(nproc)
(( try_mksquashfs_procs > 16 )) && try_mksquashfs_procs=16
if [[ -n ${OMARCHY_TRY_MKSQUASHFS_MEM:-} ]]; then
  try_mksquashfs_mem=$OMARCHY_TRY_MKSQUASHFS_MEM
elif (( try_mksquashfs_procs <= 8 )); then
  try_mksquashfs_mem=512M
else
  try_mksquashfs_mem=1024M
fi
try_mksquashfs_opts=(-processors "$try_mksquashfs_procs" -mem "$try_mksquashfs_mem")

# Keep xattrs: overlayfs marks opaque directories with one, and a whiteout is
# a 0:0 character device; both must survive for the layer to hide what it
# deleted. $upper is unmounted and read-only now, so packing omarchy-try.sfs
# can overlap with the read-only driver_layer overlays below.
# Drop build-host overlayfs tracking xattrs (origin/uuid/impure), POSIX ACLs,
# XFS SGI ACL xattrs, and SELinux labels while keeping trusted.overlay.opaque
# and capability xattrs.
try_mksquashfs_opts+=(-xattrs-exclude '^(trusted\.overlay\.(origin|uuid|impure)$|system\.posix_acl_|trusted\.SGI_ACL_|security\.selinux$)')
mksquashfs "$upper" "$output" -comp zstd -Xcompression-level "$try_zstd_level" -b 1M "${try_mksquashfs_opts[@]}" -noappend -quiet &
try_sfs_pid=$!
try_bg_pids+=("$try_sfs_pid")

# Driver layers: what Omarchy's installer adds to a machine with an NVIDIA
# card or a T2 chip, one layer each, which omarchy-try stacks over this one
# on such a machine. Each is made the way an install makes it: Omarchy's own
# install/hardware script runs in a chroot over the image and this layer,
# against a pretend PCI bus, and the packages it asks for are installed from
# the image's offline repository (DKMS builds against the image's kernel and
# headers). What it adds is the layer.
#
# The 32-bit libraries stay out (omarchy-hw-x86 answers no): a session that
# forgets everything has no Steam to run. So do kernels and headers: on a Mac
# omarchy-try gives the session the live system's own linux-t2 modules.
driver_layer_populate() { # name, script, line, vendor, device, class, dir, upper, image_root, pacman_conf
  local name=$1 script=$2 line=$3 vendor=$4 device=$5 class=$6 dir=$7
  local upper=$8 image_root=$9 pacman_conf=${10}
  local root="$dir/merged" stubs="$dir/merged/omarchy-try-stubs" packages=()

  mount -t overlay "try-$name" \
    -o "lowerdir=$upper:$image_root,upperdir=$dir/upper,workdir=$dir/work,index=off,metacopy=off,redirect_dir=off" \
    "$root"

  mkdir -p "$stubs/pci/0000:01:00.0"
  printf '%s\n' "$vendor" >"$stubs/pci/0000:01:00.0/vendor"
  printf '%s\n' "$device" >"$stubs/pci/0000:01:00.0/device"
  printf '%s\n' "$class" >"$stubs/pci/0000:01:00.0/class"
  printf '#!/bin/sh\necho "%s"\n' "$line" >"$stubs/lspci"
  printf '#!/bin/sh\nprintf "%%s\\n" "$@" >>/omarchy-try-stubs/packages\n' >"$stubs/omarchy-pkg-add"
  printf '#!/bin/sh\nexit 1\n' >"$stubs/omarchy-hw-x86"
  chmod 0755 "$stubs/lspci" "$stubs/omarchy-pkg-add" "$stubs/omarchy-hw-x86"

  # Twice: first to collect the packages it asks for (with systemctl stubbed
  # because the packages' units are not installed yet), then, with the packages
  # installed and the real systemctl restored, for its files and services.
  printf '#!/bin/sh\nexit 0\n' >"$stubs/systemctl"
  chmod 0755 "$stubs/systemctl"
  local pass
  for pass in packages config; do
    arch-chroot "$root" env PATH=/omarchy-try-stubs:/usr/share/omarchy/bin:/usr/bin \
      OMARCHY_PATH=/usr/share/omarchy OMARCHY_INSTALL=/usr/share/omarchy/install \
      OMARCHY_PCI_DEVICES_PATH=/omarchy-try-stubs/pci \
      bash "/usr/share/omarchy/install/hardware/$script" >/dev/null
    if [[ $pass == packages ]]; then
      rm -f "$stubs/systemctl"
      mapfile -t packages < <(grep -Ev '^(linux-t2|lib32-.*|.*-headers)$' "$stubs/packages")
      ((${#packages[@]})) || { echo "build-try-layer.sh: $script asked for nothing" >&2; exit 1; }
      printf '%s\n' "${packages[@]}" >"$dir/packages"
      pacstrap -C "$pacman_conf" -c -G -M "$root" "${packages[@]}" >/dev/null
    fi
  done

  rm -rf "$stubs"
  mark_updated "$root"
}

driver_layer() { # name, script, lspci line, PCI vendor, device, class
  local name=$1 script=$2 line=$3 vendor=$4 device=$5 class=$6 dir="$work/$1" packages=()

  trap 'exit 143' TERM INT
  mkdir -p "$dir/upper" "$dir/work" "$dir/merged"
  # Isolate the overlay mount and chroot work in private mount and PID
  # namespaces: on exit the kernel synchronously reaps any lingering child and
  # tears down the overlay without ever hitting EBUSY in the shared namespace.
  export -f driver_layer_populate mark_updated
  unshare --mount --propagation private --fork --pid --mount-proc --kill-child \
    bash -euo pipefail -c 'trap "exit 143" TERM INT; driver_layer_populate "$@"' _ \
    "$name" "$script" "$line" "$vendor" "$device" "$class" "$dir" "$upper" "$image_root" "$pacman_conf"
  mapfile -t packages <"$dir/packages"
  rm -f "$dir/upper/var/cache/ldconfig/aux-cache" "$dir/upper/var/log/pacman.log"
  mksquashfs "$dir/upper" "$(dirname "$output")/omarchy-try-$name.sfs" \
    -comp zstd -Xcompression-level "$try_zstd_level" -b 1M "${try_mksquashfs_opts[@]}" -noappend -quiet
  echo "Try $name layer: $(du -h "$(dirname "$output")/omarchy-try-$name.sfs" | cut -f1) (${packages[*]})"
  rm -rf "$dir"
}

# A T2 Mac's bridge and an Ada card: the hardware install/hardware/
# apple/fix-t2.sh and nvidia.sh look for. Not the 580xx driver for Maxwell to
# Volta (its layer is about 0.55 GB, which the ISO's size limit has no room
# for): those cards run Try on nouveau, and an install still gets 580xx.
#
# x86_64 only. A T2 Mac is an Intel machine, and linux-t2 and t2fanrd have no
# aarch64 build. The ARM machines with an NVIDIA GPU (RTX Spark, GB10) take their
# driver from their platform's own setup, not from nvidia.sh, so on aarch64
# Try runs on the generic display driver.
driver_pids=()
driver_logs=()
if [[ -n $pacman_conf && ${OMARCHY_ARCH:-$(uname -m)} == "x86_64" ]]; then
  driver_layer t2 apple/fix-t2.sh "00:00.0 Non-VGA unclassified device [0000]: Apple Inc. T2 Bridge Controller [106b:1801]" 0x106b 0x1801 0x088000 >"$work/driver-t2.log" 2>&1 &
  driver_pids+=($!)
  driver_logs+=("$work/driver-t2.log")
  try_bg_pids+=($!)

  driver_layer nvidia-open nvidia.sh "01:00.0 VGA compatible controller [0300]: NVIDIA Corporation AD102 [10de:2684]" 0x10de 0x2684 0x030000 >"$work/driver-nvidia-open.log" 2>&1 &
  driver_pids+=($!)
  driver_logs+=("$work/driver-nvidia-open.log")
  try_bg_pids+=($!)
fi

pack_status=0
wait "$try_sfs_pid" || pack_status=$?
if (( pack_status == 0 )); then
  echo "Try layer: $(du -h "$output" | cut -f1) at $output"
fi

for i in "${!driver_pids[@]}"; do
  driver_status=0
  wait "${driver_pids[i]}" || driver_status=$?
  cat "${driver_logs[i]}"
  if (( driver_status != 0 && pack_status == 0 )); then
    pack_status=$driver_status
  fi
done
try_bg_pids=()
(( pack_status == 0 )) || exit "$pack_status"
