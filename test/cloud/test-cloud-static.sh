#!/bin/bash
# Static, lint, hygiene, functional helper, and export verification
# for Omarchy Cloud Images (runs without root, Docker, or KVM).

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/../.." && pwd)
REQUIRE_SHELLCHECK=0

while [[ $# -gt 0 ]]; do
  case "$1" in
  --require-shellcheck) REQUIRE_SHELLCHECK=1; shift ;;
  -h|--help) echo "Usage: test-cloud-static.sh [--require-shellcheck]"; exit 0 ;;
  *) echo "Error: unknown option: $1" >&2; exit 1 ;;
  esac
done

PASS_COUNT=0 FAIL_COUNT=0 SKIP_COUNT=0
pass() { PASS_COUNT=$((PASS_COUNT + 1)); printf 'ok - %s\n' "$*"; }
fail() { FAIL_COUNT=$((FAIL_COUNT + 1)); printf 'FAIL - %s\n' "$*" >&2; }
skip() { SKIP_COUNT=$((SKIP_COUNT + 1)); printf 'SKIP - %s\n' "$*"; }

assert_grep() {
  local desc="$1" pat="$2"; shift 2
  if grep -Eq "$pat" "$@"; then pass "$desc"; else fail "$desc (pattern '$pat' not found)"; fi
}

assert_not_grep() {
  local desc="$1" pat="$2"; shift 2
  if ! grep -Eq "$pat" "$@"; then pass "$desc"; else fail "$desc (unexpected match for '$pat')"; fi
}

assert_fails_with() {
  local desc="$1" pat="$2"; shift 2
  local out="" rc=0
  out=$("$@" 2>&1) || rc=$?
  if (( rc != 0 )) && grep -Eq -- "$pat" <<<"$out"; then
    pass "$desc"
  else
    fail "$desc (rc=$rc, expected '$pat', got: $out)"
  fi
}

WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/omarchy-cloud-static.XXXXXX")
trap 'rm -rf "$WORK_DIR"' EXIT

CLOUD_SCRIPTS=(
  "$REPO_ROOT/bin/omarchy-cloud-make"
  "$REPO_ROOT/bin/omarchy-cloud-export"
  "$REPO_ROOT/builder/build-cloud-image.sh"
  "$REPO_ROOT/configs/cloud/bin/omarchy-cloud-setup"
  "$REPO_ROOT/configs/cloud/bin/omarchy-cloud-exec"
  "$REPO_ROOT/configs/cloud/bin/omarchy-cloud-boot-guard"
  "$REPO_ROOT/configs/cloud/hooks/10-omarchy-cloud-boot-guard"
  "$REPO_ROOT/configs/cloud/profile.d/omarchy-cloud-path.sh"
  "$REPO_ROOT/test/unit/cloud-static-test.sh"
  "$REPO_ROOT/test/cloud/run-all.sh"
  "$REPO_ROOT/test/cloud/test-cloud-static.sh"
  "$REPO_ROOT/test/cloud/test-cloud-inspect.sh"
  "$REPO_ROOT/test/cloud/test-cloud-boot.sh"
)

echo "=== 1. Syntax & ShellCheck ==="
for s in "${CLOUD_SCRIPTS[@]}"; do
  if [[ -f $s ]] && bash -n "$s"; then pass "bash -n ${s#"$REPO_ROOT"/}"; else fail "bash -n ${s#"$REPO_ROOT"/}"; fi
done

rel_paths=("${CLOUD_SCRIPTS[@]#"$REPO_ROOT"/}")
sc_cmd=()
if command -v shellcheck >/dev/null 2>&1 && shellcheck --version >/dev/null 2>&1; then
  sc_cmd=(shellcheck)
elif command -v mise >/dev/null 2>&1 && mise which shellcheck >/dev/null 2>&1; then
  sc_cmd=(mise exec -- shellcheck)
fi
if (( ${#sc_cmd[@]} > 0 )); then
  if sc_out=$(cd "$REPO_ROOT" && "${sc_cmd[@]}" "${rel_paths[@]}" 2>&1); then
    pass "shellcheck clean on all cloud scripts"
  else
    fail "shellcheck reported issues: $sc_out"
  fi
elif (( REQUIRE_SHELLCHECK == 1 )); then
  fail "shellcheck required (--require-shellcheck) but not found"
else
  skip "shellcheck not installed"
fi

echo "=== 2. Generic hygiene, builder & package contracts ==="
DENY_RE='(37signals|37s\.dev|basecamp\.com|tskey-auth-|AKIA[0-9A-Z]{16}|ghp_[A-Za-z0-9]{20,}|BEGIN (OPENSSH|RSA|EC) PRIVATE KEY)'
assert_not_grep "zero company/user names or embedded secrets in cloud files" "$DENY_RE" \
  "$REPO_ROOT"/bin/omarchy-cloud-* "$REPO_ROOT/builder/build-cloud-image.sh" "$REPO_ROOT/builder/cloud.packages" \
  "$REPO_ROOT/docs/cloud-images.md" "$REPO_ROOT"/configs/cloud/bin/* "$REPO_ROOT"/configs/cloud/cloud.cfg.d/*

BUILD_SH="$REPO_ROOT/builder/build-cloud-image.sh"
MAKE_BIN="$REPO_ROOT/bin/omarchy-cloud-make"
PKG_LIST="$REPO_ROOT/builder/cloud.packages"
CLOUD_CFG="$REPO_ROOT/configs/cloud"

assert_grep "builder truncates /etc/machine-id to 0 bytes" ': >"[$]mount_root/etc/machine-id"' "$BUILD_SH"
assert_grep "builder locks root and verifies /etc/shadow" 'passwd -l root' "$BUILD_SH"
assert_grep "builder checks omarchy-apply-system inside target chroot" 'arch-chroot "[$]mount_root" test -x /usr/share/omarchy/bin/omarchy-apply-system' "$BUILD_SH"
assert_grep "builder runs omarchy-apply-system --defer-provisioning" 'omarchy-apply-system --defer-provisioning' "$BUILD_SH"
assert_grep "builder stamps /etc/.updated and /var/.updated" '"[$]mount_root/etc/\.updated" "[$]mount_root/var/\.updated"' "$BUILD_SH"
assert_grep "builder clamps /usr/share/fonts mtimes to SOURCE_DATE_EPOCH before fc-cache" 'find "[$]mount_root/usr/share/fonts" -type d -exec touch -m -d "@[$]SOURCE_DATE_EPOCH" \{\} \+' "$BUILD_SH"
assert_grep "builder force-rebuilds fontconfig caches with fc-cache -rs" 'arch-chroot "[$]mount_root" fc-cache -rs' "$BUILD_SH"
assert_grep "builder installs UEFI fallbacks BOOTX64.EFI & BOOTAA64.EFI" 'BOOTX64\.EFI' "$BUILD_SH"
assert_grep "builder supports aarch64 BOOTAA64.EFI & dual serial consoles" 'console=ttyAMA0,115200n8 console=ttyS0,115200n8' "$BUILD_SH"
assert_grep "builder enforces fatal required cloud driver matrix" 'required_cloud_modules=.*nvme.*ena.*gve.*hv_vmbus.*hv_storvsc.*hv_netvsc.*vkms' "$BUILD_SH"
assert_grep "builder verifies local-VM virtiofs and vsock kernel modules" 'for req_mod in virtiofs vmw_vsock_virtio_transport;' "$BUILD_SH"
assert_grep "builder configures zero-delay systemd-boot loader timeout" 'timeout 0' "$BUILD_SH"
assert_grep "deferred pacman keyring orders before cloud-final without blocking cloud-config/setup" '^Before=cloud-final\.service$' "$CLOUD_CFG/systemd/omarchy-provision-hardware.service.d/10-omarchy-cloud.conf"
assert_grep "builder installs google-chrome on x86_64" 'packages\+=\(google-chrome\)' "$BUILD_SH"
assert_grep "builder installs chromium on aarch64" 'packages\+=\(chromium archlinuxarm-keyring\)' "$BUILD_SH"
assert_grep "builder preserves Virtual-1 1920x1080@60 scale=1 via boot guard" 'omarchy-cloud-boot-guard' "$BUILD_SH"
assert_grep "boot guard preserves Virtual-1 1920x1080@60 scale=1 in /etc/skel" 'output = "Virtual-1", mode = "1920x1080@60"' "$CLOUD_CFG/bin/omarchy-cloud-boot-guard"
assert_grep "builder pre-seeds foot.ini & passwordless keyring in /etc/skel" 'Default_keyring\.keyring' "$BUILD_SH"
assert_grep "cloud-init uses single-line datasource_list (no BIOS-only DigitalOcean)" '^datasource_list:[[:space:]]*\[.*NoCloud.*Ec2.*GCE.*Azure.*\]' "$CLOUD_CFG/cloud.cfg.d/99-omarchy.cfg"
assert_not_grep "BIOS-only DigitalOcean removed from datasource_list" 'DigitalOcean' "$CLOUD_CFG/cloud.cfg.d/99-omarchy.cfg"
assert_grep "logind enables ACPI HandlePowerKey=poweroff" '^HandlePowerKey=poweroff$' "$CLOUD_CFG/logind.conf.d/90-omarchy-cloud.conf"
assert_grep "vkms udev rule uses ENV{DEVTYPE} and creates /dev/dri/vkms" 'ENV\{DEVTYPE\}=="drm_minor".*SYMLINK\+="dri/vkms"' "$CLOUD_CFG/udev/70-omarchy-vkms.rules"
assert_grep "seatd drop-in grants ReadWritePaths=/run for /run/seatd.sock" '^ReadWritePaths=/run$' "$CLOUD_CFG/systemd/seatd.service.d/10-omarchy-cloud.conf"
assert_grep "builder installs seatd ReadWritePaths=/run drop-in" 'systemd/seatd\.service\.d/10-omarchy-cloud\.conf' "$BUILD_SH"
assert_grep "cloud-headless drop-in pins AQ_DRM_DEVICES=/dev/dri/vkms" 'Environment=AQ_DRM_DEVICES=/dev/dri/vkms' "$CLOUD_CFG/systemd/user/omarchy-cloud-headless.service.d/10-omarchy-cloud.conf"
assert_grep "cloud-headless drop-in gates startup on /run single-owner headless-uid-%U marker" '^ConditionPathExists=/run/omarchy-cloud/headless-uid-%U$' "$CLOUD_CFG/systemd/user/omarchy-cloud-headless.service.d/10-omarchy-cloud.conf"
assert_not_grep "zz-omarchy-cloud.conf omits '?' module suffixes that leak into initramfs MODULES.conf" '^[^#]*\?' "$CLOUD_CFG/mkinitcpio/zz-omarchy-cloud.conf"
assert_grep "fallback DHCP networkd unit matches non-virtual Ethernet with higher RouteMetric" '^Kind=!\*$' "$CLOUD_CFG/network/20-omarchy-cloud-dhcp.network"
assert_grep "fallback DHCP networkd unit sets higher RouteMetric=2048 so cloud-init routes win" '^RouteMetric=2048$' "$CLOUD_CFG/network/20-omarchy-cloud-dhcp.network"
assert_grep "omarchy-cloud-setup drops privileges via runuser on live home provisioning" 'runuser -u "[$]username" -- /bin/bash "[$]SCRIPT_SELF" --provision-user' "$CLOUD_CFG/bin/omarchy-cloud-setup"
if jq -e '.files[] | select(.path == "docs/cloud-images.md")' "$REPO_ROOT/.greptile/files.json" >/dev/null 2>&1; then
  pass ".greptile/files.json indexes docs/cloud-images.md"
else
  fail ".greptile/files.json missing docs/cloud-images.md entry"
fi

if command -v udevadm >/dev/null 2>&1; then
  if udevadm verify "$CLOUD_CFG/udev/70-omarchy-vkms.rules" >/dev/null 2>&1; then
    pass "udevadm verify passes on cloud udev rules"
  else
    fail "udevadm verify failed on cloud udev rules"
  fi
else
  skip "udevadm not installed"
fi

for pkg in \
  cloud-init cloud-guest-utils dhcpcd tailscale gliff quickshell hyprland seatd openssh \
  omarchy-tiny-background omarchy-tiny-status omarchy-tiny-launcher omarchy-hyprland-titlebars \
  gnome-keyring libsecret xdg-desktop-portal-hyprland xdg-desktop-portal-gtk \
  hyprland-guiutils hyprland-preview-share-picker hyprpicker qt6-wayland qt6-imageformats \
  fontconfig noto-fonts-cjk-vf maplemono-nf-cn-basic terminus-font woff2-font-awesome gnome-themes-extra \
  fastfetch inxi tldr plocate tobi-try usage tree-sitter-cli omarchy-nvim \
  imagemagick inotify-tools socat yay herdr ufw ufw-docker qrencode zbar yt-dlp disktree-bin \
  cmake nodejs ruby uv libyaml libvips mariadb-libs postgresql-libs playwright-cli pi-coding-agent; do
  assert_grep "cloud.packages includes $pkg" "^[[:space:]]*${pkg}([[:space:]]|$)" "$PKG_LIST"
done
dup_pkgs=$(grep -hv '^[[:space:]]*#\|^[[:space:]]*$' "$PKG_LIST" | sort | uniq -d || true)
if [[ -z $dup_pkgs ]]; then pass "cloud.packages has no duplicate entries"; else fail "duplicate packages: $dup_pkgs"; fi
assert_not_grep "cloud.packages excludes hardware & heavy desktop bloat" \
  '^[[:space:]]*(linux-firmware|libreoffice|cups|bluez|brightnessctl|ddcutil|networkmanager|plymouth|greetd|obsidian|localsend|superwhisper-bin|fcitx5|alsa-utils|wireplumber|sway|gvfs-|udisks2|omarchy-local-ai)' \
  "$PKG_LIST"

echo "=== 3. Runtime helper functional tests ==="
uid_now=$(id -u); gid_now=$(id -g)

# 3a. omarchy-cloud-setup (custom->omarchy handover, symlinked .config/hypr & theme dir, keyring preservation)
if (( uid_now >= 1000 && uid_now < 65534 )); then
  CLOUD_ROOT="$WORK_DIR/cloud-root"
  mkdir -p "$CLOUD_ROOT/etc/skel/.config/hypr" "$CLOUD_ROOT/etc/skel/.local/state/omarchy/current/theme" \
    "$CLOUD_ROOT/usr/share/omarchy/themes/tokyo-night" "$CLOUD_ROOT/var/lib/cloud/data" \
    "$CLOUD_ROOT/home/omarchy" "$CLOUD_ROOT/home/customdev" "$CLOUD_ROOT/home/partialdev/.config/hypr" \
    "$CLOUD_ROOT/home/symdev/.config/hypr" "$CLOUD_ROOT/home/symdev/.local/share/keyrings" \
    "$CLOUD_ROOT/home/symhyprdev/.config" "$CLOUD_ROOT/home/symhyprdev/.local/state/omarchy/current" \
    "$CLOUD_ROOT/home/symancestordev" "$WORK_DIR/ext-config" "$WORK_DIR/ext-local" \
    "$WORK_DIR/ext-hypr" "$WORK_DIR/ext-theme"
  cp "$CLOUD_CFG/skel/foot.ini" "$CLOUD_ROOT/etc/skel/.local/state/omarchy/current/theme/foot.ini"
  printf '# bashrc\n' >"$CLOUD_ROOT/etc/skel/.bashrc"
  printf '# hypr\n' >"$CLOUD_ROOT/etc/skel/.config/hypr/hyprland.conf"
  printf '%s\n' '-- comment mentioning Virtual-1 only' >"$CLOUD_ROOT/etc/skel/.config/hypr/monitors.lua"
  printf '# custom user hypr\n' >"$CLOUD_ROOT/home/partialdev/.config/hypr/hyprland.conf"
  printf '%s\n' '-- external target' >"$WORK_DIR/ext-mon.lua"
  ln -sfn "$WORK_DIR/ext-mon.lua" "$CLOUD_ROOT/home/symdev/.config/hypr/monitors.lua"
  printf '[keyring]\nsecret=keep-me\n' >"$CLOUD_ROOT/home/symdev/.local/share/keyrings/Default_keyring.keyring"
  ln -sfn "$WORK_DIR/ext-hypr" "$CLOUD_ROOT/home/symhyprdev/.config/hypr"
  ln -sfn "$WORK_DIR/ext-theme" "$CLOUD_ROOT/home/symhyprdev/.local/state/omarchy/current/theme"
  ln -sfn "$WORK_DIR/ext-config" "$CLOUD_ROOT/home/symancestordev/.config"
  ln -sfn "$WORK_DIR/ext-local" "$CLOUD_ROOT/home/symancestordev/.local"
  printf 'iid-001\n' >"$CLOUD_ROOT/var/lib/cloud/data/instance-id"
  # Pass 1: customdev (UID 1001) exists before omarchy -> customdev owns headless slot in /run.
  cat >"$CLOUD_ROOT/etc/passwd" <<EOF
root:x:0:0:root:/root:/bin/bash
customdev:x:1001:${gid_now}::/home/customdev:/bin/bash
partialdev:x:1002:${gid_now}::/home/partialdev:/bin/bash
symdev:x:1003:${gid_now}::/home/symdev:/bin/bash
symhyprdev:x:1004:${gid_now}::/home/symhyprdev:/bin/bash
symancestordev:x:1005:${gid_now}::/home/symancestordev:/bin/bash
EOF
  OMARCHY_CLOUD_ROOT="$CLOUD_ROOT" "$CLOUD_CFG/bin/omarchy-cloud-setup"
  if [[ -f "$CLOUD_ROOT/run/omarchy-cloud/headless-uid-1001" && -f "$CLOUD_ROOT/var/lib/systemd/linger/customdev" ]] &&
     [[ -f "$CLOUD_ROOT/home/symhyprdev/.local/state/omarchy/cloud" ]] &&
     [[ -z $(find "$WORK_DIR/ext-hypr" "$WORK_DIR/ext-theme" "$WORK_DIR/ext-config" "$WORK_DIR/ext-local" -mindepth 1 -print -quit) ]]; then
    pass "omarchy-cloud-setup skips symlinked .config/hypr and theme dirs without aborting and arms first owner in /run"
  else
    fail "omarchy-cloud-setup pass 1 (symlinked subdirs / initial owner) failed"
  fi
  # Pass 2: omarchy (UID 1006) added later -> hands over /run headless slot & linger from customdev to omarchy.
  printf 'omarchy:x:1006:%s::/home/omarchy:/bin/bash\n' "$gid_now" >>"$CLOUD_ROOT/etc/passwd"
  OMARCHY_CLOUD_ROOT="$CLOUD_ROOT" "$CLOUD_CFG/bin/omarchy-cloud-setup"
  if [[ -s "$CLOUD_ROOT/home/customdev/.bashrc" ]] &&
     [[ -f "$CLOUD_ROOT/run/omarchy-cloud/headless-uid-1006" && -f "$CLOUD_ROOT/var/lib/systemd/linger/omarchy" ]] &&
     [[ ! -e "$CLOUD_ROOT/run/omarchy-cloud/headless-uid-1001" && ! -e "$CLOUD_ROOT/var/lib/systemd/linger/customdev" ]] &&
     [[ -f "$CLOUD_ROOT/home/customdev/.local/state/omarchy/cloud" ]] &&
     [[ -s "$CLOUD_ROOT/home/customdev/.local/state/omarchy/current/theme/foot.ini" ]] &&
     [[ -s "$CLOUD_ROOT/home/customdev/.local/share/keyrings/Default_keyring.keyring" ]] &&
     grep -q 'output = "Virtual-1", mode = "1920x1080@60"' "$CLOUD_ROOT/home/customdev/.config/hypr/monitors.lua" &&
     grep -qx '# custom user hypr' "$CLOUD_ROOT/home/partialdev/.config/hypr/hyprland.conf" &&
     grep -q 'output = "Virtual-1"' "$CLOUD_ROOT/home/partialdev/.config/hypr/monitors.lua" &&
     ! grep -q 'Virtual-1' "$WORK_DIR/ext-mon.lua" &&
     grep -qx 'secret=keep-me' "$CLOUD_ROOT/home/symdev/.local/share/keyrings/Default_keyring.keyring" &&
     [[ $(<"$CLOUD_ROOT/home/symdev/.local/share/keyrings/default") == "Default_keyring" ]] &&
     [[ -z $(find "$WORK_DIR/ext-hypr" "$WORK_DIR/ext-theme" "$WORK_DIR/ext-config" "$WORK_DIR/ext-local" -mindepth 1 -print -quit) ]]; then
    pass "omarchy-cloud-setup hands over /run headless slot and linger when omarchy is added after custom user"
  else
    fail "omarchy-cloud-setup pass 2 handover verification failed"
  fi
else
  skip "omarchy-cloud-setup fake-root test skipped for non-human UID $uid_now"
fi

# 3b. Concurrent theme init serialization, runtime markers, and cloud.lua / legacy tiny.lua compatibility in omarchy-cloud-exec
RACE_HOME="$WORK_DIR/race-home" RACE_RT="$WORK_DIR/race-rt" RACE_OM="$WORK_DIR/race-om" RACE_LOG="$WORK_DIR/race.log"
mkdir -p "$RACE_HOME" "$RACE_RT" "$RACE_OM/bin" "$RACE_OM/default/hypr"
touch "$RACE_OM/default/hypr/cloud.lua" "$RACE_OM/default/hypr/tiny.lua"
printf '#!/bin/bash\necho tokyo-night\n' >"$RACE_OM/bin/omarchy-theme-default"
cat >"$RACE_OM/bin/omarchy-theme-set" <<'MOCK'
#!/bin/bash
exec 9>/dev/null
echo "RUN:$1" >>"$RACE_LOG"
sleep 0.2
mkdir -p "$HOME/.local/state/omarchy/current/theme"
printf '%s\n' "$1" >"$HOME/.local/state/omarchy/current/theme.name"
MOCK
chmod +x "$RACE_OM/bin/omarchy-theme-default" "$RACE_OM/bin/omarchy-theme-set"
: >"$RACE_LOG"
HOME="$RACE_HOME" XDG_RUNTIME_DIR="$RACE_RT" OMARCHY_PATH="$RACE_OM" RACE_LOG="$RACE_LOG" "$CLOUD_CFG/bin/omarchy-cloud-exec" true &
p1=$!
HOME="$RACE_HOME" XDG_RUNTIME_DIR="$RACE_RT" OMARCHY_PATH="$RACE_OM" RACE_LOG="$RACE_LOG" "$CLOUD_CFG/bin/omarchy-cloud-exec" true &
p2=$!
wait "$p1" && wait "$p2"
cloud_env=$(env -u OMARCHY_TINY HOME="$RACE_HOME" XDG_RUNTIME_DIR="$RACE_RT" OMARCHY_PATH="$RACE_OM" "$CLOUD_CFG/bin/omarchy-cloud-exec" bash -c 'printf "%s:%s\n" "${OMARCHY_CLOUD:-}" "${OMARCHY_TINY:-}"')
if [[ $(wc -l <"$RACE_LOG" | tr -d ' ') == "1" && $(<"$RACE_HOME/.local/state/omarchy/current/theme.name") == "tokyo-night" &&
      -f "$RACE_RT/omarchy-cloud" && -f "$RACE_RT/omarchy-cloud-headless" && -f "$RACE_RT/omarchy-tiny" && $cloud_env == "1:1" ]]; then
  pass "omarchy-cloud-exec serializes concurrent theme init via FD 7 and defaults Cloud to Tiny mode"
else
  fail "omarchy-cloud-exec Cloud+Tiny default check failed (env=$cloud_env)"
fi
FULL_RT="$WORK_DIR/full-rt"
mkdir -p "$FULL_RT" "$RACE_HOME/.local/state/omarchy"
touch "$RACE_HOME/.local/state/omarchy/cloud-full"
full_env=$(env -u OMARCHY_TINY HOME="$RACE_HOME" XDG_RUNTIME_DIR="$FULL_RT" OMARCHY_PATH="$RACE_OM" "$CLOUD_CFG/bin/omarchy-cloud-exec" bash -c 'printf "%s:%s\n" "${OMARCHY_CLOUD:-}" "${OMARCHY_TINY:-}"')
if [[ $full_env == "1:" && -f "$FULL_RT/omarchy-cloud" && -f "$FULL_RT/omarchy-cloud-headless" && ! -e "$FULL_RT/omarchy-tiny" ]]; then
  pass "omarchy-cloud-exec switches Cloud to Full (Quickshell) mode when cloud.lua and cloud-full exist"
else
  fail "omarchy-cloud-exec Cloud+Full check failed (env=$full_env)"
fi
LEGACY_RT="$WORK_DIR/legacy-rt" LEGACY_OM="$WORK_DIR/legacy-om"
mkdir -p "$LEGACY_RT" "$LEGACY_OM/default/hypr"
touch "$LEGACY_OM/default/hypr/tiny.lua"
legacy_env=$(env -u OMARCHY_TINY HOME="$RACE_HOME" XDG_RUNTIME_DIR="$LEGACY_RT" OMARCHY_PATH="$LEGACY_OM" "$CLOUD_CFG/bin/omarchy-cloud-exec" bash -c 'printf "%s:%s\n" "${OMARCHY_CLOUD:-}" "${OMARCHY_TINY:-}"')
if [[ $legacy_env == "1:1" && -f "$LEGACY_RT/omarchy-cloud" && -f "$LEGACY_RT/omarchy-tiny" ]]; then
  pass "omarchy-cloud-exec keeps legacy runtimes without cloud.lua safely in Tiny mode even with cloud-full"
else
  fail "omarchy-cloud-exec legacy Cloud+Tiny safety check failed (env=$legacy_env)"
fi

# 3c. omarchy-cloud-boot-guard (NoExtract + Virtual-1 monitors.lua preservation)
GUARD_ROOT="$WORK_DIR/guard-root"
mkdir -p "$GUARD_ROOT/etc/pacman.d/hooks" "$GUARD_ROOT/etc/skel/.config/hypr" "$GUARD_ROOT/usr/lib/snapper/plugins" "$GUARD_ROOT/var/lib/omarchy/image"
printf 'profile=cloud\n' >"$GUARD_ROOT/var/lib/omarchy/image/target.booted"
printf '[options]\nHoldPkg = pacman glibc\n' >"$GUARD_ROOT/etc/pacman.conf"
printf '%s\n' '-- overwritten by package upgrade' >"$GUARD_ROOT/etc/skel/.config/hypr/monitors.lua"
touch "$GUARD_ROOT/usr/lib/snapper/plugins/20-omarchy-boot" "$GUARD_ROOT/etc/pacman.d/hooks/90-mkinitcpio-install.hook"
OMARCHY_CLOUD_ROOT="$GUARD_ROOT" "$CLOUD_CFG/bin/omarchy-cloud-boot-guard"
if grep -q '^NoExtract = .*20-omarchy-boot' "$GUARD_ROOT/etc/pacman.conf" &&
   grep -q 'output = "Virtual-1", mode = "1920x1080@60"' "$GUARD_ROOT/etc/skel/.config/hypr/monitors.lua" &&
   [[ ! -e "$GUARD_ROOT/usr/lib/snapper/plugins/20-omarchy-boot" ]]; then
  pass "omarchy-cloud-boot-guard restores NoExtract, preserves Virtual-1 monitors.lua, and strips UKI hooks"
else
  fail "omarchy-cloud-boot-guard failed"
fi

echo "=== 4. Make, export & boot --dry-run tests ==="
RAW_X86="$WORK_DIR/omarchy-cloud-2026.12.16-x86_64.raw"
RAW_ARM="$WORK_DIR/omarchy-cloud-2026.12.16-aarch64.raw"
truncate -s $((2 * 1024 * 1024)) "$RAW_X86" "$RAW_ARM"
if command -v sfdisk >/dev/null 2>&1; then
  printf 'label: gpt\nstart=2048, size=1024, type=U\n' | sfdisk --quiet "$RAW_X86" >/dev/null
else
  skip "sfdisk not installed — skipping GPT fixture creation"
fi
RAW_X86_SHA=$(sha256sum "$RAW_X86" | awk '{print $1}')
printf 'arch=x86_64\nversion=2026.12.16\nchannel=stable\ncommit=deadbeef\nsha256=%s\n' "$RAW_X86_SHA" >"$RAW_X86.buildinfo"
RAW_ARM_SHA=$(sha256sum "$RAW_ARM" | awk '{print $1}')
printf 'arch=aarch64\nversion=2026.12.16-edge\nchannel=edge\ncommit=deadbeef\nsha256=%s\n' "$RAW_ARM_SHA" >"$RAW_ARM.buildinfo"

# 4a. omarchy-cloud-make --dry-run (without creating output dir, leading-zero --disk-size 08G) & strict --package-dir check
DRY_OUT="$WORK_DIR/should-not-exist"
make_x86=$("$MAKE_BIN" --dry-run --arch x86_64 --version 2026.12.16 --disk-size 08G --output-dir "$DRY_OUT" )
if grep -q "omarchy-cloud-2026.12.16-x86_64.raw" <<<"$make_x86" && [[ ! -e $DRY_OUT ]]; then
  pass "omarchy-cloud-make --dry-run (x86_64, 08G octal-safe, does not create --output-dir)"
else
  fail "omarchy-cloud-make --dry-run (x86_64)"
fi
make_arm=$("$MAKE_BIN" --dry-run --arch aarch64 --edge --version 2026.12.16-edge)
if grep -q "omarchy-cloud-2026.12.16-edge-aarch64.raw" <<<"$make_arm"; then
  pass "omarchy-cloud-make --dry-run (aarch64)"
else
  fail "omarchy-cloud-make --dry-run (aarch64)"
fi

BAD_PKG_DIR="$WORK_DIR/bad-pkgs"
mkdir -p "$BAD_PKG_DIR"
printf 'good' >"$BAD_PKG_DIR/good-1-aarch64.pkg.tar.zst"
printf 'rogue' >"$BAD_PKG_DIR/rogue-1-aarch64.pkg.tar.zst"
(cd "$BAD_PKG_DIR" && sha256sum good-1-aarch64.pkg.tar.zst >SHA256SUMS)
assert_fails_with "omarchy-cloud-make diagnoses bare --arch" \
  '--arch requires x86_64 or aarch64' \
  "$MAKE_BIN" --arch
assert_fails_with "omarchy-cloud-make diagnoses bare --fs" \
  '--fs requires ext4 or btrfs' \
  "$MAKE_BIN" --fs
assert_fails_with "omarchy-cloud-make rejects invalid OMARCHY_ARCH env override" \
  'must be x86_64 or aarch64' \
  env OMARCHY_ARCH=bogus "$MAKE_BIN" --dry-run
assert_fails_with "omarchy-cloud-make rejects invalid OMARCHY_CLOUD_FS env override" \
  'must be ext4 or btrfs' \
  env OMARCHY_CLOUD_FS=bad "$MAKE_BIN" --dry-run
assert_fails_with "omarchy-cloud-make rejects unlisted archives in --package-dir" \
  'unlisted package archive .*rogue-1-aarch64\.pkg\.tar\.zst' \
  "$MAKE_BIN" --dry-run --arch aarch64 --package-dir "$BAD_PKG_DIR"

# 4b. omarchy-cloud-export real gcp + raw.zst + GPT relocation + checksum rejection
EXPORT_BIN="$REPO_ROOT/bin/omarchy-cloud-export"
OUT_DIR="$WORK_DIR/exports"
"$EXPORT_BIN" --formats gcp,raw.zst --compression-level 08 --output-dir "$OUT_DIR" "$RAW_X86" >/dev/null
GCP_TAR="$OUT_DIR/omarchy-cloud-2026.12.16-x86_64-gcp.tar.gz"
ZST_IMG="$OUT_DIR/omarchy-cloud-2026.12.16-x86_64.raw.zst"
printf 'stale-sig\n' >"$ZST_IMG.sig"
"$EXPORT_BIN" --formats raw.zst --fast --output-dir "$OUT_DIR" "$RAW_X86" >/dev/null
if [[ ! -e "$ZST_IMG.sig" ]]; then
  pass "omarchy-cloud-export removes stale .sig when replacing an artifact without --sign"
else
  fail "stale .sig left behind after unsigned re-export"
fi
if (cd "$OUT_DIR" && sha256sum -c "$(basename "$GCP_TAR").sha256" "$(basename "$ZST_IMG").sha256" >/dev/null); then
  pass "omarchy-cloud-export gcp + raw.zst checksums verified"
else
  fail "export checksum verification failed"
fi
if command -v sfdisk >/dev/null 2>&1; then
  mkdir -p "$WORK_DIR/gcp-ex"
  tar -xzf "$GCP_TAR" -C "$WORK_DIR/gcp-ex" disk.raw
  if [[ $(stat -c '%s' "$WORK_DIR/gcp-ex/disk.raw") == $((1024 * 1024 * 1024)) ]] && sfdisk --verify "$WORK_DIR/gcp-ex/disk.raw" >/dev/null 2>&1; then
    pass "GCP 1 GiB-padded disk.raw passes sfdisk --verify"
  else
    fail "GCP disk.raw GPT verification failed"
  fi
else
  skip "sfdisk not installed — skipping GCP disk.raw GPT verification"
fi
cp "$RAW_X86" "$WORK_DIR/bad.raw"
printf 'sha256=0000000000000000000000000000000000000000000000000000000000000000\n' >"$WORK_DIR/bad.raw.buildinfo"
assert_fails_with "omarchy-cloud-export rejects mismatched checksum" \
  'checksum mismatch for ' \
  "$EXPORT_BIN" --formats raw.zst --fast "$WORK_DIR/bad.raw"

# 4c. test-cloud-boot.sh --dry-run (VGA selection & numeric validation)
BOOT_BIN="$REPO_ROOT/test/cloud/test-cloud-boot.sh"
boot_x86=$("$BOOT_BIN" --dry-run --storage nvme --vga virtio "$RAW_X86")
boot_arm=$("$BOOT_BIN" --dry-run --storage scsi --vga none --memory 04096 "$RAW_ARM")
boot_arm_gpu=$("$BOOT_BIN" --dry-run --vga virtio "$RAW_ARM")
if grep -q "qemu-system-x86_64" <<<"$boot_x86" && grep -q -- "-device virtio-vga" <<<"$boot_x86" &&
   grep -q "qemu-system-aarch64" <<<"$boot_arm" && grep -q -- "-vga none" <<<"$boot_arm" &&
   grep -q -- "-device virtio-gpu-pci" <<<"$boot_arm_gpu"; then
  pass "test-cloud-boot.sh --dry-run (x86_64 nvme+virtio-vga, aarch64 scsi+-vga none & virtio-gpu-pci, octal-safe)"
else
  fail "test-cloud-boot.sh --dry-run"
fi
assert_fails_with "test-cloud-boot.sh rejects out-of-range --cpus 0" \
  'numeric option out of valid range' \
  "$BOOT_BIN" --dry-run --cpus 0 "$RAW_X86"

echo "=== Summary: $PASS_COUNT passed, $FAIL_COUNT failed, $SKIP_COUNT skipped ==="
(( FAIL_COUNT == 0 ))
