#!/bin/bash
#
# Static, hygiene, and dry-run/functional contract tests for Omarchy Tiny Cloud
# Images (builder, configs, helpers, exporters, AWS/GCP publishers, boot test
# harness, and optional upstream Omarchy cloud-target contract).

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/../.." && pwd)

REQUIRE_SHELLCHECK=0
OMARCHY_DIR=""

usage() {
  cat <<'EOF'
Usage: test-cloud-static.sh [OPTIONS]

Run static, hygiene, and contract tests for the Omarchy Tiny Cloud Image pipeline.

Options:
  --omarchy-dir DIR      Also verify upstream Omarchy cloud-target files in DIR
  --require-shellcheck   Fail instead of skipping if shellcheck is unavailable
  -h, --help             Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
  --omarchy-dir)
    [[ $# -ge 2 && -n ${2:-} ]] || { echo "Error: --omarchy-dir requires a path" >&2; exit 1; }
    OMARCHY_DIR="$2"
    shift 2
    ;;
  --require-shellcheck)
    REQUIRE_SHELLCHECK=1
    shift
    ;;
  -h|--help)
    usage
    exit 0
    ;;
  *)
    echo "Error: unknown option: $1" >&2
    usage >&2
    exit 1
    ;;
  esac
done

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

pass() {
  PASS_COUNT=$(( PASS_COUNT + 1 ))
  printf 'ok - %s\n' "$*"
}

fail() {
  FAIL_COUNT=$(( FAIL_COUNT + 1 ))
  printf 'FAIL - %s\n' "$*" >&2
}

skip() {
  SKIP_COUNT=$(( SKIP_COUNT + 1 ))
  printf 'skip - %s\n' "$*"
}

assert_grep() {
  local desc="$1" pattern="$2"
  shift 2
  if grep -rEq -- "$pattern" "$@"; then
    pass "$desc"
  else
    fail "$desc (pattern not found: $pattern)"
  fi
}

assert_not_grep() {
  local desc="$1" pattern="$2"
  shift 2
  local hits
  hits=$(grep -rn -iE -- "$pattern" "$@" 2>/dev/null || true)
  if [[ -z $hits ]]; then
    pass "$desc"
  else
    fail "$desc"
    printf '%s\n' "$hits" >&2
  fi
}

WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/omarchy-cloud-static.XXXXXX")
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

CLOUD_SCRIPTS=(
  "$REPO_ROOT/bin/omarchy-cloud-make"
  "$REPO_ROOT/bin/omarchy-cloud-export"
  "$REPO_ROOT/bin/omarchy-cloud-publish-aws"
  "$REPO_ROOT/bin/omarchy-cloud-publish-gcp"
  "$REPO_ROOT/builder/build-cloud-image.sh"
  "$REPO_ROOT/configs/cloud/bin/omarchy-cloud-tiny-setup"
  "$REPO_ROOT/configs/cloud/bin/omarchy-cloud-tiny-exec"
  "$REPO_ROOT/configs/cloud/bin/omarchy-cloud-seal"
  "$REPO_ROOT/configs/cloud/bin/omarchy-cloud-network-fallback"
  "$REPO_ROOT/configs/cloud/bin/omarchy-cloud-boot-guard"
  "$REPO_ROOT/configs/cloud/hooks/10-omarchy-cloud-boot-guard"
  "$REPO_ROOT/configs/cloud/profile.d/omarchy-cloud-path.sh"
  "$REPO_ROOT/test/unit/cloud-static-test.sh"
  "$REPO_ROOT/test/cloud/run-all.sh"
  "$REPO_ROOT/test/cloud/test-cloud-static.sh"
  "$REPO_ROOT/test/cloud/test-cloud-inspect.sh"
  "$REPO_ROOT/test/cloud/test-cloud-boot.sh"
)

echo "=== 1. File presence & bash -n syntax ==="
missing_scripts=0
for s in "${CLOUD_SCRIPTS[@]}"; do
  if [[ -f $s ]]; then
    if bash -n "$s"; then
      pass "bash -n ${s#"$REPO_ROOT"/}"
    else
      fail "bash -n ${s#"$REPO_ROOT"/}"
    fi
  else
    fail "missing required script: ${s#"$REPO_ROOT"/}"
    missing_scripts=1
  fi
done

for required_file in \
  "$REPO_ROOT/builder/cloud-tiny.packages" \
  "$REPO_ROOT/docs/cloud-images.md" \
  "$REPO_ROOT/configs/cloud/logind.conf.d/90-omarchy-cloud.conf" \
  "$REPO_ROOT/configs/cloud/udev/70-omarchy-vkms.rules" \
  "$REPO_ROOT/configs/cloud/udev/75-omarchy-cloud-network-fallback.rules" \
  "$REPO_ROOT/configs/cloud/skel/foot.ini" \
  "$REPO_ROOT/configs/cloud/systemd/omarchy-provision-hardware.service.d/10-omarchy-cloud.conf" \
  "$REPO_ROOT/configs/cloud/systemd/cloud-config.service.d/10-omarchy-cloud.conf" \
  "$REPO_ROOT/configs/cloud/systemd/cloud-final.service.d/10-omarchy-cloud.conf" \
  "$REPO_ROOT/configs/cloud/systemd/sshd.service.d/10-omarchy-cloud.conf" \
  "$REPO_ROOT/configs/cloud/systemd/user/omarchy-tiny-headless.service.d/10-omarchy-cloud.conf" \
  "$REPO_ROOT/configs/cloud/systemd/omarchy-cloud-network-fallback.service" \
  "$REPO_ROOT/configs/cloud/pacman/hooks/95-omarchy-cloud-boot-guard.hook"; do
  if [[ -f $required_file ]]; then
    pass "present: ${required_file#"$REPO_ROOT"/}"
  else
    fail "missing required file: ${required_file#"$REPO_ROOT"/}"
  fi
done

if [[ -d $REPO_ROOT/configs/cloud ]]; then
  pass "present: configs/cloud/"
else
  fail "missing required directory: configs/cloud/"
fi

echo "=== 2. Shellcheck ==="
run_shellcheck() {
  local -a rel_paths=()
  local s
  for s in "${CLOUD_SCRIPTS[@]}"; do
    [[ -f $s ]] && rel_paths+=("${s#"$REPO_ROOT"/}")
  done
  if command -v shellcheck >/dev/null 2>&1 && shellcheck --version >/dev/null 2>&1; then
    (cd "$REPO_ROOT" && shellcheck "${rel_paths[@]}")
    return $?
  elif command -v mise >/dev/null 2>&1 && mise which shellcheck >/dev/null 2>&1; then
    (cd "$REPO_ROOT" && mise exec -- shellcheck "${rel_paths[@]}")
    return $?
  elif command -v docker >/dev/null 2>&1 && docker image inspect koalaman/shellcheck:stable >/dev/null 2>&1; then
    docker run --rm -v "$REPO_ROOT:/mnt:ro" -w /mnt koalaman/shellcheck:stable "${rel_paths[@]}"
    return $?
  elif command -v sudo >/dev/null 2>&1 && sudo -n docker image inspect koalaman/shellcheck:stable >/dev/null 2>&1; then
    sudo -n docker run --rm -v "$REPO_ROOT:/mnt:ro" -w /mnt koalaman/shellcheck:stable "${rel_paths[@]}"
    return $?
  else
    return 127
  fi
}

if (( missing_scripts == 0 )); then
  sc_rc=0
  sc_out=$(run_shellcheck 2>&1) || sc_rc=$?
  if (( sc_rc == 0 )); then
    pass "shellcheck clean on all cloud scripts"
  elif (( sc_rc == 127 )); then
    if (( REQUIRE_SHELLCHECK == 1 )); then
      fail "shellcheck unavailable (--require-shellcheck set)"
    else
      skip "shellcheck not installed (nor koalaman/shellcheck:stable Docker image accessible)"
    fi
  else
    fail "shellcheck reported issues:"
    printf '%s\n' "$sc_out" >&2
  fi
fi

echo "=== 3. Zero hardcoded secrets / company / personal identifiers ==="
# Construct denylist tokens dynamically so this test script does not self-match.
DENY_RE="37""signals|base""camp|bc""6|\\bdh""h\\b|hey\\.com|AKIA[0-9A-Z]{16}|BEGIN [A-Z ]*PRIVATE KEY"
SCAN_TARGETS=()
for t in \
  "$REPO_ROOT/bin/omarchy-cloud-make" \
  "$REPO_ROOT/bin/omarchy-cloud-export" \
  "$REPO_ROOT/bin/omarchy-cloud-publish-aws" \
  "$REPO_ROOT/bin/omarchy-cloud-publish-gcp" \
  "$REPO_ROOT/builder/build-cloud-image.sh" \
  "$REPO_ROOT/builder/cloud-tiny.packages" \
  "$REPO_ROOT/configs/cloud" \
  "$REPO_ROOT/docs/cloud-images.md" \
  "$REPO_ROOT/test/unit/cloud-static-test.sh" \
  "$REPO_ROOT/test/cloud/run-all.sh" \
  "$REPO_ROOT/test/cloud/test-cloud-inspect.sh" \
  "$REPO_ROOT/test/cloud/test-cloud-boot.sh"; do
  [[ -e $t ]] && SCAN_TARGETS+=("$t")
done
assert_not_grep "zero company/user names or embedded secrets in generic cloud image files" "$DENY_RE" "${SCAN_TARGETS[@]}"

echo "=== 4. Builder hygiene, drivers, packages & dual-arch contracts ==="
BUILD_SH="$REPO_ROOT/builder/build-cloud-image.sh"
MAKE_BIN="$REPO_ROOT/bin/omarchy-cloud-make"
PKG_LIST="$REPO_ROOT/builder/cloud-tiny.packages"
CLOUD_CFG="$REPO_ROOT/configs/cloud"

if [[ -f $BUILD_SH && -f $MAKE_BIN && -f $PKG_LIST && -d $CLOUD_CFG ]]; then
  assert_grep "builder truncates /etc/machine-id to empty 0-byte file" ': >"[$]mount_root/etc/machine-id"' "$BUILD_SH"
  assert_grep "builder removes baked SSH host keys" '"[$]mount_root/etc/ssh/ssh_host_"\*' "$BUILD_SH"
  assert_grep "builder explicitly locks root account and checks /etc/shadow" 'passwd -l root' "$BUILD_SH"
  assert_grep "builder writes /var/lib/omarchy/image/target with profile=cloud" 'profile=cloud' "$BUILD_SH"
  assert_grep "builder runs omarchy-apply-system --defer-provisioning --first-install" 'omarchy-apply-system.*--defer-provisioning' "$BUILD_SH"
  assert_grep "builder runs ldconfig" 'arch-chroot "[$]mount_root" ldconfig' "$BUILD_SH"
  assert_grep "builder stamps /etc/.updated and /var/.updated" '"[$]mount_root/etc/\.updated" "[$]mount_root/var/\.updated"' "$BUILD_SH"
  assert_grep "builder supports UEFI x86_64 fallback BOOTX64.EFI" 'efi_fallback_name="BOOTX64\.EFI"' "$BUILD_SH"
  assert_grep "builder supports UEFI aarch64 fallback BOOTAA64.EFI" 'efi_fallback_name="BOOTAA64\.EFI"' "$BUILD_SH"
  assert_grep "builder configures both ttyAMA0 and ttyS0 serial consoles on aarch64" 'console=ttyAMA0,115200n8 console=ttyS0,115200n8' "$BUILD_SH"
  assert_grep "builder validates ESP with fsck.fat -a and read-only fsck.fat -n" 'fsck\.fat -n "[$]esp_loop"' "$BUILD_SH"
  assert_grep "builder guards cleanup rm -rf against live mounts" 'rm -rf --one-file-system "[$]work"' "$BUILD_SH"
  assert_grep "builder fails on missing mandatory services (enable_required)" 'enable_required\(\)' "$BUILD_SH"
  assert_grep "builder validates package availability upfront before pacstrap" 'required cloud package\(s\) are not available' "$BUILD_SH"
  assert_grep "builder filters aarch64 packages via aarch64-package-filter.sh" 'aarch64-package-filter\.sh' "$BUILD_SH"
  assert_grep "builder validates arm64 kernel image via arm64-kernel-image.sh" 'arm64-kernel-image\.sh' "$BUILD_SH"
  assert_grep "builder supports x86_64 and aarch64" 'aarch64' "$MAKE_BIN" "$BUILD_SH"
  assert_grep "cloud-make emits .buildinfo provenance sidecar" 'buildinfo' "$MAKE_BIN" "$BUILD_SH"

  # Essential initramfs drivers for AWS Nitro, GCP, Azure, Hetzner ARM64, QEMU + vkms
  for mod in nvme ena gve virtio_blk virtio_net virtio_scsi hv_vmbus hv_storvsc hv_netvsc vkms ext4 btrfs; do
    assert_grep "cloud initramfs/config includes driver/module: $mod" "\\b${mod}\\b" "$CLOUD_CFG/mkinitcpio/zz-omarchy-cloud.conf"
  done
  assert_grep "builder enforces fatal required_cloud_modules matrix including gve and hv_*" 'required_cloud_modules=.*gve.*hv_vmbus.*hv_storvsc.*hv_netvsc' "$BUILD_SH"

  # Essential packages in builder/cloud-tiny.packages (stock Omarchy Tiny + cloud stack)
  for pkg in \
    cloud-init cloud-guest-utils dhcpcd tailscale gliff hyprland seatd openssh \
    omarchy-tiny-background omarchy-tiny-status omarchy-tiny-launcher omarchy-hyprland-titlebars \
    gnome-keyring libsecret xdg-desktop-portal-hyprland xdg-desktop-portal-gtk \
    hyprland-guiutils hyprland-preview-share-picker hyprpicker qt6-wayland qt6-imageformats \
    fontconfig noto-fonts-cjk-vf maplemono-nf-cn-basic terminus-font woff2-font-awesome gnome-themes-extra \
    fastfetch inxi tldr plocate tobi-try usage tree-sitter-cli omarchy-nvim \
    imagemagick inotify-tools socat yay herdr ufw ufw-docker qrencode zbar yt-dlp disktree-bin \
    cmake nodejs ruby uv libyaml libvips mariadb-libs postgresql-libs playwright-cli pi-coding-agent; do
    assert_grep "cloud-tiny.packages includes $pkg" "^[[:space:]]*${pkg}([[:space:]]|$)" "$PKG_LIST"
  done
  assert_grep "builder installs google-chrome on x86_64" 'packages\+=\(google-chrome\)' "$BUILD_SH"
  assert_grep "builder installs chromium on aarch64" 'packages\+=\(chromium archlinuxarm-keyring\)' "$BUILD_SH"

  dup_pkgs=$(grep -hv '^[[:space:]]*#\|^[[:space:]]*$' "$PKG_LIST" | sort | uniq -d || true)
  if [[ -z $dup_pkgs ]]; then
    pass "cloud-tiny.packages has no duplicate package entries"
  else
    fail "cloud-tiny.packages has duplicate entries: $dup_pkgs"
  fi

  # Physical-hardware and heavy desktop-app bloat MUST be absent from builder/cloud-tiny.packages
  assert_not_grep "cloud-tiny.packages excludes physical-hardware & desktop/office/printer/audio bloat" \
    '^[[:space:]]*(linux-firmware|libreoffice|cups|system-config-printer|bluez|brightnessctl|ddcutil|asdcontrol|bolt|wireless-regdb|networkmanager|plymouth|greetd|omarchy-boot-secure|omarchy-screensaver|omarchy-splashd|omarchy-themes-intros|omarchy-themes-loops|obsidian|localsend|superwhisper-bin|fcitx5|alsa-utils|wireplumber|pamixer|rtkit|gpu-screen-recorder|cliamp|flowtunes|fantasi|omacalc|omacut|omawrite|omaview|omasnap|monologue|folio|hype|plain|signed|pinta|papers|aether|quickshell|sway|gvfs-|udisks2|gnome-disk-utility|ssh-tpm-agent|omarchy-local-ai|steam|spotify|1password|vlc|gimp|kdenlive|obs-studio|thunderbird)' \
    "$PKG_LIST"

  # Cloud-init, systemd, ACPI, vkms, and live EC2 regression checks
  assert_grep "cloud-init datasource_list uses single-line YAML flow sequence for ds-identify" '^datasource_list:[[:space:]]*\[.*NoCloud.*Ec2.*GCE.*Azure.*\]' "$CLOUD_CFG/cloud.cfg.d/99-omarchy.cfg"
  assert_not_grep "BIOS-only DigitalOcean removed from cloud-init datasource_list" 'DigitalOcean' "$CLOUD_CFG/cloud.cfg.d/99-omarchy.cfg"
  assert_grep "cloud-init config enables growpart/resizefs" 'growpart|resize_rootfs' "$CLOUD_CFG/cloud.cfg.d/99-omarchy.cfg"
  assert_grep "logind drop-in enables ACPI HandlePowerKey=poweroff" '^HandlePowerKey=poweroff$' "$CLOUD_CFG/logind.conf.d/90-omarchy-cloud.conf"
  assert_grep "pacman keyring provisioning ordered before cloud-config and cloud-final" '^Before=cloud-config\.service cloud-final\.service$' "$CLOUD_CFG/systemd/omarchy-provision-hardware.service.d/10-omarchy-cloud.conf"
  assert_grep "cloud-config.service requires omarchy-provision-hardware.service" '^Requires=omarchy-provision-hardware\.service$' "$CLOUD_CFG/systemd/cloud-config.service.d/10-omarchy-cloud.conf"
  assert_grep "cloud-final.service requires omarchy-provision-hardware.service" '^Requires=omarchy-provision-hardware\.service$' "$CLOUD_CFG/systemd/cloud-final.service.d/10-omarchy-cloud.conf"
  assert_grep "sshdgenkeys.service masked in builder" 'ln -sfn /dev/null "[$]mount_root/etc/systemd/system/sshdgenkeys\.service"' "$BUILD_SH"
  assert_grep "vkms udev rule uses valid ENV{DEVTYPE} and creates /dev/dri/vkms symlink" 'ENV\{DEVTYPE\}=="drm_minor".*KERNELS=="vkms\*".*SYMLINK\+="dri/vkms"' "$CLOUD_CFG/udev/70-omarchy-vkms.rules"
  if command -v udevadm >/dev/null 2>&1; then
    if udev_out=$(udevadm verify "$CLOUD_CFG"/udev/*.rules 2>&1); then
      pass "udevadm verify passes on all cloud udev rules"
    else
      fail "udevadm verify failed on cloud udev rules: $udev_out"
    fi
  else
    skip "udevadm not available to verify cloud udev rules"
  fi
  assert_grep "omarchy-tiny-headless pins AQ_DRM_DEVICES to /dev/dri/vkms" 'AQ_DRM_DEVICES=/dev/dri/vkms' "$CLOUD_CFG/systemd/omarchy-tiny-headless.service"
  assert_grep "omarchy-tiny-headless drop-in sets StartLimitBurst and AQ_DRM_DEVICES" 'StartLimitBurst=5' "$CLOUD_CFG/systemd/user/omarchy-tiny-headless.service.d/10-omarchy-cloud.conf"
  assert_grep "fallback omarchy-tiny-headless.service bounds crash restarts" 'StartLimitIntervalSec=60' "$CLOUD_CFG/systemd/omarchy-tiny-headless.service"
  assert_not_grep "fallback omarchy-tiny-headless.service avoids silent ConditionPathExists race" 'ConditionPathExists=/dev/dri/card0' "$CLOUD_CFG/systemd/omarchy-tiny-headless.service"
  assert_not_grep "omarchy-cloud-tiny-setup.service has no one-shot disk-wide ConditionPathExists stamp gate" 'ConditionPathExists=' "$CLOUD_CFG/systemd/omarchy-cloud-tiny-setup.service"
  assert_grep "omarchy-cloud-tiny-setup.service orders after seatd.service" 'After=.*seatd\.service' "$CLOUD_CFG/systemd/omarchy-cloud-tiny-setup.service"
  assert_grep "builder pre-seeds Tokyo Night foot.ini in /etc/skel" 'etc/skel/\.local/state/omarchy/current/theme/foot\.ini' "$BUILD_SH"
  assert_grep "builder seeds unlocked passwordless default keyring in /etc/skel" 'etc/skel/\.local/share/keyrings/Default_keyring\.keyring' "$BUILD_SH"
  assert_grep "omarchy-cloud-tiny-setup seeds unlocked passwordless default keyring" 'Default_keyring\.keyring' "$CLOUD_CFG/bin/omarchy-cloud-tiny-setup"
  assert_grep "omarchy-cloud-tiny-setup invokes real headless omarchy-theme-set" 'OMARCHY_THEME_HEADLESS=1' "$CLOUD_CFG/bin/omarchy-cloud-tiny-setup"
  assert_grep "omarchy-cloud-tiny-exec invokes real headless omarchy-theme-set" 'OMARCHY_THEME_HEADLESS=1' "$CLOUD_CFG/bin/omarchy-cloud-tiny-exec"
  assert_grep "omarchy-cloud-tiny-setup serializes theme init with cloud-theme-init.lock" 'cloud-theme-init\.lock' "$CLOUD_CFG/bin/omarchy-cloud-tiny-setup"
  assert_grep "omarchy-cloud-tiny-exec serializes theme init with cloud-theme-init.lock" 'cloud-theme-init\.lock' "$CLOUD_CFG/bin/omarchy-cloud-tiny-exec"
  assert_grep "omarchy-cloud-publish-aws runs EBS Direct Python helper unbuffered (-u)" 'python3 -u -' "$REPO_ROOT/bin/omarchy-cloud-publish-aws"
  assert_grep "builder NoExtract excludes omarchy-boot-systemd snapper backend marker" 'usr/lib/snapper/plugins/20-omarchy-boot' "$BUILD_SH"
  assert_not_grep "sysctl drop-in does not set ineffective vm.swappiness" '^vm\.swappiness' "$CLOUD_CFG/sysctl.d/90-omarchy-cloud.conf"
  # shellcheck disable=SC2016 # regex intentionally matches literal $PATH / ${PATH
  assert_grep "environment.d preserves mise/local user PATH entries" 'mise/shims|\$PATH|\$\{PATH' "$CLOUD_CFG/environment.d/50-omarchy-cloud.conf"
fi

echo "=== 5. Functional unit tests for cloud runtime helpers ==="
# 5a. omarchy-cloud-tiny-setup: custom username + default omarchy + per-instance stamping
TINY_ROOT="$WORK_DIR/tiny-root"
mkdir -p \
  "$TINY_ROOT/etc/skel/.config/hypr" \
  "$TINY_ROOT/etc/skel/.local/state/omarchy/current/theme" \
  "$TINY_ROOT/usr/share/omarchy/themes/tokyo-night" \
  "$TINY_ROOT/var/lib/cloud/data" \
  "$TINY_ROOT/home/omarchy" \
  "$TINY_ROOT/home/customdev"
cp "$CLOUD_CFG/skel/foot.ini" "$TINY_ROOT/etc/skel/.local/state/omarchy/current/theme/foot.ini"
printf '# bashrc\n' >"$TINY_ROOT/etc/skel/.bashrc"
printf '# hypr\n' >"$TINY_ROOT/etc/skel/.config/hypr/hyprland.conf"
printf '%s\n' '-- default monitors without Virtual-1' >"$TINY_ROOT/etc/skel/.config/hypr/monitors.lua"
printf 'iid-instance-001\n' >"$TINY_ROOT/var/lib/cloud/data/instance-id"
uid_now=$(id -u)
gid_now=$(id -g)
cat >"$TINY_ROOT/etc/passwd" <<EOF
root:x:0:0:root:/root:/bin/bash
omarchy:x:${uid_now}:${gid_now}:Omarchy Cloud User:/home/omarchy:/bin/bash
customdev:x:${uid_now}:${gid_now}:Custom Dev:/home/customdev:/bin/bash
nobody:x:65534:65534:Nobody:/:/usr/bin/nologin
EOF
# Only run user/home ownership logic when current uid is in 1000..65533; otherwise pick 1000 via root check.
if (( uid_now >= 1000 && uid_now < 65534 )); then
  OMARCHY_CLOUD_ROOT="$TINY_ROOT" "$CLOUD_CFG/bin/omarchy-cloud-tiny-setup"
  if [[ -f "$TINY_ROOT/home/customdev/.local/state/omarchy/tiny" ]] &&
     [[ -s "$TINY_ROOT/home/customdev/.bashrc" ]] &&
     [[ -s "$TINY_ROOT/home/customdev/.local/state/omarchy/current/theme/foot.ini" ]] &&
     [[ -s "$TINY_ROOT/home/customdev/.local/share/keyrings/Default_keyring.keyring" ]] &&
     [[ -f "$TINY_ROOT/home/customdev/.config/hypr/hyprland.conf" ]] &&
     grep -q 'output = "Virtual-1", mode = "1920x1080@60"' "$TINY_ROOT/home/customdev/.config/hypr/monitors.lua" &&
     grep -q 'hl.env("GDK_SCALE", "1")' "$TINY_ROOT/home/customdev/.config/hypr/monitors.lua" &&
     [[ -L "$TINY_ROOT/home/customdev/.config/omarchy/current/theme" ]] &&
     [[ -f "$TINY_ROOT/var/lib/systemd/linger/customdev" ]] &&
     [[ -f "$TINY_ROOT/var/lib/omarchy/cloud-tiny-users/iid-instance-001/customdev" ]] &&
     [[ -f "$TINY_ROOT/var/lib/omarchy/cloud-tiny-users/iid-instance-001/omarchy" ]]; then
    pass "omarchy-cloud-tiny-setup provisions custom & default users (.bashrc, monitors.lua Virtual-1, foot.ini, keyring, hypr, theme, linger, per-instance stamp)"
  else
    fail "omarchy-cloud-tiny-setup failed to provision custom/default users cleanly"
  fi
  # Simulate cloned instance with new instance-id and a new user
  printf 'iid-instance-002\n' >"$TINY_ROOT/var/lib/cloud/data/instance-id"
  mkdir -p "$TINY_ROOT/home/seconddev"
  printf 'seconddev:x:%s:%s:Second Dev:/home/seconddev:/bin/bash\n' "$uid_now" "$gid_now" >>"$TINY_ROOT/etc/passwd"
  OMARCHY_CLOUD_ROOT="$TINY_ROOT" "$CLOUD_CFG/bin/omarchy-cloud-tiny-setup"
  if [[ -f "$TINY_ROOT/var/lib/omarchy/cloud-tiny-users/iid-instance-002/seconddev" ]] &&
     [[ -f "$TINY_ROOT/var/lib/systemd/linger/seconddev" ]] &&
     [[ -s "$TINY_ROOT/home/seconddev/.local/state/omarchy/current/theme/foot.ini" ]]; then
    pass "omarchy-cloud-tiny-setup enrolls new users on cloned instance IDs"
  else
    fail "omarchy-cloud-tiny-setup failed to enroll new user on new instance ID"
  fi
  # Partial user .config/hypr fixture: existing custom hyprland.conf preserved while missing monitors.lua is seeded & repaired
  mkdir -p "$TINY_ROOT/home/partialdev/.config/hypr"
  printf '# custom user hyprland\n' >"$TINY_ROOT/home/partialdev/.config/hypr/hyprland.conf"
  printf 'partialdev:x:%s:%s:Partial Dev:/home/partialdev:/bin/bash\n' "$uid_now" "$gid_now" >>"$TINY_ROOT/etc/passwd"
  OMARCHY_CLOUD_ROOT="$TINY_ROOT" "$CLOUD_CFG/bin/omarchy-cloud-tiny-setup"
  if grep -qx '# custom user hyprland' "$TINY_ROOT/home/partialdev/.config/hypr/hyprland.conf" &&
     grep -q 'output = "Virtual-1", mode = "1920x1080@60"' "$TINY_ROOT/home/partialdev/.config/hypr/monitors.lua" &&
     grep -q 'hl.env("GDK_SCALE", "1")' "$TINY_ROOT/home/partialdev/.config/hypr/monitors.lua"; then
    pass "omarchy-cloud-tiny-setup recursively seeds missing monitors.lua into partial .config/hypr without overwriting user files"
  else
    fail "omarchy-cloud-tiny-setup failed partial .config/hypr recursive merge"
  fi
  # Symlinked monitors.lua and existing Default_keyring.keyring (with missing selector) must never be mutated/truncated
  mkdir -p "$TINY_ROOT/home/symdev/.config/hypr" "$TINY_ROOT/home/symdev/.local/share/keyrings"
  printf '%s\n' '-- external dotfile target' >"$WORK_DIR/external-monitors.lua"
  ln -sfn "$WORK_DIR/external-monitors.lua" "$TINY_ROOT/home/symdev/.config/hypr/monitors.lua"
  printf '[keyring]\ndisplay-name=Existing\nsecret-entry=keep-me\n' >"$TINY_ROOT/home/symdev/.local/share/keyrings/Default_keyring.keyring"
  printf 'symdev:x:%s:%s:Symlink Dev:/home/symdev:/bin/bash\n' "$uid_now" "$gid_now" >>"$TINY_ROOT/etc/passwd"
  OMARCHY_CLOUD_ROOT="$TINY_ROOT" "$CLOUD_CFG/bin/omarchy-cloud-tiny-setup"
  if [[ -L "$TINY_ROOT/home/symdev/.config/hypr/monitors.lua" ]] &&
     ! grep -q 'Virtual-1' "$WORK_DIR/external-monitors.lua" &&
     grep -qx 'secret-entry=keep-me' "$TINY_ROOT/home/symdev/.local/share/keyrings/Default_keyring.keyring" &&
     [[ $(<"$TINY_ROOT/home/symdev/.local/share/keyrings/default") == "Default_keyring" ]]; then
    pass "omarchy-cloud-tiny-setup skips symlinked monitors.lua and preserves existing Default_keyring.keyring when restoring default selector"
  else
    fail "omarchy-cloud-tiny-setup mutated symlinked monitors.lua or truncated existing Default_keyring.keyring"
  fi
  # Symlinked .config and .local ancestors must never be traversed or populated
  mkdir -p "$TINY_ROOT/home/symancestordev" "$WORK_DIR/ext-config" "$WORK_DIR/ext-local"
  ln -sfn "$WORK_DIR/ext-config" "$TINY_ROOT/home/symancestordev/.config"
  ln -sfn "$WORK_DIR/ext-local" "$TINY_ROOT/home/symancestordev/.local"
  printf 'symancestordev:x:%s:%s:Symlink Ancestor Dev:/home/symancestordev:/bin/bash\n' "$uid_now" "$gid_now" >>"$TINY_ROOT/etc/passwd"
  OMARCHY_CLOUD_ROOT="$TINY_ROOT" "$CLOUD_CFG/bin/omarchy-cloud-tiny-setup"
  if [[ -z $(find "$WORK_DIR/ext-config" "$WORK_DIR/ext-local" -mindepth 1 -print -quit) ]]; then
    pass "omarchy-cloud-tiny-setup leaves external targets of symlinked .config and .local empty"
  else
    fail "omarchy-cloud-tiny-setup wrote into external targets of symlinked .config or .local"
  fi
else
  skip "omarchy-cloud-tiny-setup chown test skipped for non-human UID $uid_now"
fi

# 5a2. Concurrent theme initialization serialization (even when omarchy-theme-set reopens FD 9)
THEME_RACE_HOME="$WORK_DIR/theme-race-home"
THEME_RACE_RUNTIME="$WORK_DIR/theme-race-runtime"
THEME_RACE_OMARCHY="$WORK_DIR/theme-race-omarchy"
THEME_RACE_LOG="$WORK_DIR/theme-race.log"
mkdir -p "$THEME_RACE_HOME" "$THEME_RACE_RUNTIME" "$THEME_RACE_OMARCHY/bin"
cat >"$THEME_RACE_OMARCHY/bin/omarchy-theme-default" <<'MOCK'
#!/bin/bash
echo "tokyo-night"
MOCK
cat >"$THEME_RACE_OMARCHY/bin/omarchy-theme-set" <<'MOCK'
#!/bin/bash
exec 9>/dev/null
echo "RUN:$1" >>"$THEME_RACE_LOG"
sleep 0.2
mkdir -p "$HOME/.local/state/omarchy/current/theme"
printf '%s\n' "$1" >"$HOME/.local/state/omarchy/current/theme.name"
MOCK
chmod +x "$THEME_RACE_OMARCHY/bin/omarchy-theme-default" "$THEME_RACE_OMARCHY/bin/omarchy-theme-set"
: >"$THEME_RACE_LOG"
HOME="$THEME_RACE_HOME" XDG_RUNTIME_DIR="$THEME_RACE_RUNTIME" OMARCHY_PATH="$THEME_RACE_OMARCHY" \
  THEME_RACE_LOG="$THEME_RACE_LOG" "$CLOUD_CFG/bin/omarchy-cloud-tiny-exec" true &
pid_t1=$!
HOME="$THEME_RACE_HOME" XDG_RUNTIME_DIR="$THEME_RACE_RUNTIME" OMARCHY_PATH="$THEME_RACE_OMARCHY" \
  THEME_RACE_LOG="$THEME_RACE_LOG" "$CLOUD_CFG/bin/omarchy-cloud-tiny-exec" true &
pid_t2=$!
rc_t1=0; wait "$pid_t1" || rc_t1=$?
rc_t2=0; wait "$pid_t2" || rc_t2=$?
run_count=$(wc -l <"$THEME_RACE_LOG" | tr -d ' ')
if (( rc_t1 == 0 && rc_t2 == 0 && run_count == 1 )) &&
   [[ $(<"$THEME_RACE_HOME/.local/state/omarchy/current/theme.name") == "tokyo-night" ]]; then
  pass "omarchy-cloud-tiny-exec serializes concurrent theme init via FD 7 even when omarchy-theme-set reopens FD 9"
else
  fail "concurrent theme init race detected (rc1=$rc_t1 rc2=$rc_t2 runs=$run_count)"
fi

# 5b. omarchy-cloud-seal functional test against fake root
SEAL_ROOT="$WORK_DIR/seal-root"
mkdir -p \
  "$SEAL_ROOT/etc/ssh" \
  "$SEAL_ROOT/etc/pacman.d/gnupg" \
  "$SEAL_ROOT/etc/systemd/network" \
  "$SEAL_ROOT/run/systemd/network" \
  "$SEAL_ROOT/var/lib/tailscale" \
  "$SEAL_ROOT/var/lib/waagent" \
  "$SEAL_ROOT/var/lib/systemd/linger" \
  "$SEAL_ROOT/var/lib/omarchy/cloud-tiny-users/iid-1" \
  "$SEAL_ROOT/var/lib/omarchy/image" \
  "$SEAL_ROOT/var/lib/cloud/instances/iid-1" \
  "$SEAL_ROOT/boot/loader" \
  "$SEAL_ROOT/root/.ssh" \
  "$SEAL_ROOT/home/omarchy/.ssh"
printf '1234567890abcdef1234567890abcdef\n' >"$SEAL_ROOT/etc/machine-id"
printf 'ssh-ed25519 AAAA test@host\n' >"$SEAL_ROOT/home/omarchy/.ssh/authorized_keys"
printf 'ssh-ed25519 AAAA root@host\n' >"$SEAL_ROOT/root/.ssh/authorized_keys"
printf 'PRIVATE\n' >"$SEAL_ROOT/etc/ssh/ssh_host_ed25519_key"
printf '[Match]\nName=ens5\n' >"$SEAL_ROOT/etc/systemd/network/10-cloud-init-ens5.network"
printf '[NetDev]\nName=bond0\n' >"$SEAL_ROOT/etc/systemd/network/10-cloud-init-bond0.netdev"
printf '[Match]\nName=ens5\n' >"$SEAL_ROOT/run/systemd/network/20-cloud-dhcp.network"
printf '<Environment/>\n' >"$SEAL_ROOT/var/lib/waagent/ovf-env.xml"
printf 'TS\n' >"$SEAL_ROOT/var/lib/tailscale/tailscaled.state"
printf 'GPG\n' >"$SEAL_ROOT/etc/pacman.d/gnupg/pubring.gpg"
touch "$SEAL_ROOT/var/lib/systemd/linger/omarchy" "$SEAL_ROOT/boot/loader/random-seed"
printf 'format=1\nplatform=x86\nprofile=cloud\n' >"$SEAL_ROOT/var/lib/omarchy/image/target.booted"
printf 'omarchy:x:1000:1000::/home/omarchy:/bin/bash\n' >"$SEAL_ROOT/etc/passwd"

seal_out=$("$CLOUD_CFG/bin/omarchy-cloud-seal" --root "$SEAL_ROOT")
if [[ $seal_out != *"[dry-run]"* ]] &&
   [[ -f "$SEAL_ROOT/etc/machine-id" && ! -s "$SEAL_ROOT/etc/machine-id" ]] &&
   [[ ! -e "$SEAL_ROOT/home/omarchy/.ssh/authorized_keys" ]] &&
   [[ ! -e "$SEAL_ROOT/root/.ssh/authorized_keys" ]] &&
   [[ ! -e "$SEAL_ROOT/etc/ssh/ssh_host_ed25519_key" ]] &&
   [[ ! -e "$SEAL_ROOT/etc/systemd/network/10-cloud-init-ens5.network" ]] &&
   [[ ! -e "$SEAL_ROOT/etc/systemd/network/10-cloud-init-bond0.netdev" ]] &&
   [[ ! -e "$SEAL_ROOT/run/systemd/network/20-cloud-dhcp.network" ]] &&
   [[ ! -e "$SEAL_ROOT/var/lib/waagent/ovf-env.xml" ]] &&
   [[ ! -e "$SEAL_ROOT/var/lib/tailscale/tailscaled.state" ]] &&
   [[ ! -e "$SEAL_ROOT/etc/pacman.d/gnupg" ]] &&
   [[ ! -e "$SEAL_ROOT/var/lib/systemd/linger/omarchy" ]] &&
   [[ ! -e "$SEAL_ROOT/var/lib/omarchy/cloud-tiny-users" ]] &&
   [[ ! -e "$SEAL_ROOT/boot/loader/random-seed" ]] &&
   [[ -f "$SEAL_ROOT/var/lib/omarchy/image/target" ]] &&
   [[ -e "$SEAL_ROOT/var/lib/omarchy/image/pacman-keyring" ]]; then
  pass "omarchy-cloud-seal wipes all per-instance state (including .network/.netdev and waagent), avoids false [dry-run] banner, and re-arms pacman keyring + target"
else
  fail "omarchy-cloud-seal left stale per-instance state or printed wrong banner"
fi

if SUDO_USER=packer-build "$CLOUD_CFG/bin/omarchy-cloud-seal" --dry-run --remove-user packer-build >/dev/null 2>&1; then
  fail "omarchy-cloud-seal did not reject --remove-user matching active SUDO_USER"
else
  pass "omarchy-cloud-seal rejects --remove-user matching active SUDO_USER"
fi

# 5c. omarchy-cloud-network-fallback functional test (multi-NIC, zero-NIC no-wildcard, hotplug, & cloud-init precedence)
NET_ROOT="$WORK_DIR/net-root"
FAKE_SYS_NET="$WORK_DIR/fake-sys-net"
EMPTY_SYS_NET="$WORK_DIR/empty-sys-net"
mkdir -p "$NET_ROOT/etc/systemd/network" "$NET_ROOT/run/systemd/network" "$EMPTY_SYS_NET" \
  "$FAKE_SYS_NET/lo" "$FAKE_SYS_NET/ens5/device" "$FAKE_SYS_NET/ens6/device"
printf '772\n' >"$FAKE_SYS_NET/lo/type"; printf '1\n' >"$FAKE_SYS_NET/lo/ifindex"
printf '1\n' >"$FAKE_SYS_NET/ens5/type"; printf '2\n' >"$FAKE_SYS_NET/ens5/ifindex"
printf '1\n' >"$FAKE_SYS_NET/ens6/type"; printf '3\n' >"$FAKE_SYS_NET/ens6/ifindex"

OMARCHY_CLOUD_ROOT="$NET_ROOT" OMARCHY_CLOUD_SYS_NET="$EMPTY_SYS_NET" OMARCHY_CLOUD_NIC_WAIT_SEC=0 \
  "$CLOUD_CFG/bin/omarchy-cloud-network-fallback" 2>/dev/null
if [[ ! -e "$NET_ROOT/run/systemd/network/20-cloud-dhcp.network" ]]; then
  pass "omarchy-cloud-network-fallback never emits wildcard Name=en* eth* when zero NICs are present"
else
  fail "omarchy-cloud-network-fallback emitted a fallback file with zero NICs present"
fi

# Concurrent hotplug events must serialize via flock and pick the primary lowest-ifindex NIC (ens5)
OMARCHY_CLOUD_ROOT="$NET_ROOT" OMARCHY_CLOUD_SYS_NET="$FAKE_SYS_NET" \
  "$CLOUD_CFG/bin/omarchy-cloud-network-fallback" --hotplug-interface ens6 &
pid_h1=$!
OMARCHY_CLOUD_ROOT="$NET_ROOT" OMARCHY_CLOUD_SYS_NET="$FAKE_SYS_NET" \
  "$CLOUD_CFG/bin/omarchy-cloud-network-fallback" --hotplug-interface ens5 &
pid_h2=$!
rc_h1=0; wait "$pid_h1" || rc_h1=$?
rc_h2=0; wait "$pid_h2" || rc_h2=$?
if (( rc_h1 == 0 && rc_h2 == 0 )) &&
   grep -qx 'Name=ens5' "$NET_ROOT/run/systemd/network/20-cloud-dhcp.network" &&
   ! grep -q 'ens6' "$NET_ROOT/run/systemd/network/20-cloud-dhcp.network"; then
  pass "omarchy-cloud-network-fallback concurrent hotplug serializes via flock (both workers rc=0) and stays pinned to primary NIC (ens5)"
else
  fail "omarchy-cloud-network-fallback concurrent hotplug failed (rc1=$rc_h1 rc2=$rc_h2)"
fi
rm -f "$NET_ROOT/run/systemd/network/20-cloud-dhcp.network"

OMARCHY_CLOUD_ROOT="$NET_ROOT" OMARCHY_CLOUD_SYS_NET="$FAKE_SYS_NET" "$CLOUD_CFG/bin/omarchy-cloud-network-fallback"
if grep -qx 'Name=ens5' "$NET_ROOT/run/systemd/network/20-cloud-dhcp.network" &&
   ! grep -q 'ens6' "$NET_ROOT/run/systemd/network/20-cloud-dhcp.network"; then
  pass "omarchy-cloud-network-fallback scopes DHCP fallback to primary NIC (ens5) only on multi-NIC host"
else
  fail "omarchy-cloud-network-fallback did not scope fallback to primary NIC"
fi

printf '[Match]\nName=ens5\n' >"$NET_ROOT/etc/systemd/network/10-cloud-init-ens5.network"
OMARCHY_CLOUD_ROOT="$NET_ROOT" OMARCHY_CLOUD_SYS_NET="$FAKE_SYS_NET" "$CLOUD_CFG/bin/omarchy-cloud-network-fallback"
if [[ ! -e "$NET_ROOT/run/systemd/network/20-cloud-dhcp.network" ]]; then
  pass "omarchy-cloud-network-fallback removes fallback when cloud-init rendered 10-cloud-init-*.network"
else
  fail "omarchy-cloud-network-fallback kept fallback despite 10-cloud-init-*.network"
fi

# 5d. omarchy-cloud-boot-guard functional test (channel switch / pacman.conf rewrite / monitors.lua)
GUARD_ROOT="$WORK_DIR/guard-root"
mkdir -p "$GUARD_ROOT/etc/pacman.d/hooks" "$GUARD_ROOT/etc/skel/.config/hypr" "$GUARD_ROOT/usr/lib/snapper/plugins" "$GUARD_ROOT/var/lib/omarchy/image"
printf 'format=1\nplatform=x86\nprofile=cloud\n' >"$GUARD_ROOT/var/lib/omarchy/image/target.booted"
printf '[options]\nHoldPkg = pacman glibc\n' >"$GUARD_ROOT/etc/pacman.conf"
printf '%s\n' '-- overwritten by omarchy-settings upgrade' >"$GUARD_ROOT/etc/skel/.config/hypr/monitors.lua"
touch "$GUARD_ROOT/usr/lib/snapper/plugins/20-omarchy-boot" "$GUARD_ROOT/etc/pacman.d/hooks/90-mkinitcpio-install.hook"
OMARCHY_CLOUD_ROOT="$GUARD_ROOT" "$CLOUD_CFG/bin/omarchy-cloud-boot-guard"
if grep -q '^NoExtract = .*usr/lib/snapper/plugins/20-omarchy-boot' "$GUARD_ROOT/etc/pacman.conf" &&
   grep -q 'output = "Virtual-1", mode = "1920x1080@60"' "$GUARD_ROOT/etc/skel/.config/hypr/monitors.lua" &&
   grep -q 'hl.env("GDK_SCALE", "1")' "$GUARD_ROOT/etc/skel/.config/hypr/monitors.lua" &&
   [[ ! -e "$GUARD_ROOT/usr/lib/snapper/plugins/20-omarchy-boot" ]] &&
   [[ ! -e "$GUARD_ROOT/etc/pacman.d/hooks/90-mkinitcpio-install.hook" ]]; then
  pass "omarchy-cloud-boot-guard restores NoExtract, preserves Virtual-1 monitors.lua, and strips desktop UKI hooks on cloud images"
else
  fail "omarchy-cloud-boot-guard failed to protect cloud NoExtract/boot hooks/monitors.lua"
fi

echo "=== 6. CLI --dry-run, exporter & mocked publisher regression tests ==="
RAW_X86="$WORK_DIR/omarchy-tiny-cloud-2026.12.16-x86_64.raw"
RAW_ARM="$WORK_DIR/omarchy-tiny-cloud-2026.12.16-aarch64.raw"
truncate -s $((2 * 1024 * 1024)) "$RAW_X86"
truncate -s $((2 * 1024 * 1024)) "$RAW_ARM"

# Write a minimal valid GPT table onto RAW_X86 (2 MiB) so GPT relocation tests exercise real GPT headers!
if command -v sfdisk >/dev/null 2>&1; then
  printf 'label: gpt\nstart=2048, size=1024, type=U\n' | sfdisk --quiet "$RAW_X86" >/dev/null
fi
RAW_X86_SHA=$(sha256sum "$RAW_X86" | awk '{print $1}')
cat >"$RAW_X86.buildinfo" <<EOF
commit=deadbeef1234
channel=stable
arch=x86_64
version=2026.12.16
kernel=linux-lts
filesystem=ext4
disk_size=12G
source_date_epoch=1765843200
sha256=$RAW_X86_SHA
EOF

RAW_ARM_SHA=$(sha256sum "$RAW_ARM" | awk '{print $1}')
cat >"$RAW_ARM.buildinfo" <<EOF
commit=deadbeef1234
channel=edge
arch=aarch64
version=2026.12.16-edge
kernel=linux-omarchy
filesystem=ext4
disk_size=12G
source_date_epoch=1765843200
sha256=$RAW_ARM_SHA
EOF

# 6a. bin/omarchy-cloud-make --dry-run (x86_64 and aarch64)
if [[ -x $MAKE_BIN ]]; then
  if out=$("$MAKE_BIN" --dry-run --arch x86_64 --version 2026.12.16 2>&1); then
    if grep -q "omarchy-tiny-cloud-2026.12.16-x86_64.raw" <<<"$out"; then
      pass "omarchy-cloud-make --dry-run (x86_64)"
    else
      fail "omarchy-cloud-make --dry-run (x86_64) missing expected output path"
    fi
  else
    fail "omarchy-cloud-make --dry-run (x86_64) exited non-zero: $out"
  fi

  if out=$("$MAKE_BIN" --dry-run --arch aarch64 --edge --version 2026.12.16-edge 2>&1); then
    if grep -q "omarchy-tiny-cloud-2026.12.16-edge-aarch64.raw" <<<"$out"; then
      pass "omarchy-cloud-make --dry-run (aarch64)"
    else
      fail "omarchy-cloud-make --dry-run (aarch64) missing expected output path"
    fi
  else
    fail "omarchy-cloud-make --dry-run (aarch64) exited non-zero: $out"
  fi
fi

# 6b. bin/omarchy-cloud-export --dry-run + real raw.zst & gcp export
EXPORT_BIN="$REPO_ROOT/bin/omarchy-cloud-export"
if [[ -x $EXPORT_BIN ]]; then
  exp_dry=$("$EXPORT_BIN" --dry-run --formats all --sign "$RAW_X86")
  if grep -q "qemu-img convert -f raw -O qcow2" <<<"$exp_dry" &&
     grep -q "tar --format=oldgnu" <<<"$exp_dry" &&
     grep -q "qemu-img convert -f raw -O vpc -o subformat=fixed,force_size" <<<"$exp_dry" &&
     grep -q "omarchy-iso-sign" <<<"$exp_dry"; then
    pass "omarchy-cloud-export --dry-run --formats all --sign (x86_64)"
  else
    fail "omarchy-cloud-export --dry-run missing expected format commands"
  fi

  exp_dry_arm=$("$EXPORT_BIN" --dry-run --formats all "$RAW_ARM")
  if grep -q '"arch": "aarch64"' <<<"$exp_dry_arm" && grep -q '"channel": "edge"' <<<"$exp_dry_arm"; then
    pass "omarchy-cloud-export --dry-run metadata from .buildinfo (aarch64/edge)"
  else
    fail "omarchy-cloud-export --dry-run failed to parse aarch64 .buildinfo"
  fi

  # Real export for gcp + raw.zst (does not require qemu-img)
  OUT_DIR="$WORK_DIR/exports"
  "$EXPORT_BIN" --formats gcp,raw.zst --fast --output-dir "$OUT_DIR" "$RAW_X86" >/dev/null
  GCP_TAR="$OUT_DIR/omarchy-tiny-cloud-2026.12.16-x86_64-gcp.tar.gz"
  ZST_IMG="$OUT_DIR/omarchy-tiny-cloud-2026.12.16-x86_64.raw.zst"
  MANIFEST="$OUT_DIR/omarchy-tiny-cloud-2026.12.16-x86_64.manifest.json"

  if (cd "$OUT_DIR" && sha256sum -c "$(basename "$GCP_TAR").sha256" "$(basename "$ZST_IMG").sha256" >/dev/null); then
    pass "omarchy-cloud-export real gcp + raw.zst checksums verified"
  else
    fail "omarchy-cloud-export checksum sidecar verification failed"
  fi

  # Verify GNU oldgnu sparse tar format & 1 GiB aligned disk.raw + valid JSON manifest
  python3 - "$GCP_TAR" "$MANIFEST" <<'PYEOF'
import gzip, json, sys

gcp_tar, manifest_path = sys.argv[1:3]
with gzip.open(gcp_tar, "rb") as gz:
    hdr = gz.read(512)

name = hdr[:100].rstrip(b"\0")
magic = hdr[257:265]
typeflag = hdr[156:157]
assert name == b"disk.raw", f"unexpected tar entry name: {name!r}"
assert magic == b"ustar  \x00", f"expected oldgnu magic, got {magic!r}"
assert typeflag == b"S", f"expected GNU sparse typeflag b'S', got {typeflag!r}"

with open(manifest_path, "r", encoding="utf-8") as fh:
    m = json.load(fh)
assert m["schema_version"] == 1
assert m["dry_run"] is False
assert m["metadata"]["arch"] == "x86_64"
assert m["metadata"]["version"] == "2026.12.16"
assert len(m["artifacts"]) == 2
PYEOF
  pass "GCP tarball verified oldgnu sparse format (ustar  \\0, type S, disk.raw) & manifest JSON valid"

  # Verify backup GPT header was relocated cleanly when 2 MiB image was padded to 1 GiB
  if command -v sfdisk >/dev/null 2>&1; then
    EXTRACT_DIR="$WORK_DIR/gcp-extract"
    mkdir -p "$EXTRACT_DIR"
    tar -xzf "$GCP_TAR" -C "$EXTRACT_DIR" disk.raw
    extracted_size=$(stat -c '%s' "$EXTRACT_DIR/disk.raw")
    if (( extracted_size == 1024 * 1024 * 1024 )) && sfdisk --verify "$EXTRACT_DIR/disk.raw" >/dev/null 2>&1; then
      pass "GCP 1 GiB-padded disk.raw passes sfdisk --verify (backup GPT relocated)"
    else
      fail "GCP extracted disk.raw failed 1 GiB alignment or GPT verification (size=$extracted_size)"
    fi
    rm -rf "$EXTRACT_DIR"
  fi

  # Negative test: corrupt .buildinfo sha256 must fail unless --skip-verify
  cp "$RAW_X86" "$WORK_DIR/bad.raw"
  printf 'sha256=0000000000000000000000000000000000000000000000000000000000000000\n' >"$WORK_DIR/bad.raw.buildinfo"
  if "$EXPORT_BIN" --formats raw.zst --fast "$WORK_DIR/bad.raw" >/dev/null 2>&1; then
    fail "omarchy-cloud-export did not reject mismatched .buildinfo sha256"
  else
    pass "omarchy-cloud-export rejects mismatched .buildinfo sha256"
  fi

  # Negative test: missing checksum sidecars must fail unless --skip-verify
  cp "$RAW_X86" "$WORK_DIR/nosidecar.raw"
  if "$EXPORT_BIN" --formats raw.zst --fast "$WORK_DIR/nosidecar.raw" >/dev/null 2>&1; then
    fail "omarchy-cloud-export did not reject missing .buildinfo/.sha256 sidecars"
  else
    pass "omarchy-cloud-export rejects missing .buildinfo/.sha256 unless --skip-verify"
  fi

  # Negative test: conflicting .buildinfo and .sha256 sidecars must fail
  cp "$RAW_X86" "$WORK_DIR/conflict.raw"
  cp "$RAW_X86.buildinfo" "$WORK_DIR/conflict.raw.buildinfo"
  printf '0000000000000000000000000000000000000000000000000000000000000000  conflict.raw\n' >"$WORK_DIR/conflict.raw.sha256"
  if "$EXPORT_BIN" --formats raw.zst --fast "$WORK_DIR/conflict.raw" >/dev/null 2>&1; then
    fail "omarchy-cloud-export did not reject conflicting .buildinfo and .sha256"
  else
    pass "omarchy-cloud-export rejects conflicting .buildinfo and .sha256 sidecars"
  fi

  # Negative test: --package-dir on aarch64 must reject any unlisted package archive absent from SHA256SUMS,
  # including archives mentioned only in a comment line (which sha256sum --check ignores).
  BAD_PKG_DIR="$WORK_DIR/bad-pkg-dir"
  mkdir -p "$BAD_PKG_DIR"
  printf 'verified-pkg\n' >"$BAD_PKG_DIR/good-1.0-1-aarch64.pkg.tar.zst"
  printf 'unlisted-pkg\n' >"$BAD_PKG_DIR/rogue-1.0-1-aarch64.pkg.tar.zst"
  (cd "$BAD_PKG_DIR" && sha256sum good-1.0-1-aarch64.pkg.tar.zst >SHA256SUMS)
  printf '# rogue-1.0-1-aarch64.pkg.tar.zst\n' >>"$BAD_PKG_DIR/SHA256SUMS"
  if "$MAKE_BIN" --dry-run --arch aarch64 --package-dir "$BAD_PKG_DIR" >/dev/null 2>&1; then
    fail "omarchy-cloud-make did not reject unlisted/commented archive in --package-dir"
  else
    pass "omarchy-cloud-make rejects unlisted and comment-only archives in --package-dir (strict SHA256SUMS match)"
  fi

  # Negative test: padding a GPT image without sgdisk/sfdisk must fail instead of silently warning
  if command -v sfdisk >/dev/null 2>&1; then
    NO_GPT_BIN="$WORK_DIR/no-gpt-bin"
    mkdir -p "$NO_GPT_BIN"
    for tool in bash env awk sed grep tr dd cp ln mv rm mkdir mktemp realpath dirname basename stat sha256sum tar gzip truncate python3; do
      tpath=$(command -v "$tool" || true)
      [[ -n $tpath ]] && ln -sfn "$tpath" "$NO_GPT_BIN/$tool"
    done
    if PATH="$NO_GPT_BIN" "$EXPORT_BIN" --formats gcp --no-manifest --output-dir "$WORK_DIR/no-gpt-out" "$RAW_X86" >/dev/null 2>&1; then
      fail "omarchy-cloud-export did not fail when padding GPT image without sgdisk/sfdisk"
    else
      pass "omarchy-cloud-export fails when padding GPT image without sgdisk/sfdisk"
    fi
  else
    skip "missing-GPT-tool export negative test skipped (sfdisk unavailable to create GPT fixture)"
  fi
fi

# 6c. bin/omarchy-cloud-publish-aws --dry-run, negative tests, mocked AWS CLI tests & Python tests
AWS_BIN="$REPO_ROOT/bin/omarchy-cloud-publish-aws"
if [[ -x $AWS_BIN ]]; then
  aws_x86=$("$AWS_BIN" --dry-run --region us-east-2 --copy-regions us-west-2 --public "$RAW_X86")
  if grep -q -- "--architecture x86_64" <<<"$aws_x86" &&
     grep -q -- "--boot-mode uefi" <<<"$aws_x86" &&
     grep -q -- "--ena-support" <<<"$aws_x86" &&
     grep -q -- "--imds-support v2.0" <<<"$aws_x86" &&
     grep -q -- "--root-device-name /dev/sda1" <<<"$aws_x86" &&
     grep -q -- "--client-token" <<<"$aws_x86" &&
     grep -q -- "ec2 copy-image" <<<"$aws_x86" &&
     grep -q -- "modify-image-attribute" <<<"$aws_x86" &&
     grep -q -- "OmarchyVersion" <<<"$aws_x86" &&
     grep -q -- "OmarchyCommit" <<<"$aws_x86"; then
    pass "omarchy-cloud-publish-aws --dry-run (x86_64, UEFI, ENA, IMDSv2, copy-regions, public)"
  else
    fail "omarchy-cloud-publish-aws --dry-run (x86_64) missing required flags"
  fi

  aws_arm=$("$AWS_BIN" --dry-run --region us-east-2 --encrypted --kms-key-arn arn:aws:kms:us-east-2:123456789012:key/test --name "Omarchy Tiny [test] 'v1'" "$RAW_ARM")
  if grep -q -- "--architecture arm64" <<<"$aws_arm" &&
     grep -q -- "--boot-mode uefi" <<<"$aws_arm" &&
     grep -q -- "--encrypted" <<<"$aws_arm" &&
     grep -q -- "--kms-key-arn arn:aws:kms:us-east-2:123456789012:key/test" <<<"$aws_arm"; then
    pass "omarchy-cloud-publish-aws --dry-run (aarch64->arm64, encrypted+KMS, special chars in --name)"
  else
    fail "omarchy-cloud-publish-aws --dry-run (aarch64/encrypted) missing expected flags"
  fi

  aws_s3=$("$AWS_BIN" --dry-run --region us-east-2 --upload-method s3-import --s3-bucket test-bucket --encrypted "$RAW_X86")
  if grep -q -- "s3 cp" <<<"$aws_s3" && grep -q -- "ec2 import-snapshot" <<<"$aws_s3" && grep -q -- "--encrypted" <<<"$aws_s3"; then
    pass "omarchy-cloud-publish-aws --dry-run (s3-import fallback + encrypted)"
  else
    fail "omarchy-cloud-publish-aws --dry-run (s3-import) missing expected commands"
  fi

  # CLI validation negative tests
  if "$AWS_BIN" --dry-run --region us-east-2 --public --encrypted "$RAW_X86" >/dev/null 2>&1; then
    fail "omarchy-cloud-publish-aws did not reject --public --encrypted"
  else
    pass "omarchy-cloud-publish-aws rejects --public --encrypted"
  fi

  if "$AWS_BIN" --dry-run --region us-east-2 --upload-method s3-import "$RAW_X86" >/dev/null 2>&1; then
    fail "omarchy-cloud-publish-aws did not reject s3-import without --s3-bucket"
  else
    pass "omarchy-cloud-publish-aws rejects s3-import without --s3-bucket"
  fi

  if "$AWS_BIN" --dry-run --region us-east-2 --encrypted --kms-key-arn arn:aws:kms:us-east-2:123456789012:key/test --copy-regions us-west-2 "$RAW_X86" >/dev/null 2>&1; then
    fail "omarchy-cloud-publish-aws did not reject --kms-key-arn with --copy-regions"
  else
    pass "omarchy-cloud-publish-aws rejects --kms-key-arn with --copy-regions"
  fi

  if "$AWS_BIN" --dry-run --region us-east-2 --public --no-wait-copies --copy-regions us-west-2 "$RAW_X86" >/dev/null 2>&1; then
    fail "omarchy-cloud-publish-aws did not reject --public --no-wait-copies with --copy-regions"
  else
    pass "omarchy-cloud-publish-aws rejects --public --no-wait-copies with --copy-regions"
  fi

  if "$AWS_BIN" --dry-run --region us-east-2 --arch aarch64 "$RAW_X86" >/dev/null 2>&1; then
    fail "omarchy-cloud-publish-aws did not reject mismatched --arch vs .buildinfo"
  else
    pass "omarchy-cloud-publish-aws rejects mismatched --arch vs .buildinfo"
  fi

  # Mocked AWS CLI tests (no real AWS calls)
  MOCK_AWS_DIR="$WORK_DIR/mock-aws"
  mkdir -p "$MOCK_AWS_DIR"
  MOCK_AWS_LOG="$WORK_DIR/mock-aws.log"
  cat >"$MOCK_AWS_DIR/aws" <<'MOCK'
#!/bin/bash
echo "CALL: $*" >>"$MOCK_AWS_LOG"
mode="${MOCK_AWS_MODE:-ok}"
# Strip --profile/--region/--no-cli-pager prefix to inspect service/action
args=("$@")
i=0
while (( i < ${#args[@]} )); do
  case "${args[$i]}" in
  --profile|--region) i=$((i + 2)) ;;
  --no-cli-pager) i=$((i + 1)) ;;
  *) break ;;
  esac
done
svc="${args[$i]:-}"
act="${args[$((i + 1))]:-}"

case "$svc:$act" in
ec2:describe-images)
  if [[ "$*" == *"--image-ids"* ]]; then
    echo "available"
    exit 0
  fi
  if [[ $mode == "dup-ami" ]]; then
    echo "ami-existing123"
    exit 0
  fi
  echo ""
  exit 0
  ;;
s3:cp)
  if [[ $mode == "s3-cp-fail" ]]; then
    echo "upload failed" >&2
    exit 1
  fi
  exit 0
  ;;
s3:rm)
  exit 0
  ;;
ec2:import-snapshot)
  if [[ $mode == "import-fail" ]]; then
    echo "import denied" >&2
    exit 1
  fi
  echo "import-snap-test123"
  exit 0
  ;;
ec2:cancel-import-task)
  exit 0
  ;;
ec2:describe-import-snapshot-tasks)
  if [[ $mode == "poll-deleted" ]]; then
    if [[ "$*" == *"StatusMessage"* ]]; then
      echo "ClientError: invalid disk"
    else
      printf 'deleted\t0\tNone\n'
    fi
    exit 0
  fi
  if [[ $mode == "poll-timeout" ]]; then
    printf 'active\t10\tNone\n'
    exit 0
  fi
  printf 'completed\t100\tsnap-test123\n'
  exit 0
  ;;
ec2:describe-snapshots)
  printf 'completed\t100%%\n'
  exit 0
  ;;
ec2:create-tags)
  exit 0
  ;;
ec2:register-image)
  if [[ $mode == "register-fail" ]]; then
    echo "InvalidAMIName.Duplicate" >&2
    exit 1
  fi
  echo "ami-new123"
  exit 0
  ;;
ec2:copy-image)
  echo "ami-copy456"
  exit 0
  ;;
ec2:modify-image-attribute)
  if [[ $mode == "partial-public-fail" && "$*" == *"us-west-2"* ]]; then
    echo "UnauthorizedOperation" >&2
    exit 1
  fi
  exit 0
  ;;
ec2:delete-snapshot)
  exit 0
  ;;
*)
  exit 0
  ;;
esac
MOCK
  chmod +x "$MOCK_AWS_DIR/aws"

  # 1) Failed s3 cp MUST fail and MUST NOT invoke ec2 import-snapshot
  : >"$MOCK_AWS_LOG"
  if PATH="$MOCK_AWS_DIR:$PATH" MOCK_AWS_LOG="$MOCK_AWS_LOG" MOCK_AWS_MODE="s3-cp-fail" \
     "$AWS_BIN" --region us-east-2 --upload-method s3-import --s3-bucket test-bucket "$RAW_X86" >/dev/null 2>&1; then
    fail "omarchy-cloud-publish-aws succeeded despite failed s3 cp"
  elif grep -q "import-snapshot" "$MOCK_AWS_LOG"; then
    fail "omarchy-cloud-publish-aws called import-snapshot after s3 cp failed!"
  else
    pass "omarchy-cloud-publish-aws aborts on s3 cp failure and never calls import-snapshot"
  fi

  # 2) Failed import-snapshot cleans up staged S3 object and exits non-zero
  : >"$MOCK_AWS_LOG"
  if PATH="$MOCK_AWS_DIR:$PATH" MOCK_AWS_LOG="$MOCK_AWS_LOG" MOCK_AWS_MODE="import-fail" \
     "$AWS_BIN" --region us-east-2 --upload-method s3-import --s3-bucket test-bucket "$RAW_X86" >/dev/null 2>&1; then
    fail "omarchy-cloud-publish-aws succeeded despite failed import-snapshot"
  elif ! grep -q "s3 rm" "$MOCK_AWS_LOG"; then
    fail "omarchy-cloud-publish-aws did not clean up staged S3 object after import-snapshot failure"
  else
    pass "omarchy-cloud-publish-aws fails fast on import-snapshot failure and cleans up staged S3 object"
  fi

  # 3) Terminal deleted import-snapshot task exits cleanly with error
  : >"$MOCK_AWS_LOG"
  if PATH="$MOCK_AWS_DIR:$PATH" MOCK_AWS_LOG="$MOCK_AWS_LOG" MOCK_AWS_MODE="poll-deleted" \
     "$AWS_BIN" --region us-east-2 --upload-method s3-import --s3-bucket test-bucket "$RAW_X86" >/dev/null 2>&1; then
    fail "omarchy-cloud-publish-aws succeeded on deleted import-snapshot task"
  else
    pass "omarchy-cloud-publish-aws handles terminal import-snapshot failure cleanly"
  fi

  # 3b) Import timeout cancels active import task and records unresolved_import_task_id
  : >"$MOCK_AWS_LOG"
  if PATH="$MOCK_AWS_DIR:$PATH" MOCK_AWS_LOG="$MOCK_AWS_LOG" MOCK_AWS_MODE="poll-timeout" \
     "$AWS_BIN" --region us-east-2 --upload-method s3-import --s3-bucket test-bucket --import-timeout 1 --output-json "$WORK_DIR/timeout-aws.json" "$RAW_X86" >/dev/null 2>&1; then
    fail "omarchy-cloud-publish-aws succeeded despite import-snapshot timeout"
  elif grep -q "cancel-import-task --import-task-id import-snap-test123" "$MOCK_AWS_LOG" &&
       grep -q '"unresolved_import_task_id": "import-snap-test123"' "$WORK_DIR/timeout-aws.json"; then
    pass "omarchy-cloud-publish-aws cancels and records unresolved import task on timeout"
  else
    fail "omarchy-cloud-publish-aws failed to cancel or record unresolved import task on timeout"
  fi

  # 4) Duplicate AMI name rejected before upload
  : >"$MOCK_AWS_LOG"
  if PATH="$MOCK_AWS_DIR:$PATH" MOCK_AWS_LOG="$MOCK_AWS_LOG" MOCK_AWS_MODE="dup-ami" \
     "$AWS_BIN" --region us-east-2 --upload-method s3-import --s3-bucket test-bucket "$RAW_X86" >/dev/null 2>&1; then
    fail "omarchy-cloud-publish-aws did not reject duplicate AMI name"
  elif grep -q "s3 cp" "$MOCK_AWS_LOG"; then
    fail "omarchy-cloud-publish-aws uploaded before checking duplicate AMI name"
  else
    pass "omarchy-cloud-publish-aws rejects duplicate AMI name before uploading"
  fi

  # 5) Failed register-image deletes unregistered snapshot and cleans S3 staging
  : >"$MOCK_AWS_LOG"
  if PATH="$MOCK_AWS_DIR:$PATH" MOCK_AWS_LOG="$MOCK_AWS_LOG" MOCK_AWS_MODE="register-fail" \
     "$AWS_BIN" --region us-east-2 --upload-method s3-import --s3-bucket test-bucket --output-json "$WORK_DIR/fail-aws.json" "$RAW_X86" >/dev/null 2>&1; then
    fail "omarchy-cloud-publish-aws succeeded despite register-image failure"
  elif grep -q "delete-snapshot --snapshot-id snap-test123" "$MOCK_AWS_LOG" && grep -q "s3 rm" "$MOCK_AWS_LOG"; then
    pass "omarchy-cloud-publish-aws cleans up orphaned snapshot and S3 staging on register-image failure"
  else
    fail "omarchy-cloud-publish-aws leaked snapshot or S3 object on register-image failure"
  fi

  # 5b) Partial public promotion failure truthfully records primary region public exposure
  : >"$MOCK_AWS_LOG"
  if PATH="$MOCK_AWS_DIR:$PATH" MOCK_AWS_LOG="$MOCK_AWS_LOG" MOCK_AWS_MODE="partial-public-fail" \
     "$AWS_BIN" --region us-east-2 --copy-regions us-west-2 --public --upload-method s3-import --s3-bucket test-bucket --output-json "$WORK_DIR/partial-pub-aws.json" "$RAW_X86" >/dev/null 2>&1; then
    fail "omarchy-cloud-publish-aws succeeded despite replica public-permission failure"
  elif grep -q '"public": true' "$WORK_DIR/partial-pub-aws.json" &&
       grep -q '"us-east-2"' "$WORK_DIR/partial-pub-aws.json"; then
    pass "omarchy-cloud-publish-aws truthfully records per-Region public exposure on partial failure"
  else
    fail "omarchy-cloud-publish-aws misrepresented public exposure in failure recovery manifest"
  fi

  # 6) Mismatched, missing, and conflicting checksums rejected before any AWS API call
  : >"$MOCK_AWS_LOG"
  if PATH="$MOCK_AWS_DIR:$PATH" MOCK_AWS_LOG="$MOCK_AWS_LOG" MOCK_AWS_MODE="ok" \
     "$AWS_BIN" --region us-east-2 --arch x86_64 --upload-method s3-import --s3-bucket test-bucket "$WORK_DIR/bad.raw" >/dev/null 2>&1; then
    fail "omarchy-cloud-publish-aws did not reject mismatched .buildinfo sha256"
  elif [[ -s $MOCK_AWS_LOG ]]; then
    fail "omarchy-cloud-publish-aws made AWS calls before verifying checksum"
  else
    pass "omarchy-cloud-publish-aws verifies artifact SHA-256 before making AWS calls"
  fi

  : >"$MOCK_AWS_LOG"
  if PATH="$MOCK_AWS_DIR:$PATH" MOCK_AWS_LOG="$MOCK_AWS_LOG" MOCK_AWS_MODE="ok" \
     "$AWS_BIN" --region us-east-2 --arch x86_64 --upload-method s3-import --s3-bucket test-bucket "$WORK_DIR/nosidecar.raw" >/dev/null 2>&1; then
    fail "omarchy-cloud-publish-aws did not reject missing checksum sidecars"
  else
    pass "omarchy-cloud-publish-aws rejects missing checksum sidecars unless --skip-verify"
  fi

  : >"$MOCK_AWS_LOG"
  if PATH="$MOCK_AWS_DIR:$PATH" MOCK_AWS_LOG="$MOCK_AWS_LOG" MOCK_AWS_MODE="ok" \
     "$AWS_BIN" --region us-east-2 --arch x86_64 --upload-method s3-import --s3-bucket test-bucket "$WORK_DIR/conflict.raw" >/dev/null 2>&1; then
    fail "omarchy-cloud-publish-aws did not reject conflicting .buildinfo vs .sha256"
  else
    pass "omarchy-cloud-publish-aws rejects conflicting .buildinfo vs .sha256"
  fi

  # 6b) End-to-end Bash EBS Direct upload + failed delete -> EXIT trap writes recovery JSON with snapshot ID
  cat >"$MOCK_AWS_DIR/aws-ebs-fail" <<'MOCK'
#!/bin/bash
echo "CALL: $*" >>"$MOCK_AWS_LOG"
args=("$@")
i=0
while (( i < ${#args[@]} )); do
  case "${args[$i]}" in
  --profile|--region) i=$((i + 2)) ;;
  --no-cli-pager) i=$((i + 1)) ;;
  *) break ;;
  esac
done
svc="${args[$i]:-}"
act="${args[$((i + 1))]:-}"
case "$svc:$act" in
ec2:describe-images) echo ""; exit 0 ;;
ebs:start-snapshot) echo '{"SnapshotId":"snap-ebse2efail777"}'; exit 0 ;;
ebs:put-snapshot-block) echo "AccessDeniedException: block denied" >&2; exit 1 ;;
ec2:delete-snapshot) echo "AccessDeniedException: delete denied" >&2; exit 1 ;;
*) exit 0 ;;
esac
MOCK
  chmod +x "$MOCK_AWS_DIR/aws-ebs-fail"
  MOCK_EBS_BIN="$WORK_DIR/mock-ebs-bin"
  mkdir -p "$MOCK_EBS_BIN" "$WORK_DIR/no-boto3"
  ln -sfn "$MOCK_AWS_DIR/aws-ebs-fail" "$MOCK_EBS_BIN/aws"
  printf 'raise ImportError("no boto3 in test")\n' >"$WORK_DIR/no-boto3/boto3.py"
  : >"$MOCK_AWS_LOG"
  if PYTHONPATH="$WORK_DIR/no-boto3" PATH="$MOCK_EBS_BIN:$PATH" MOCK_AWS_LOG="$MOCK_AWS_LOG" \
     "$AWS_BIN" --region us-east-2 --upload-method ebs-direct --output-json "$WORK_DIR/ebs-fail-aws.json" "$RAW_X86" >/dev/null 2>&1; then
    fail "omarchy-cloud-publish-aws succeeded despite ebs-direct block upload failure"
  elif grep -q '"status": "failed"' "$WORK_DIR/ebs-fail-aws.json" &&
       grep -q '"primary_snapshot_id": "snap-ebse2efail777"' "$WORK_DIR/ebs-fail-aws.json"; then
    pass "omarchy-cloud-publish-aws Bash EXIT trap recovers orphaned EBS Direct snapshot ID into recovery manifest"
  else
    fail "omarchy-cloud-publish-aws failed to write EBS Direct recovery manifest with snapshot ID"
  fi

  # 6c) End-to-end Bash publisher under /dev/full stderr with pending snapshot & AMI polls must succeed cleanly
  if [[ -w /dev/full ]]; then
    MOCK_PENDING_BIN="$WORK_DIR/mock-pending-bin"
    MOCK_PENDING_STATE="$WORK_DIR/mock-pending-state"
    MOCK_PENDING_LOG="$WORK_DIR/mock-pending.log"
    mkdir -p "$MOCK_PENDING_BIN" "$MOCK_PENDING_STATE"
    cat >"$MOCK_PENDING_BIN/aws" <<'MOCK'
#!/bin/bash
echo "CALL: $*" >>"$MOCK_PENDING_LOG"
args=("$@")
i=0
while (( i < ${#args[@]} )); do
  case "${args[$i]}" in
  --profile|--region) i=$((i + 2)) ;;
  --no-cli-pager) i=$((i + 1)) ;;
  *) break ;;
  esac
done
svc="${args[$i]:-}"
act="${args[$((i + 1))]:-}"
case "$svc:$act" in
ec2:describe-images)
  if [[ "$*" == *"--owners self"* ]]; then
    echo ""
  elif [[ ! -f "$MOCK_PENDING_STATE/ami-polled" ]]; then
    touch "$MOCK_PENDING_STATE/ami-polled"
    echo "pending"
  else
    echo "available"
  fi
  ;;
ebs:start-snapshot) echo '{"SnapshotId":"snap-pending001"}' ;;
ebs:put-snapshot-block) echo '{}' ;;
ebs:complete-snapshot) echo '{}' ;;
ec2:describe-snapshots)
  if [[ ! -f "$MOCK_PENDING_STATE/snap-polled" ]]; then
    touch "$MOCK_PENDING_STATE/snap-polled"
    echo "pending 50%"
  else
    echo "completed 100%"
  fi
  ;;
ec2:create-tags) echo '{}' ;;
ec2:register-image) echo "ami-pending001" ;;
esac
MOCK
    chmod +x "$MOCK_PENDING_BIN/aws"
    : >"$MOCK_PENDING_LOG"
    if OMARCHY_AWS_POLL_INTERVAL=0 PYTHONPATH="$WORK_DIR/no-boto3" PATH="$MOCK_PENDING_BIN:$PATH" \
       MOCK_PENDING_STATE="$MOCK_PENDING_STATE" MOCK_PENDING_LOG="$MOCK_PENDING_LOG" \
       "$AWS_BIN" --region us-east-2 --upload-method ebs-direct --output-json "$WORK_DIR/pending-devfull.json" "$RAW_X86" >/dev/null 2>/dev/full &&
       grep -q '"status": "published"' "$WORK_DIR/pending-devfull.json" &&
       grep -q '"us-east-2": "ami-pending001"' "$WORK_DIR/pending-devfull.json" &&
       ! grep -q 'delete-snapshot' "$MOCK_PENDING_LOG"; then
      pass "omarchy-cloud-publish-aws survives /dev/full stderr during pending snapshot/AMI polling without aborting"
    else
      fail "omarchy-cloud-publish-aws failed under /dev/full stderr during pending polling"
    fi
  fi

  # Verify embedded Python syntax, sparse block iterator, ClientToken, and non-retryable error classification
  python3 - "$AWS_BIN" "$WORK_DIR" <<'PYEOF'
import ast, os, re, sys

script_path, work_dir = sys.argv[1:3]
src = open(script_path, "r", encoding="utf-8").read()
blocks = re.findall(r"<<'PYEOF'\n(.*?)\nPYEOF", src, flags=re.S)
assert len(blocks) >= 2, f"expected >=2 embedded Python blocks, found {len(blocks)}"
for idx, blk in enumerate(blocks):
    ast.parse(blk, filename=f"publish-aws-py-{idx}")

ebs_block = [b for b in blocks if "def iter_nonzero_blocks" in b][0]
assert "ClientToken" in ebs_block and "--client-token" in ebs_block, "missing idempotent ClientToken"
ns = {}
exec(compile(ebs_block, "ebs_helper", "exec"), ns)

sparse_file = os.path.join(work_dir, "sparse.raw")
bs = ns["BLOCK_SIZE"]
assert bs == 512 * 1024
with open(sparse_file, "wb") as fh:
    fh.truncate(bs * 4)
    fh.seek(0)
    fh.write(b"\xaa" * 16)
    fh.seek(bs * 2 + 100)
    fh.write(b"\xbb" * 32)
got = [(idx, len(data)) for idx, data in ns["iter_nonzero_blocks"](sparse_file)]
assert got == [(0, bs), (2, bs)], f"unexpected sparse blocks: {got}"
assert ns["is_non_retryable_aws_error"]("An error occurred (AccessDeniedException)")
assert not ns["is_non_retryable_aws_error"]("RequestThrottled: slow down")

# Exercise EBS Direct upload failure combined with failed snapshot deletion, AND
# initial state-write failure cleanup, across both aws-cli and boto3 implementations.
state_file = os.path.join(work_dir, "ebs-state.txt")
cli_deleted = []
def fake_run_aws_cli(base_cmd, args, retries=5):
    if args[:2] == ["ebs", "start-snapshot"]:
        return '{"SnapshotId": "snap-ebsfail999"}'
    if args[:2] == ["ebs", "put-snapshot-block"]:
        raise RuntimeError("AccessDeniedException: simulated block failure")
    if args[:2] == ["ec2", "delete-snapshot"]:
        cli_deleted.append(args[-1])
        raise RuntimeError("AccessDeniedException: simulated delete failure")
    raise AssertionError(f"unexpected call: {args}")

ns["run_aws_cli"] = fake_run_aws_cli
failed_as_expected = False
try:
    ns["upload_with_aws_cli"](sparse_file, "us-east-2", "", 1, "desc", 1, False, "", [], state_file)
except RuntimeError:
    failed_as_expected = True
assert failed_as_expected, "expected upload_with_aws_cli to raise"
persisted = open(state_file, "r", encoding="utf-8").read().strip()
assert persisted == "snap-ebsfail999", f"expected persisted snapshot ID on delete failure, got {persisted!r}"

# State-write failure immediately after start-snapshot must STILL trigger delete-snapshot (CLI)
cli_deleted.clear()
bad_state_path = os.path.join(work_dir, "nonexistent-dir", "state.txt")
try:
    ns["upload_with_aws_cli"](sparse_file, "us-east-2", "", 1, "desc", 1, False, "", [], bad_state_path)
except OSError:
    pass
assert cli_deleted == ["snap-ebsfail999"], f"expected delete-snapshot on CLI state-write failure, got {cli_deleted}"

# Exercise boto3 path for state-write failure cleanup via synthetic boto3/botocore modules
import types
boto3_deleted = []
fake_botocore_cfg = types.ModuleType("botocore.config")
class FakeConfig:
    def __init__(self, **kwargs):
        pass
fake_botocore_cfg.Config = FakeConfig
fake_boto3 = types.ModuleType("boto3")
class FakeEbs:
    def start_snapshot(self, **kwargs):
        return {"SnapshotId": "snap-boto3fail888"}
class FakeEc2:
    def delete_snapshot(self, SnapshotId):
        boto3_deleted.append(SnapshotId)
class FakeSession:
    def __init__(self, **kwargs):
        pass
    def client(self, svc, config=None):
        return FakeEbs() if svc == "ebs" else FakeEc2()
fake_boto3.Session = FakeSession
sys.modules["botocore"] = types.ModuleType("botocore")
sys.modules["botocore.config"] = fake_botocore_cfg
sys.modules["boto3"] = fake_boto3
try:
    ns["upload_with_boto3"](sparse_file, "us-east-2", "", 1, "desc", 1, False, "", [], bad_state_path)
except OSError:
    pass
assert boto3_deleted == ["snap-boto3fail888"], f"expected delete_snapshot on boto3 state-write failure, got {boto3_deleted}"

# Exercise ENOSPC on stderr: diagnostic writes must never bypass state persistence or cleanup
import errno, io
class EnospcStream(io.StringIO):
    def write(self, s):
        raise OSError(errno.ENOSPC, "No space left on device")
orig_stderr = sys.stderr
try:
    sys.stderr = EnospcStream()
    cli_deleted.clear()
    try:
        ns["upload_with_aws_cli"](sparse_file, "us-east-2", "", 1, "desc", 1, False, "", [], state_file)
    except RuntimeError:
        pass
    assert cli_deleted == ["snap-ebsfail999"], f"expected CLI cleanup under stderr ENOSPC, got {cli_deleted}"
    boto3_deleted.clear()
    try:
        ns["upload_with_boto3"](sparse_file, "us-east-2", "", 1, "desc", 1, False, "", [], bad_state_path)
    except OSError:
        pass
    assert boto3_deleted == ["snap-boto3fail888"], f"expected boto3 cleanup under stderr ENOSPC, got {boto3_deleted}"
finally:
    sys.stderr = orig_stderr

# Subprocess regression test: python3 -u - with stderr redirected to /dev/full must exit 0
# (unbuffered stderr avoids interpreter-shutdown buffered flush exiting 120 under ENOSPC).
if os.path.exists("/dev/full"):
    import subprocess
    devfull_bin = os.path.join(work_dir, "devfull-aws-bin")
    os.makedirs(devfull_bin, exist_ok=True)
    mock_aws = os.path.join(devfull_bin, "aws")
    with open(mock_aws, "w", encoding="utf-8") as fh:
        fh.write(
            "#!/bin/bash\n"
            "args=(\"$@\")\n"
            "i=0\n"
            "while (( i < ${#args[@]} )); do\n"
            "  case \"${args[$i]}\" in\n"
            "  --profile|--region) i=$((i + 2)) ;;\n"
            "  --no-cli-pager) i=$((i + 1)) ;;\n"
            "  *) break ;;\n"
            "  esac\n"
            "done\n"
            "case \"${args[$i]:-}:${args[$((i+1))]:-}\" in\n"
            "ebs:start-snapshot) echo '{\"SnapshotId\":\"snap-devfull001\"}' ;;\n"
            "ebs:put-snapshot-block) echo '{}' ;;\n"
            "ebs:complete-snapshot) echo '{}' ;;\n"
            "esac\n"
        )
    os.chmod(mock_aws, 0o755)
    devfull_state = os.path.join(work_dir, "devfull-state.txt")
    env = dict(os.environ)
    env["PATH"] = f"{devfull_bin}:{env.get('PATH', '')}"
    env["PYTHONPATH"] = os.path.join(work_dir, "no-boto3")
    with open("/dev/full", "wb") as err_full:
        proc = subprocess.run(
            [
                "python3", "-u", "-",
                sparse_file, "us-east-2", "", "1", "desc", "1", "0", "",
                "ami-devfull", "2026.12.16", "stable", "x86_64", "deadbeef", devfull_state,
            ],
            input=ebs_block.encode("utf-8"),
            stdout=subprocess.PIPE,
            stderr=err_full,
            env=env,
        )
    assert proc.returncode == 0, f"python3 -u - exited {proc.returncode} under /dev/full stderr"
    assert proc.stdout.decode("utf-8").strip() == "snap-devfull001", f"unexpected stdout under /dev/full: {proc.stdout!r}"
PYEOF
  pass "omarchy-cloud-publish-aws embedded Python AST, sparse blocks, ClientToken, retry classification, /dev/full unbuffered stderr & CLI/boto3 EBS state recovery verified"
fi

# 6d. bin/omarchy-cloud-publish-gcp --dry-run, negative & mocked gcloud tests
GCP_BIN="$REPO_ROOT/bin/omarchy-cloud-publish-gcp"
if [[ -x $GCP_BIN && -f ${GCP_TAR:-} ]]; then
  gcp_x86=$("$GCP_BIN" --dry-run --bucket gs://test-omarchy-bucket --project test-proj --public --delete-gcs-object "$GCP_TAR")
  if grep -q -- "--architecture=X86_64" <<<"$gcp_x86" &&
     grep -q -- "--guest-os-features=UEFI_COMPATIBLE,GVNIC,VIRTIO_SCSI_MULTIQUEUE" <<<"$gcp_x86" &&
     grep -q -- "--family=omarchy-tiny-x86-64" <<<"$gcp_x86" &&
     grep -q -- "add-iam-policy-binding" <<<"$gcp_x86" &&
     grep -q -- "storage rm" <<<"$gcp_x86"; then
    pass "omarchy-cloud-publish-gcp --dry-run (x86_64, UEFI+GVNIC+VIRTIO_SCSI, family, public)"
  else
    fail "omarchy-cloud-publish-gcp --dry-run (x86_64) missing expected flags"
  fi

  # Naming/metadata inference check for aarch64 -> ARM64 (does not claim ARM bootability)
  cp "$GCP_TAR" "$WORK_DIR/omarchy-tiny-cloud-2026.12.16-edge-aarch64-gcp.tar.gz"
  gcp_arm=$("$GCP_BIN" --dry-run --bucket test-omarchy-bucket "$WORK_DIR/omarchy-tiny-cloud-2026.12.16-edge-aarch64-gcp.tar.gz")
  if grep -q -- "--architecture=ARM64" <<<"$gcp_arm" &&
     grep -q -- "--family=omarchy-tiny-arm64" <<<"$gcp_arm"; then
    pass "omarchy-cloud-publish-gcp --dry-run (aarch64 filename metadata -> ARM64, family omarchy-tiny-arm64)"
  else
    fail "omarchy-cloud-publish-gcp --dry-run (aarch64) missing expected flags"
  fi

  # Negative tests
  if "$GCP_BIN" --dry-run "$GCP_TAR" >/dev/null 2>&1; then
    fail "omarchy-cloud-publish-gcp did not require --bucket"
  else
    pass "omarchy-cloud-publish-gcp rejects missing --bucket"
  fi

  if "$GCP_BIN" --dry-run --bucket test-bucket "$RAW_X86" >/dev/null 2>&1; then
    fail "omarchy-cloud-publish-gcp did not reject non-.tar.gz input"
  else
    pass "omarchy-cloud-publish-gcp rejects non-.tar.gz input"
  fi

  # Mocked gcloud tests (checksum rejection, unique generation-scoped GCS cleanup & truthful public recovery JSON)
  MOCK_GCP_DIR="$WORK_DIR/mock-gcp"
  mkdir -p "$MOCK_GCP_DIR"
  MOCK_GCP_LOG="$WORK_DIR/mock-gcp.log"
  cat >"$MOCK_GCP_DIR/gcloud" <<'MOCK'
#!/bin/bash
echo "CALL: $*" >>"$MOCK_GCP_LOG"
if [[ "$*" == *"storage objects describe"* ]]; then
  echo "1734321000123456"
  exit 0
fi
if [[ "$*" == *"compute images create"* && ${MOCK_GCP_MODE:-ok} == "create-fail" ]]; then
  echo "ERROR: image already exists" >&2
  exit 1
fi
if [[ "$*" == *"storage rm"* && ${MOCK_GCP_MODE:-ok} == "rm-fail" ]]; then
  echo "ERROR: permission denied deleting staging object" >&2
  exit 1
fi
exit 0
MOCK
  chmod +x "$MOCK_GCP_DIR/gcloud"

  cp "$GCP_TAR" "$WORK_DIR/bad-gcp.tar.gz"
  printf '0000000000000000000000000000000000000000000000000000000000000000  bad-gcp.tar.gz\n' >"$WORK_DIR/bad-gcp.tar.gz.sha256"
  : >"$MOCK_GCP_LOG"
  if PATH="$MOCK_GCP_DIR:$PATH" MOCK_GCP_LOG="$MOCK_GCP_LOG" \
     "$GCP_BIN" --bucket test-bucket --arch x86_64 "$WORK_DIR/bad-gcp.tar.gz" >/dev/null 2>&1; then
    fail "omarchy-cloud-publish-gcp did not reject mismatched .sha256 sidecar"
  elif [[ -s $MOCK_GCP_LOG ]]; then
    fail "omarchy-cloud-publish-gcp invoked gcloud before verifying .sha256"
  else
    pass "omarchy-cloud-publish-gcp rejects mismatched .sha256 before uploading to GCS"
  fi

  cp "$GCP_TAR" "$WORK_DIR/nosha-gcp.tar.gz"
  if PATH="$MOCK_GCP_DIR:$PATH" MOCK_GCP_LOG="$MOCK_GCP_LOG" \
     "$GCP_BIN" --bucket test-bucket --arch x86_64 "$WORK_DIR/nosha-gcp.tar.gz" >/dev/null 2>&1; then
    fail "omarchy-cloud-publish-gcp did not reject missing .sha256 sidecar"
  else
    pass "omarchy-cloud-publish-gcp rejects missing .sha256 sidecar unless --skip-verify"
  fi

  : >"$MOCK_GCP_LOG"
  if PATH="$MOCK_GCP_DIR:$PATH" MOCK_GCP_LOG="$MOCK_GCP_LOG" MOCK_GCP_MODE="create-fail" \
     "$GCP_BIN" --bucket test-bucket --delete-gcs-object --output-json "$WORK_DIR/fail-gcp.json" "$GCP_TAR" >/dev/null 2>&1; then
    fail "omarchy-cloud-publish-gcp succeeded despite images create failure"
  elif grep -q -- "--if-generation-match=0" "$MOCK_GCP_LOG" &&
       grep -q "storage rm .*#1734321000123456" "$MOCK_GCP_LOG" &&
       grep -q '"status": "failed"' "$WORK_DIR/fail-gcp.json"; then
    pass "omarchy-cloud-publish-gcp uploads with --if-generation-match=0, deletes by exact generation, and writes failure recovery manifest"
  else
    fail "omarchy-cloud-publish-gcp failed generation-scoped cleanup or recovery manifest"
  fi

  : >"$MOCK_GCP_LOG"
  if PATH="$MOCK_GCP_DIR:$PATH" MOCK_GCP_LOG="$MOCK_GCP_LOG" MOCK_GCP_MODE="rm-fail" \
     "$GCP_BIN" --bucket test-bucket --public --delete-gcs-object --output-json "$WORK_DIR/pub-fail-gcp.json" "$GCP_TAR" >/dev/null 2>&1; then
    fail "omarchy-cloud-publish-gcp succeeded despite storage rm failure"
  elif grep -q '"public": true' "$WORK_DIR/pub-fail-gcp.json"; then
    pass "omarchy-cloud-publish-gcp truthfully records public=true when failure occurs after IAM binding"
  else
    fail "omarchy-cloud-publish-gcp misrepresented public exposure after IAM binding"
  fi
fi

# 6e. test-cloud-boot.sh --dry-run (x86_64, aarch64, nvme, scsi, virtio-vga, minimal seed)
BOOT_BIN="$REPO_ROOT/test/cloud/test-cloud-boot.sh"
if [[ -x $BOOT_BIN ]]; then
  boot_x86=$("$BOOT_BIN" --dry-run --storage nvme --vga virtio "$RAW_X86")
  boot_arm=$("$BOOT_BIN" --dry-run --storage scsi "$RAW_ARM")
  if grep -q "qemu-system-x86_64" <<<"$boot_x86" &&
     grep -Eq "Storage bus:[[:space:]]+nvme" <<<"$boot_x86" &&
     grep -q "virtio-vga" <<<"$boot_x86" &&
     grep -q "minimal seed" <<<"$boot_x86" &&
     grep -q "qmp.sock" <<<"$boot_x86" &&
     grep -q "qemu-system-aarch64" <<<"$boot_arm" &&
     grep -Eq "Storage bus:[[:space:]]+scsi" <<<"$boot_arm" &&
     grep -q "virtio-scsi-pci" <<<"$boot_arm"; then
    pass "test-cloud-boot.sh --dry-run works for x86_64 (nvme+virtio-vga+QMP) and aarch64 (scsi)"
  else
    fail "test-cloud-boot.sh --dry-run missing expected QEMU/QMP/storage/VGA options"
  fi
fi

# 7. Optional upstream Omarchy cloud-target contract verification
if [[ -n $OMARCHY_DIR ]]; then
  echo "=== 7. Upstream Omarchy cloud-target contract ($OMARCHY_DIR) ==="
  for f in \
    "$OMARCHY_DIR/bin/omarchy-tiny-headless" \
    "$OMARCHY_DIR/default/systemd/user/omarchy-tiny-headless.service" \
    "$OMARCHY_DIR/install/config/cloud.sh" \
    "$OMARCHY_DIR/install/config/ssh-command-path.sh" \
    "$OMARCHY_DIR/install/helpers/image-target.sh" \
    "$OMARCHY_DIR/default/hypr/tiny.lua"; do
    if [[ -f $f ]]; then
      pass "upstream present: ${f#"$OMARCHY_DIR"/}"
    else
      fail "upstream missing: ${f#"$OMARCHY_DIR"/}"
    fi
  done

  assert_not_grep "zero company/user names in upstream cloud files" "$DENY_RE" \
    "$OMARCHY_DIR/bin/omarchy-tiny-headless" \
    "$OMARCHY_DIR/default/systemd/user/omarchy-tiny-headless.service" \
    "$OMARCHY_DIR/install/config/cloud.sh" \
    "$OMARCHY_DIR/install/config/ssh-command-path.sh" \
    "$OMARCHY_DIR/install/helpers/image-target.sh" \
    "$OMARCHY_DIR/default/hypr/tiny.lua"

  assert_grep "upstream image-target.sh supports profile=cloud" 'omarchy_image_is_cloud' "$OMARCHY_DIR/install/helpers/image-target.sh"
  assert_grep "upstream cloud.sh writes /etc/modules-load.d/vkms.conf" 'vkms\.conf' "$OMARCHY_DIR/install/config/cloud.sh"
  assert_grep "upstream cloud.sh enables seatd.service" 'seatd\.service' "$OMARCHY_DIR/install/config/cloud.sh"
  assert_grep "upstream cloud.sh enables omarchy-tiny-headless.service" 'omarchy-tiny-headless\.service' "$OMARCHY_DIR/install/config/cloud.sh"
  assert_grep "upstream ssh-command-path.sh exports /usr/share/omarchy/bin & OMARCHY_PATH" '/usr/share/omarchy/bin' "$OMARCHY_DIR/install/config/ssh-command-path.sh"
  assert_grep "upstream tiny.lua sets Virtual-1 1920x1080@60 scale 1 on vkms" 'Virtual-1.*1920x1080@60' "$OMARCHY_DIR/default/hypr/tiny.lua"
fi

echo "=== Summary: $PASS_COUNT passed, $FAIL_COUNT failed, $SKIP_COUNT skipped ==="
(( FAIL_COUNT == 0 ))
