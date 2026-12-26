#!/bin/bash
# Static, lint, hygiene, functional helper, and mocked publisher verification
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
  "$REPO_ROOT/bin/omarchy-cloud-publish-aws"
  "$REPO_ROOT/bin/omarchy-cloud-publish-gcp"
  "$REPO_ROOT/builder/build-cloud-image.sh"
  "$REPO_ROOT/configs/cloud/bin/omarchy-cloud-setup"
  "$REPO_ROOT/configs/cloud/bin/omarchy-cloud-exec"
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
assert_grep "builder runs omarchy-apply-system --defer-provisioning" 'omarchy-apply-system --defer-provisioning' "$BUILD_SH"
assert_grep "builder stamps /etc/.updated and /var/.updated" '"[$]mount_root/etc/\.updated" "[$]mount_root/var/\.updated"' "$BUILD_SH"
assert_grep "builder installs UEFI fallbacks BOOTX64.EFI & BOOTAA64.EFI" 'BOOTX64\.EFI' "$BUILD_SH"
assert_grep "builder supports aarch64 BOOTAA64.EFI & dual serial consoles" 'console=ttyAMA0,115200n8 console=ttyS0,115200n8' "$BUILD_SH"
assert_grep "builder enforces fatal required cloud driver matrix" 'required_cloud_modules=.*nvme.*ena.*gve.*hv_vmbus.*hv_storvsc.*hv_netvsc.*vkms' "$BUILD_SH"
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
assert_grep "docs Option B runs seal and poweroff inside a single root shell" "sudo sh -c 'omarchy-cloud-seal --keep-users && poweroff'" "$REPO_ROOT/docs/cloud-images.md"
assert_grep "omarchy-cloud-setup drops privileges via runuser on live home provisioning" 'runuser -u "[$]username" -- /bin/bash "[$]SCRIPT_SELF" --provision-user' "$CLOUD_CFG/bin/omarchy-cloud-setup"
assert_grep "omarchy-cloud-seal drops privileges via setpriv (without PAM) on live home scrubbing" 'setpriv --reuid="[$](u_uid|uid)" --regid="[$](u_gid|gid)" --init-groups --no-new-privs -- /bin/bash "[$]SCRIPT_SELF" --scrub-home' "$CLOUD_CFG/bin/omarchy-cloud-seal"
assert_grep "omarchy-cloud-seal overwrites credential files with shred and clears freed blocks" 'shred -f -n 0 -z -u' "$CLOUD_CFG/bin/omarchy-cloud-seal"
if jq -e '.files[] | select(.path == "docs/cloud-images.md")' "$REPO_ROOT/.greptile/files.json" >/dev/null 2>&1; then
  pass ".greptile/files.json indexes docs/cloud-images.md"
else
  fail ".greptile/files.json missing docs/cloud-images.md entry"
fi

if command -v udevadm >/dev/null 2>&1; then
  if udevadm verify "$CLOUD_CFG/udev/70-omarchy-vkms.rules" "$CLOUD_CFG/udev/75-omarchy-cloud-network-fallback.rules" >/dev/null 2>&1; then
    pass "udevadm verify passes on cloud udev rules"
  else
    fail "udevadm verify failed on cloud udev rules"
  fi
else
  skip "udevadm not installed"
fi

for pkg in \
  cloud-init cloud-guest-utils dhcpcd tailscale gliff hyprland seatd openssh \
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
  '^[[:space:]]*(linux-firmware|libreoffice|cups|bluez|brightnessctl|ddcutil|networkmanager|plymouth|greetd|obsidian|localsend|superwhisper-bin|fcitx5|alsa-utils|wireplumber|quickshell|sway|gvfs-|udisks2|omarchy-local-ai)' \
  "$PKG_LIST"

echo "=== 3. Runtime helper functional tests ==="
uid_now=$(id -u); gid_now=$(id -g)

# 3a. omarchy-cloud-setup (default + custom + partial .config/hypr + symlink & keyring preservation)
if (( uid_now >= 1000 && uid_now < 65534 )); then
  CLOUD_ROOT="$WORK_DIR/cloud-root"
  mkdir -p "$CLOUD_ROOT/etc/skel/.config/hypr" "$CLOUD_ROOT/etc/skel/.local/state/omarchy/current/theme" \
    "$CLOUD_ROOT/usr/share/omarchy/themes/tokyo-night" "$CLOUD_ROOT/var/lib/cloud/data" \
    "$CLOUD_ROOT/home/omarchy" "$CLOUD_ROOT/home/customdev" "$CLOUD_ROOT/home/partialdev/.config/hypr" \
    "$CLOUD_ROOT/home/symdev/.config/hypr" "$CLOUD_ROOT/home/symdev/.local/share/keyrings" \
    "$CLOUD_ROOT/home/symancestordev" "$WORK_DIR/ext-config" "$WORK_DIR/ext-local"
  cp "$CLOUD_CFG/skel/foot.ini" "$CLOUD_ROOT/etc/skel/.local/state/omarchy/current/theme/foot.ini"
  printf '# bashrc\n' >"$CLOUD_ROOT/etc/skel/.bashrc"
  printf '# hypr\n' >"$CLOUD_ROOT/etc/skel/.config/hypr/hyprland.conf"
  printf '%s\n' '-- comment mentioning Virtual-1 only' >"$CLOUD_ROOT/etc/skel/.config/hypr/monitors.lua"
  printf '# custom user hypr\n' >"$CLOUD_ROOT/home/partialdev/.config/hypr/hyprland.conf"
  printf '%s\n' '-- external target' >"$WORK_DIR/ext-mon.lua"
  ln -sfn "$WORK_DIR/ext-mon.lua" "$CLOUD_ROOT/home/symdev/.config/hypr/monitors.lua"
  printf '[keyring]\nsecret=keep-me\n' >"$CLOUD_ROOT/home/symdev/.local/share/keyrings/Default_keyring.keyring"
  ln -sfn "$WORK_DIR/ext-config" "$CLOUD_ROOT/home/symancestordev/.config"
  ln -sfn "$WORK_DIR/ext-local" "$CLOUD_ROOT/home/symancestordev/.local"
  printf 'iid-001\n' >"$CLOUD_ROOT/var/lib/cloud/data/instance-id"
  cat >"$CLOUD_ROOT/etc/passwd" <<EOF
root:x:0:0:root:/root:/bin/bash
omarchy:x:${uid_now}:${gid_now}::/home/omarchy:/bin/bash
customdev:x:${uid_now}:${gid_now}::/home/customdev:/bin/bash
partialdev:x:${uid_now}:${gid_now}::/home/partialdev:/bin/bash
symdev:x:${uid_now}:${gid_now}::/home/symdev:/bin/bash
symancestordev:x:${uid_now}:${gid_now}::/home/symancestordev:/bin/bash
EOF
  OMARCHY_CLOUD_ROOT="$CLOUD_ROOT" "$CLOUD_CFG/bin/omarchy-cloud-setup"
  if [[ -s "$CLOUD_ROOT/home/customdev/.bashrc" ]] &&
     [[ -f "$CLOUD_ROOT/home/customdev/.local/state/omarchy/cloud" ]] &&
     [[ -s "$CLOUD_ROOT/home/customdev/.local/state/omarchy/current/theme/foot.ini" ]] &&
     [[ -s "$CLOUD_ROOT/home/customdev/.local/share/keyrings/Default_keyring.keyring" ]] &&
     grep -q 'output = "Virtual-1", mode = "1920x1080@60"' "$CLOUD_ROOT/home/customdev/.config/hypr/monitors.lua" &&
     [[ -f "$CLOUD_ROOT/var/lib/systemd/linger/customdev" ]] &&
     grep -qx '# custom user hypr' "$CLOUD_ROOT/home/partialdev/.config/hypr/hyprland.conf" &&
     grep -q 'output = "Virtual-1"' "$CLOUD_ROOT/home/partialdev/.config/hypr/monitors.lua" &&
     ! grep -q 'Virtual-1' "$WORK_DIR/ext-mon.lua" &&
     grep -qx 'secret=keep-me' "$CLOUD_ROOT/home/symdev/.local/share/keyrings/Default_keyring.keyring" &&
     [[ $(<"$CLOUD_ROOT/home/symdev/.local/share/keyrings/default") == "Default_keyring" ]] &&
     [[ -z $(find "$WORK_DIR/ext-config" "$WORK_DIR/ext-local" -mindepth 1 -print -quit) ]]; then
    pass "omarchy-cloud-setup provisions custom/partial users safely without clobbering user files, keyrings, or symlinks"
  else
    fail "omarchy-cloud-setup fake-root verification failed"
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
      -f "$RACE_RT/omarchy-cloud" && -f "$RACE_RT/omarchy-cloud-headless" && ! -e "$RACE_RT/omarchy-tiny" && $cloud_env == "1:" ]]; then
  pass "omarchy-cloud-exec serializes concurrent theme init via FD 7 and runs pure Cloud mode when cloud.lua exists"
else
  fail "omarchy-cloud-exec native cloud.lua mode check failed (env=$cloud_env)"
fi
LEGACY_RT="$WORK_DIR/legacy-rt" LEGACY_OM="$WORK_DIR/legacy-om"
mkdir -p "$LEGACY_RT" "$LEGACY_OM/default/hypr"
touch "$LEGACY_OM/default/hypr/tiny.lua"
legacy_env=$(env -u OMARCHY_TINY HOME="$RACE_HOME" XDG_RUNTIME_DIR="$LEGACY_RT" OMARCHY_PATH="$LEGACY_OM" "$CLOUD_CFG/bin/omarchy-cloud-exec" bash -c 'printf "%s:%s\n" "${OMARCHY_CLOUD:-}" "${OMARCHY_TINY:-}"')
if [[ $legacy_env == "1:1" && -f "$LEGACY_RT/omarchy-cloud" && -f "$LEGACY_RT/omarchy-tiny" ]]; then
  pass "omarchy-cloud-exec activates legacy OMARCHY_TINY=1 fallback when runtime lacks cloud.lua"
else
  fail "omarchy-cloud-exec legacy fallback failed (env=$legacy_env)"
fi

# 3c. omarchy-cloud-seal (guards, --root validation, Arch dbus machine-id symlink, intra-home file/dir dotfiles scrub, independent home/system escape refusals)
SEAL_ROOT="$WORK_DIR/seal-root"
mkdir -p "$SEAL_ROOT"/{etc/ssh/sshd_config.d,etc/sudoers.d,etc/pacman.d/gnupg,etc/systemd/network,run/systemd/network,tmp,var/tmp,var/lib/dbus,var/lib/tailscale,var/lib/waagent,var/lib/dhcpcd,var/lib/systemd/linger,var/lib/omarchy/image,var/lib/cloud/instances/1,var/log/journal/abc,boot/loader,root/.ssh,root/.local/share/keyrings,root/.aws/sso,home/omarchy/.ssh,home/omarchy/.local/share/keyrings,home/omarchy/.local/state/omarchy/agents/accounts/claude/work,home/omarchy/.local/state/omarchy/browser,home/omarchy/.aws/sso,home/omarchy/.docker,home/omarchy/.pi/agent,home/omarchy/.grok,home/omarchy/.gemini/antigravity-cli,home/omarchy/.config,home/omarchy/dotfiles/gh,home/omarchy/dotfiles/keys}
ln -sfn "/etc/machine-id" "$SEAL_ROOT/var/lib/dbus/machine-id"
ln -sfn "../etc" "$SEAL_ROOT/tmp/link-to-etc"
ln -sfn "/usr" "$SEAL_ROOT/var/tmp/link-to-usr"
ln -sfn "../dotfiles/gh" "$SEAL_ROOT/home/omarchy/.config/gh"
ln -sfn "../dotfiles/keys/id_ed25519" "$SEAL_ROOT/home/omarchy/.ssh/id_ed25519"
printf 'abcd\n' >"$SEAL_ROOT/etc/machine-id"
touch "$SEAL_ROOT/etc/ssh/ssh_host_ed25519_key" "$SEAL_ROOT/etc/ssh/sshd_config.d/50-cloud-init.conf" \
  "$SEAL_ROOT/etc/sudoers.d/90-cloud-init-users" "$SEAL_ROOT/etc/systemd/network/10-cloud-init-ens5.network" \
  "$SEAL_ROOT/etc/systemd/network/10-cloud-init-bond0.netdev" "$SEAL_ROOT/var/lib/tailscale/tailscaled.state" \
  "$SEAL_ROOT/var/lib/waagent/provisioned" "$SEAL_ROOT/var/lib/dhcpcd/duid" "$SEAL_ROOT/var/lib/systemd/linger/omarchy" \
  "$SEAL_ROOT/var/log/cloud-init.log" "$SEAL_ROOT/var/log/cloud-init-output.log" "$SEAL_ROOT/var/log/journal/abc/system.journal" \
  "$SEAL_ROOT/var/lib/omarchy/image/target.booted" "$SEAL_ROOT/root/.ssh/custom_key" \
  "$SEAL_ROOT/root/.local/share/keyrings/Default_keyring.keyring" "$SEAL_ROOT/root/.netrc" \
  "$SEAL_ROOT/home/omarchy/.ssh/authorized_keys" "$SEAL_ROOT/home/omarchy/.ssh/custom_prod_key" \
  "$SEAL_ROOT/home/omarchy/dotfiles/keys/id_ed25519" \
  "$SEAL_ROOT/home/omarchy/.local/share/keyrings/Default_keyring.keyring" \
  "$SEAL_ROOT/home/omarchy/.git-credentials" "$SEAL_ROOT/home/omarchy/.aws/credentials" \
  "$SEAL_ROOT/home/omarchy/.aws/sso/cache.json" "$SEAL_ROOT/home/omarchy/.docker/config.json" \
  "$SEAL_ROOT/home/omarchy/.pi/agent/auth.json" "$SEAL_ROOT/home/omarchy/dotfiles/gh/hosts.yml" \
  "$SEAL_ROOT/home/omarchy/.local/state/omarchy/agents/accounts/claude/work/.credentials.json" \
  "$SEAL_ROOT/home/omarchy/.local/state/omarchy/browser/Cookies" \
  "$SEAL_ROOT/home/omarchy/.grok/auth.json" \
  "$SEAL_ROOT/home/omarchy/.gemini/antigravity-cli/antigravity-oauth-token"
printf 'omarchy:x:1000:1000::/home/omarchy:/bin/bash\nnohomeuser:x:1001:1001::/nonexistent:/bin/bash\n' >"$SEAL_ROOT/etc/passwd"
assert_fails_with "omarchy-cloud-seal rejects unacknowledged human users" \
  'human user\(s\) still exist: omarchy nohomeuser' \
  "$CLOUD_CFG/bin/omarchy-cloud-seal" --root "$SEAL_ROOT"
assert_fails_with "omarchy-cloud-seal rejects --root combined with --remove-user" \
  '--remove-user cannot be combined with --root' \
  "$CLOUD_CFG/bin/omarchy-cloud-seal" --root "$SEAL_ROOT" --remove-user omarchy
assert_fails_with "omarchy-cloud-seal rejects --root / with --remove-user" \
  '--root cannot target the live root filesystem' \
  "$CLOUD_CFG/bin/omarchy-cloud-seal" --root / --remove-user omarchy --dry-run
assert_fails_with "omarchy-cloud-seal rejects --root / with --keep-users" \
  '--root cannot target the live root filesystem' \
  "$CLOUD_CFG/bin/omarchy-cloud-seal" --root / --keep-users --dry-run
assert_fails_with "omarchy-cloud-seal rejects nonexistent --root directory" \
  '--root directory not found:' \
  "$CLOUD_CFG/bin/omarchy-cloud-seal" --root "$WORK_DIR/nonexistent-root" --dry-run
SEAL_NOHOME="$WORK_DIR/seal-nohome"
mkdir -p "$SEAL_NOHOME/etc"
printf 'nohomeuser:x:1001:1001::/nonexistent:/bin/bash\n' >"$SEAL_NOHOME/etc/passwd"
assert_fails_with "omarchy-cloud-seal refuses retained human user even without a home directory" \
  'human user\(s\) still exist: nohomeuser' \
  "$CLOUD_CFG/bin/omarchy-cloud-seal" --root "$SEAL_NOHOME" --dry-run

# Verify omarchy-cloud-seal invokes shred on credential files (including ssh_host_*, private keys, and tailscale state).
MOCK_SHRED="$WORK_DIR/mock-shred" SHRED_LOG="$WORK_DIR/shred.log"
mkdir -p "$MOCK_SHRED"
REAL_SHRED=$(command -v shred)
cat >"$MOCK_SHRED/shred" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >>"$SHRED_LOG"
exec "$REAL_SHRED" "\$@"
EOF
chmod +x "$MOCK_SHRED/shred"
: >"$SHRED_LOG"
PATH="$MOCK_SHRED:$PATH" "$CLOUD_CFG/bin/omarchy-cloud-seal" --root "$SEAL_ROOT" --keep-users >/dev/null 2>&1
if [[ -f "$SEAL_ROOT/etc/machine-id" && ! -s "$SEAL_ROOT/etc/machine-id" && ! -L "$SEAL_ROOT/var/lib/dbus/machine-id" ]] &&
   [[ ! -L "$SEAL_ROOT/tmp/link-to-etc" && ! -L "$SEAL_ROOT/var/tmp/link-to-usr" && -f "$SEAL_ROOT/etc/passwd" ]] &&
   [[ ! -e "$SEAL_ROOT/etc/ssh/ssh_host_ed25519_key" && ! -e "$SEAL_ROOT/etc/ssh/sshd_config.d/50-cloud-init.conf" ]] &&
   [[ ! -e "$SEAL_ROOT/etc/sudoers.d/90-cloud-init-users" && ! -e "$SEAL_ROOT/var/lib/dhcpcd/duid" ]] &&
   [[ ! -e "$SEAL_ROOT/var/log/cloud-init.log" && ! -e "$SEAL_ROOT/var/log/cloud-init-output.log" && ! -e "$SEAL_ROOT/var/log/journal/abc" ]] &&
   [[ ! -e "$SEAL_ROOT/etc/systemd/network/10-cloud-init-ens5.network" && ! -e "$SEAL_ROOT/etc/systemd/network/10-cloud-init-bond0.netdev" ]] &&
   [[ ! -e "$SEAL_ROOT/var/lib/waagent/provisioned" && ! -e "$SEAL_ROOT/var/lib/tailscale/tailscaled.state" ]] &&
   [[ ! -e "$SEAL_ROOT/root/.ssh/custom_key" && ! -e "$SEAL_ROOT/root/.local/share/keyrings/Default_keyring.keyring" && ! -e "$SEAL_ROOT/root/.netrc" ]] &&
   [[ ! -e "$SEAL_ROOT/home/omarchy/.ssh/authorized_keys" && ! -e "$SEAL_ROOT/home/omarchy/.ssh/custom_prod_key" ]] &&
   [[ ! -e "$SEAL_ROOT/home/omarchy/dotfiles/keys/id_ed25519" && ! -L "$SEAL_ROOT/home/omarchy/.ssh/id_ed25519" ]] &&
   [[ ! -e "$SEAL_ROOT/home/omarchy/.local/share/keyrings/Default_keyring.keyring" && ! -e "$SEAL_ROOT/home/omarchy/.aws/sso/cache.json" ]] &&
   [[ ! -e "$SEAL_ROOT/home/omarchy/.docker/config.json" && ! -e "$SEAL_ROOT/home/omarchy/.pi/agent/auth.json" ]] &&
   [[ ! -e "$SEAL_ROOT/home/omarchy/.git-credentials" && ! -e "$SEAL_ROOT/home/omarchy/.aws/credentials" && ! -e "$SEAL_ROOT/home/omarchy/dotfiles/gh/hosts.yml" ]] &&
   [[ ! -e "$SEAL_ROOT/home/omarchy/.local/state/omarchy/agents/accounts" && ! -e "$SEAL_ROOT/home/omarchy/.local/state/omarchy/browser" ]] &&
   [[ ! -e "$SEAL_ROOT/home/omarchy/.grok" && ! -e "$SEAL_ROOT/home/omarchy/.gemini/antigravity-cli" ]] &&
   [[ -f "$SEAL_ROOT/var/lib/omarchy/image/pacman-keyring" && -f "$SEAL_ROOT/var/lib/omarchy/image/target" ]] &&
   grep -q 'ssh_host_ed25519_key' "$SHRED_LOG" &&
   grep -q 'dotfiles/keys/id_ed25519' "$SHRED_LOG" &&
   grep -q 'tailscaled\.state' "$SHRED_LOG"; then
  pass "omarchy-cloud-seal shreds credentials/tailscale/host keys, scrubs Arch dbus machine-id symlink, sudoers/cloud-init/dhcpcd/journal, and intra-home dotfiles symlinks"
else
  fail "omarchy-cloud-seal left stale state, missed intra-home dotfiles symlink, or skipped shred"
fi
SEAL_FILE_ESC="$WORK_DIR/seal-file-escape" SEAL_FILE_EXT="$WORK_DIR/seal-file-external"
mkdir -p "$SEAL_FILE_ESC"/{etc,home/symuser/.ssh} "$SEAL_FILE_EXT"
printf 'keep-ssh\n' >"$SEAL_FILE_EXT/secret_key"
ln -sfn "$SEAL_FILE_EXT/secret_key" "$SEAL_FILE_ESC/home/symuser/.ssh/id_ed25519"
printf 'symuser:x:1002:1002::/home/symuser:/bin/bash\n' >"$SEAL_FILE_ESC/etc/passwd"
assert_fails_with "omarchy-cloud-seal independently refuses escaping home file symlinks with explicit confinement error" \
  'refusing to touch path escaping .*id_ed25519' \
  "$CLOUD_CFG/bin/omarchy-cloud-seal" --root "$SEAL_FILE_ESC" --keep-users
if [[ -f "$SEAL_FILE_EXT/secret_key" ]]; then
  pass "omarchy-cloud-seal left external file symlink target untouched"
else
  fail "omarchy-cloud-seal modified external file symlink target"
fi
SEAL_SELF_ESC="$WORK_DIR/seal-self-escape"
mkdir -p "$SEAL_SELF_ESC"/{etc,home/symuser/.ssh}
printf 'keep-home-file\n' >"$SEAL_SELF_ESC/home/symuser/important.txt"
ln -sfn ".." "$SEAL_SELF_ESC/home/symuser/.ssh/self"
printf 'symuser:x:1002:1002::/home/symuser:/bin/bash\n' >"$SEAL_SELF_ESC/etc/passwd"
assert_fails_with "omarchy-cloud-seal refuses credential symlink targeting home directory itself" \
  'refusing to touch path escaping .*\.ssh/self' \
  "$CLOUD_CFG/bin/omarchy-cloud-seal" --root "$SEAL_SELF_ESC" --keep-users
if [[ -f "$SEAL_SELF_ESC/home/symuser/important.txt" ]]; then
  pass "omarchy-cloud-seal preserved home files when credential symlink targets home directory"
else
  fail "omarchy-cloud-seal followed symlink targeting home directory"
fi
for self_dir in .cache .ssh .local/share/keyrings; do
  SEAL_DSELF="$WORK_DIR/seal-dself-${self_dir//\//-}"
  mkdir -p "$SEAL_DSELF"/{etc,home/symuser/.local/share}
  printf 'keep-home-file\n' >"$SEAL_DSELF/home/symuser/important.txt"
  ln -sfn "$SEAL_DSELF/home/symuser" "$SEAL_DSELF/home/symuser/$self_dir"
  printf 'symuser:x:1002:1002::/home/symuser:/bin/bash\n' >"$SEAL_DSELF/etc/passwd"
  assert_fails_with "omarchy-cloud-seal refuses $self_dir symlink resolving to home directory itself" \
    "refusing to touch path escaping .*${self_dir}" \
    "$CLOUD_CFG/bin/omarchy-cloud-seal" --root "$SEAL_DSELF" --keep-users
  if [[ -f "$SEAL_DSELF/home/symuser/important.txt" ]]; then
    pass "omarchy-cloud-seal preserved home files for $self_dir self-symlink"
  else
    fail "omarchy-cloud-seal cleared home directory via $self_dir self-symlink"
  fi
done
SEAL_DIR_ESC="$WORK_DIR/seal-dir-escape" SEAL_DIR_EXT="$WORK_DIR/seal-dir-external"
mkdir -p "$SEAL_DIR_ESC"/{etc,home/symuser} "$SEAL_DIR_EXT"/{aws,cache}
printf 'keep-aws\n' >"$SEAL_DIR_EXT/aws/credentials"
printf 'keep-cache\n' >"$SEAL_DIR_EXT/cache/file"
ln -sfn "$SEAL_DIR_EXT/aws" "$SEAL_DIR_ESC/home/symuser/.aws"
ln -sfn "$SEAL_DIR_EXT/cache" "$SEAL_DIR_ESC/home/symuser/.cache"
printf 'symuser:x:1002:1002::/home/symuser:/bin/bash\n' >"$SEAL_DIR_ESC/etc/passwd"
assert_fails_with "omarchy-cloud-seal independently refuses escaping home directory symlinks" \
  'refusing to touch path escaping .*\.cache' \
  "$CLOUD_CFG/bin/omarchy-cloud-seal" --root "$SEAL_DIR_ESC" --keep-users
if [[ -f "$SEAL_DIR_EXT/aws/credentials" && -f "$SEAL_DIR_EXT/cache/file" ]]; then
  pass "omarchy-cloud-seal preserved external directory symlink targets"
else
  fail "omarchy-cloud-seal modified external directory symlink targets"
fi
SEAL_SYS_ESC="$WORK_DIR/seal-sys-escape" SEAL_SYS_EXT="$WORK_DIR/seal-sys-external"
mkdir -p "$SEAL_SYS_ESC/etc" "$SEAL_SYS_EXT/etc-ssh"
printf 'keep-host-key\n' >"$SEAL_SYS_EXT/etc-ssh/ssh_host_ed25519_key"
ln -sfn "$SEAL_SYS_EXT/etc-ssh" "$SEAL_SYS_ESC/etc/ssh"
printf 'root:x:0:0:root:/root:/bin/bash\n' >"$SEAL_SYS_ESC/etc/passwd"
assert_fails_with "omarchy-cloud-seal independently refuses escaping system symlinks under --root" \
  'refusing to touch path escaping .*etc/ssh' \
  "$CLOUD_CFG/bin/omarchy-cloud-seal" --root "$SEAL_SYS_ESC"
if [[ -f "$SEAL_SYS_EXT/etc-ssh/ssh_host_ed25519_key" ]]; then
  pass "omarchy-cloud-seal preserved external system symlink target"
else
  fail "omarchy-cloud-seal modified external system symlink target"
fi

# Verify clear_free_space fails closed when mountpoint cannot be trimmed or zero-filled,
# and also fails closed when removing the zero-fill file fails after ENOSPC.
SEAL_RO_MP="$WORK_DIR/seal-ro-mp" MOCK_MP="$WORK_DIR/mock-mp"
mkdir -p "$SEAL_RO_MP"/{etc,var/lib/omarchy/image} "$MOCK_MP"
printf 'root:x:0:0:root:/root:/bin/bash\n' >"$SEAL_RO_MP/etc/passwd"
printf 'abcd\n' >"$SEAL_RO_MP/etc/machine-id"
cat >"$MOCK_MP/mountpoint" <<EOF
#!/bin/bash
[[ "\$*" == *"$SEAL_RO_MP" ]] && exit 0
exit 1
EOF
cat >"$MOCK_MP/fstrim" <<'EOF'
#!/bin/bash
exit 1
EOF
cat >"$MOCK_MP/dd" <<'EOF'
#!/bin/bash
echo "dd: error writing: Read-only file system" >&2
exit 1
EOF
chmod +x "$MOCK_MP/mountpoint" "$MOCK_MP/fstrim" "$MOCK_MP/dd"
assert_fails_with "omarchy-cloud-seal fails closed when freed disk blocks on a mountpoint cannot be cleared" \
  'freed disk blocks could not be cleared' \
  env PATH="$MOCK_MP:$PATH" "$CLOUD_CFG/bin/omarchy-cloud-seal" --root "$SEAL_RO_MP"

SEAL_RMFAIL_MP="$WORK_DIR/seal-rmfail-mp" MOCK_RMFAIL="$WORK_DIR/mock-rmfail"
mkdir -p "$SEAL_RMFAIL_MP"/{etc,var/lib/omarchy/image} "$MOCK_RMFAIL"
printf 'root:x:0:0:root:/root:/bin/bash\n' >"$SEAL_RMFAIL_MP/etc/passwd"
printf 'abcd\n' >"$SEAL_RMFAIL_MP/etc/machine-id"
REAL_RM=$(command -v rm)
cat >"$MOCK_RMFAIL/mountpoint" <<EOF
#!/bin/bash
[[ "\$*" == *"$SEAL_RMFAIL_MP" ]] && exit 0
exit 1
EOF
cat >"$MOCK_RMFAIL/fstrim" <<'EOF'
#!/bin/bash
exit 1
EOF
cat >"$MOCK_RMFAIL/dd" <<'EOF'
#!/bin/bash
echo "dd: error writing: No space left on device" >&2
exit 1
EOF
cat >"$MOCK_RMFAIL/rm" <<EOF
#!/bin/bash
if [[ "\$*" == *".omarchy-cloud-seal-zero."* ]]; then
  echo "rm: cannot remove: Input/output error" >&2
  exit 1
fi
exec "$REAL_RM" "\$@"
EOF
chmod +x "$MOCK_RMFAIL/mountpoint" "$MOCK_RMFAIL/fstrim" "$MOCK_RMFAIL/dd" "$MOCK_RMFAIL/rm"
assert_fails_with "omarchy-cloud-seal fails closed if removing zero-fill file fails after ENOSPC" \
  'failed removing zero-fill file' \
  env PATH="$MOCK_RMFAIL:$PATH" "$CLOUD_CFG/bin/omarchy-cloud-seal" --root "$SEAL_RMFAIL_MP"

# Verify btrfs zero-fill fallback fails closed when chattr +C fails.
SEAL_BTRFS_MP="$WORK_DIR/seal-btrfs-mp" MOCK_BTRFS="$WORK_DIR/mock-btrfs"
mkdir -p "$SEAL_BTRFS_MP"/{etc,var/lib/omarchy/image} "$MOCK_BTRFS"
printf 'root:x:0:0:root:/root:/bin/bash\n' >"$SEAL_BTRFS_MP/etc/passwd"
printf 'abcd\n' >"$SEAL_BTRFS_MP/etc/machine-id"
REAL_STAT=$(command -v stat)
cat >"$MOCK_BTRFS/mountpoint" <<EOF
#!/bin/bash
[[ "\$*" == *"$SEAL_BTRFS_MP" ]] && exit 0
exit 1
EOF
cat >"$MOCK_BTRFS/fstrim" <<'EOF'
#!/bin/bash
exit 1
EOF
cat >"$MOCK_BTRFS/stat" <<EOF
#!/bin/bash
if [[ "\$1" == "-f" && "\$2" == "-c" && "\$3" == "%T" ]]; then
  echo btrfs
  exit 0
fi
exec "$REAL_STAT" "\$@"
EOF
cat >"$MOCK_BTRFS/chattr" <<'EOF'
#!/bin/bash
exit 1
EOF
chmod +x "$MOCK_BTRFS/mountpoint" "$MOCK_BTRFS/fstrim" "$MOCK_BTRFS/stat" "$MOCK_BTRFS/chattr"
assert_fails_with "omarchy-cloud-seal fails closed on btrfs zero-fill fallback when chattr +C fails" \
  'cannot disable CoW/compression \(chattr \+C\) on btrfs' \
  env PATH="$MOCK_BTRFS:$PATH" "$CLOUD_CFG/bin/omarchy-cloud-seal" --root "$SEAL_BTRFS_MP"

# Verify stat -f failure fails closed instead of bypassing btrfs compression check,
# and symlinked ${ROOT}/boot escaping --root is refused before mountpoint/clear_free_space.
SEAL_STATFAIL_MP="$WORK_DIR/seal-statfail-mp" MOCK_STATFAIL="$WORK_DIR/mock-statfail"
mkdir -p "$SEAL_STATFAIL_MP"/{etc,var/lib/omarchy/image} "$MOCK_STATFAIL"
printf 'root:x:0:0:root:/root:/bin/bash\n' >"$SEAL_STATFAIL_MP/etc/passwd"
printf 'abcd\n' >"$SEAL_STATFAIL_MP/etc/machine-id"
cat >"$MOCK_STATFAIL/mountpoint" <<EOF
#!/bin/bash
[[ "\$*" == *"$SEAL_STATFAIL_MP" ]] && exit 0
exit 1
EOF
cat >"$MOCK_STATFAIL/fstrim" <<'EOF'
#!/bin/bash
exit 1
EOF
cat >"$MOCK_STATFAIL/stat" <<EOF
#!/bin/bash
if [[ "\$1" == "-f" ]]; then exit 1; fi
exec "$REAL_STAT" "\$@"
EOF
chmod +x "$MOCK_STATFAIL/mountpoint" "$MOCK_STATFAIL/fstrim" "$MOCK_STATFAIL/stat"
assert_fails_with "omarchy-cloud-seal fails closed if stat -f fails during zero-fill fallback" \
  'cannot determine filesystem type' \
  env PATH="$MOCK_STATFAIL:$PATH" "$CLOUD_CFG/bin/omarchy-cloud-seal" --root "$SEAL_STATFAIL_MP"

SEAL_BOOTLINK="$WORK_DIR/seal-bootlink" MOCK_BOOTLINK="$WORK_DIR/mock-bootlink"
mkdir -p "$SEAL_BOOTLINK"/{etc,var/lib/omarchy/image} "$MOCK_BOOTLINK"
printf 'root:x:0:0:root:/root:/bin/bash\n' >"$SEAL_BOOTLINK/etc/passwd"
printf 'abcd\n' >"$SEAL_BOOTLINK/etc/machine-id"
ln -sfn "/boot" "$SEAL_BOOTLINK/boot"
cat >"$MOCK_BOOTLINK/mountpoint" <<EOF
#!/bin/bash
[[ "\$*" == *"$SEAL_BOOTLINK" ]] && exit 0
exit 1
EOF
cat >"$MOCK_BOOTLINK/fstrim" <<'EOF'
#!/bin/bash
exit 0
EOF
chmod +x "$MOCK_BOOTLINK/mountpoint" "$MOCK_BOOTLINK/fstrim"
assert_fails_with "omarchy-cloud-seal refuses symlinked /boot under mounted --root" \
  'refusing to touch path escaping .*/boot' \
  env PATH="$MOCK_BOOTLINK:$PATH" "$CLOUD_CFG/bin/omarchy-cloud-seal" --root "$SEAL_BOOTLINK"

# Verify unreadable credential directories (direct, leaf like .gnupg, or symlinked .ssh)
# fail closed BEFORE removing .ssh/authorized_keys.
if (( uid_now != 0 )); then
  SEAL_NOPERM="$WORK_DIR/seal-noperm"
  mkdir -p "$SEAL_NOPERM"/{etc/sudoers.d,home/locked/.ssh,home/locked/.aws}
  printf 'locked:x:1003:1003::/home/locked:/bin/bash\n' >"$SEAL_NOPERM/etc/passwd"
  printf 'locked ALL=(ALL) NOPASSWD:ALL\n' >"$SEAL_NOPERM/etc/sudoers.d/90-cloud-init-users"
  printf 'ssh-ed25519 AAAA test\n' >"$SEAL_NOPERM/home/locked/.ssh/authorized_keys"
  printf 'secret\n' >"$SEAL_NOPERM/home/locked/.aws/credentials"
  chmod 0000 "$SEAL_NOPERM/home/locked/.aws"
  assert_fails_with "omarchy-cloud-seal fails closed on unreadable credential directory" \
    'cannot inspect credential directory .*\.aws' \
    "$CLOUD_CFG/bin/omarchy-cloud-seal" --root "$SEAL_NOPERM" --keep-users
  if [[ -f "$SEAL_NOPERM/home/locked/.ssh/authorized_keys" && -f "$SEAL_NOPERM/etc/sudoers.d/90-cloud-init-users" ]]; then
    pass "omarchy-cloud-seal preserves authorized_keys and cloud-init sudoers when .aws pre-check fails"
  else
    fail "omarchy-cloud-seal deleted authorized_keys or sudoers despite .aws inspection error"
  fi
  chmod 0700 "$SEAL_NOPERM/home/locked/.aws"

  SEAL_NOGPG="$WORK_DIR/seal-nogpg"
  mkdir -p "$SEAL_NOGPG"/{etc,home/locked/.ssh,home/locked/.gnupg}
  printf 'locked:x:1003:1003::/home/locked:/bin/bash\n' >"$SEAL_NOGPG/etc/passwd"
  printf 'ssh-ed25519 AAAA test\n' >"$SEAL_NOGPG/home/locked/.ssh/authorized_keys"
  printf 'gpg-secret\n' >"$SEAL_NOGPG/home/locked/.gnupg/secring.gpg"
  chmod 0000 "$SEAL_NOGPG/home/locked/.gnupg"
  assert_fails_with "omarchy-cloud-seal fails closed on unreadable .gnupg before cleanup" \
    'cannot inspect credential directory .*\.gnupg' \
    "$CLOUD_CFG/bin/omarchy-cloud-seal" --root "$SEAL_NOGPG" --keep-users
  if [[ -f "$SEAL_NOGPG/home/locked/.ssh/authorized_keys" ]]; then
    pass "omarchy-cloud-seal preserves authorized_keys when .gnupg pre-check fails"
  else
    fail "omarchy-cloud-seal deleted authorized_keys despite unreadable .gnupg"
  fi
  chmod 0700 "$SEAL_NOGPG/home/locked/.gnupg"

  SEAL_LINKSSH="$WORK_DIR/seal-linkssh"
  mkdir -p "$SEAL_LINKSSH"/{etc,home/locked/real-ssh}
  printf 'locked:x:1003:1003::/home/locked:/bin/bash\n' >"$SEAL_LINKSSH/etc/passwd"
  printf 'private-key\n' >"$SEAL_LINKSSH/home/locked/real-ssh/id_ed25519"
  ln -sfn "real-ssh" "$SEAL_LINKSSH/home/locked/.ssh"
  chmod 0000 "$SEAL_LINKSSH/home/locked/real-ssh"
  assert_fails_with "omarchy-cloud-seal fails closed on unreadable symlinked .ssh directory" \
    'cannot inspect credential directory .*\.ssh' \
    "$CLOUD_CFG/bin/omarchy-cloud-seal" --root "$SEAL_LINKSSH" --keep-users
  chmod 0700 "$SEAL_LINKSSH/home/locked/real-ssh"
else
  skip "unreadable credential directory tests skipped when running as root"
fi

# 3d. omarchy-cloud-network-fallback (primary NIC scoping, concurrent hotplug, cloud-init yield)
NET_ROOT="$WORK_DIR/net-root" SYS_NET="$WORK_DIR/sys-net"
mkdir -p "$NET_ROOT/etc/systemd/network" "$NET_ROOT/run/systemd/network" "$SYS_NET/ens5/device" "$SYS_NET/ens6/device"
printf '1\n' >"$SYS_NET/ens5/type"; printf '2\n' >"$SYS_NET/ens5/ifindex"
printf '1\n' >"$SYS_NET/ens6/type"; printf '3\n' >"$SYS_NET/ens6/ifindex"
OMARCHY_CLOUD_ROOT="$NET_ROOT" OMARCHY_CLOUD_SYS_NET="$SYS_NET" "$CLOUD_CFG/bin/omarchy-cloud-network-fallback" --hotplug-interface ens6 &
hp1=$!
OMARCHY_CLOUD_ROOT="$NET_ROOT" OMARCHY_CLOUD_SYS_NET="$SYS_NET" "$CLOUD_CFG/bin/omarchy-cloud-network-fallback" --hotplug-interface ens5 &
hp2=$!
wait "$hp1" && wait "$hp2"
if grep -qx 'Name=ens5' "$NET_ROOT/run/systemd/network/20-cloud-dhcp.network" && ! grep -q 'ens6' "$NET_ROOT/run/systemd/network/20-cloud-dhcp.network"; then
  pass "omarchy-cloud-network-fallback scopes DHCP fallback to primary NIC (ens5) under concurrent hotplug"
else
  fail "omarchy-cloud-network-fallback failed primary NIC scoping"
fi
printf '[Match]\nName=ens5\n' >"$NET_ROOT/etc/systemd/network/10-cloud-init-ens5.network"
OMARCHY_CLOUD_ROOT="$NET_ROOT" OMARCHY_CLOUD_SYS_NET="$SYS_NET" "$CLOUD_CFG/bin/omarchy-cloud-network-fallback"
if [[ ! -e "$NET_ROOT/run/systemd/network/20-cloud-dhcp.network" ]]; then
  pass "omarchy-cloud-network-fallback yields to 10-cloud-init-*.network"
else
  fail "fallback remained"
fi

# 3e. omarchy-cloud-boot-guard (NoExtract + Virtual-1 monitors.lua preservation)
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

echo "=== 4. Make, export, publisher & boot --dry-run tests ==="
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
assert_fails_with "omarchy-cloud-make rejects unlisted archives in --package-dir" \
  'unlisted package archive .*rogue-1-aarch64\.pkg\.tar\.zst' \
  "$MAKE_BIN" --dry-run --arch aarch64 --package-dir "$BAD_PKG_DIR"

# 4b. omarchy-cloud-export real gcp + raw.zst + GPT relocation + checksum rejection
EXPORT_BIN="$REPO_ROOT/bin/omarchy-cloud-export"
OUT_DIR="$WORK_DIR/exports"
"$EXPORT_BIN" --formats gcp,raw.zst --compression-level 08 --output-dir "$OUT_DIR" "$RAW_X86" >/dev/null
GCP_TAR="$OUT_DIR/omarchy-cloud-2026.12.16-x86_64-gcp.tar.gz"
ZST_IMG="$OUT_DIR/omarchy-cloud-2026.12.16-x86_64.raw.zst"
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

# 4c. omarchy-cloud-publish-aws (--dry-run, flag guards, mocked S3/import/cleanup)
AWS_BIN="$REPO_ROOT/bin/omarchy-cloud-publish-aws"
aws_dry=$("$AWS_BIN" --dry-run --region us-east-2 --s3-bucket test-bucket --copy-regions eu-north-1 --public "$RAW_X86")
if grep -q "boot=uefi, ena=true, imds=v2.0" <<<"$aws_dry"; then pass "omarchy-cloud-publish-aws --dry-run"; else fail "aws dry-run"; fi
assert_fails_with "omarchy-cloud-publish-aws rejects --public --encrypted" \
  '--public cannot be combined with --encrypted' \
  "$AWS_BIN" --dry-run --region us-east-2 --s3-bucket test-bucket --public --encrypted "$RAW_X86"
assert_fails_with "omarchy-cloud-publish-aws rejects --kms-key-arn with --copy-regions" \
  '--kms-key-arn cannot be combined with --copy-regions' \
  "$AWS_BIN" --dry-run --region us-east-2 --s3-bucket test-bucket --encrypted --kms-key-arn arn:aws:kms:us-east-2:123456789012:key/test --copy-regions eu-north-1 "$RAW_X86"

MOCK_AWS="$WORK_DIR/mock-aws" MOCK_AWS_LOG="$WORK_DIR/mock-aws.log"
mkdir -p "$MOCK_AWS"
cat >"$MOCK_AWS/aws" <<'MOCK'
#!/bin/bash
echo "CALL: $*" >>"$MOCK_AWS_LOG"
case "$*" in
*"ec2 describe-images"*"--owners self"*) [[ ${MOCK_MODE:-ok} == dup ]] && echo "ami-existing" || echo "" ;;
*"s3 cp"*) [[ ${MOCK_MODE:-ok} == s3fail ]] && exit 1 || exit 0 ;;
*"s3api head-object"*)
  if [[ ${MOCK_MODE:-ok} == versioned ]]; then echo "ver-987654"
  elif [[ ${MOCK_MODE:-ok} == headretry ]]; then
    if [[ ! -f "$MOCK_AWS_LOG.headseen" ]]; then touch "$MOCK_AWS_LOG.headseen"; exit 1; fi
    echo "ver-retry-777"
  elif [[ ${MOCK_MODE:-ok} == headfail ]]; then exit 1
  else echo "None"; fi ;;
*"ec2 import-snapshot"*) echo "import-snap-123" ;;
*"ec2 copy-image"*) [[ ${MOCK_MODE:-ok} == copyfail ]] && exit 1 || echo "ami-copy-456" ;;
*"ec2 describe-import-snapshot-tasks"*)
  if [[ ${MOCK_MODE:-ok} == pollfail ]]; then echo "Throttling" >&2; exit 1
  elif [[ ${MOCK_MODE:-ok} == pollweird ]]; then echo "None"
  else echo "completed 100 snap-123"; fi ;;
*"ec2 register-image"*) [[ ${MOCK_MODE:-ok} == regfail ]] && exit 1 || echo "ami-123" ;;
*"ec2 describe-images"*)
  if [[ ${MOCK_MODE:-ok} == waitfail ]]; then echo "failed"
  elif [[ ${MOCK_MODE:-ok} == transient && ! -f "$MOCK_AWS_LOG.seen" ]]; then
    touch "$MOCK_AWS_LOG.seen"; echo "InvalidAMIID.NotFound" >&2; exit 1
  else
    echo "available"
  fi ;;
*) exit 0 ;;
esac
MOCK
chmod +x "$MOCK_AWS/aws"

: >"$MOCK_AWS_LOG"
assert_fails_with "omarchy-cloud-publish-aws rejects duplicate AMI before upload" \
  "already exists in us-east-2 \\(ami-existing\\)" \
  env PATH="$MOCK_AWS:$PATH" MOCK_AWS_LOG="$MOCK_AWS_LOG" MOCK_MODE=dup "$AWS_BIN" --region us-east-2 --s3-bucket test-bucket "$RAW_X86"
if ! grep -q "s3 cp" "$MOCK_AWS_LOG"; then
  pass "omarchy-cloud-publish-aws skips S3 upload on duplicate AMI"
else
  fail "dup AMI uploaded to S3"
fi

: >"$MOCK_AWS_LOG"
if ! PATH="$MOCK_AWS:$PATH" MOCK_AWS_LOG="$MOCK_AWS_LOG" MOCK_MODE=regfail "$AWS_BIN" --region us-east-2 --s3-bucket test-bucket "$RAW_X86" >/dev/null 2>&1 &&
   grep -q "s3 rm" "$MOCK_AWS_LOG" && grep -q "delete-snapshot --snapshot-id snap-123" "$MOCK_AWS_LOG"; then
  pass "omarchy-cloud-publish-aws cleans up S3 object & orphaned snapshot on register-image failure"
else
  fail "aws cleanup failed"
fi

: >"$MOCK_AWS_LOG"
rm -f "$MOCK_AWS_LOG.seen"
if PATH="$MOCK_AWS:$PATH" MOCK_AWS_LOG="$MOCK_AWS_LOG" MOCK_MODE=transient OMARCHY_AWS_POLL_INTERVAL=0 \
     "$AWS_BIN" --region us-east-2 --s3-bucket test-bucket --public "$RAW_X86" >/dev/null &&
   grep -q "modify-image-attribute --image-id ami-123" "$MOCK_AWS_LOG" && grep -q "s3 rm" "$MOCK_AWS_LOG"; then
  pass "omarchy-cloud-publish-aws tolerates transient describe-images error, promotes --public, and cleans S3 staging"
else
  fail "aws transient happy path"
fi

: >"$MOCK_AWS_LOG"
assert_fails_with "omarchy-cloud-publish-aws aborts after repeated import-snapshot poll errors" \
  'repeated errors polling import-snapshot task import-snap-123' \
  env PATH="$MOCK_AWS:$PATH" MOCK_AWS_LOG="$MOCK_AWS_LOG" MOCK_MODE=pollfail OMARCHY_AWS_POLL_INTERVAL=0 \
  "$AWS_BIN" --region us-east-2 --s3-bucket test-bucket "$RAW_X86"
if grep -q "cancel-import-task --import-task-id import-snap-123" "$MOCK_AWS_LOG"; then
  pass "omarchy-cloud-publish-aws cancels import task after repeated poll errors"
else
  fail "aws persistent poll failure did not cancel task"
fi

: >"$MOCK_AWS_LOG"
assert_fails_with "omarchy-cloud-publish-aws aborts after repeated unexpected import-snapshot statuses" \
  "unexpected import-snapshot status 'None' for import-snap-123" \
  env PATH="$MOCK_AWS:$PATH" MOCK_AWS_LOG="$MOCK_AWS_LOG" MOCK_MODE=pollweird OMARCHY_AWS_POLL_INTERVAL=0 \
  "$AWS_BIN" --region us-east-2 --s3-bucket test-bucket "$RAW_X86"
if grep -q "cancel-import-task --import-task-id import-snap-123" "$MOCK_AWS_LOG"; then
  pass "omarchy-cloud-publish-aws cancels import task after repeated unexpected statuses"
else
  fail "aws unexpected status poll did not cancel task"
fi

: >"$MOCK_AWS_LOG"
if PATH="$MOCK_AWS:$PATH" MOCK_AWS_LOG="$MOCK_AWS_LOG" MOCK_MODE=versioned OMARCHY_AWS_POLL_INTERVAL=0 \
     "$AWS_BIN" --region us-east-2 --s3-bucket test-bucket "$RAW_X86" >/dev/null &&
   grep -q "s3api delete-object --bucket test-bucket --key .* --version-id ver-987654" "$MOCK_AWS_LOG"; then
  pass "omarchy-cloud-publish-aws deletes exact object version in versioned S3 buckets"
else
  fail "aws versioned S3 cleanup failed"
fi

: >"$MOCK_AWS_LOG"
rm -f "$MOCK_AWS_LOG.headseen"
if PATH="$MOCK_AWS:$PATH" MOCK_AWS_LOG="$MOCK_AWS_LOG" MOCK_MODE=headretry OMARCHY_AWS_POLL_INTERVAL=0 \
     "$AWS_BIN" --region us-east-2 --s3-bucket test-bucket "$RAW_X86" >/dev/null 2>&1 &&
   grep -q "s3api delete-object --bucket test-bucket --key .* --version-id ver-retry-777" "$MOCK_AWS_LOG"; then
  pass "omarchy-cloud-publish-aws retries S3 VersionId lookup during cleanup and deletes exact recovered version"
else
  fail "aws head-object retry during cleanup failed"
fi

: >"$MOCK_AWS_LOG"
headfail_out=$(PATH="$MOCK_AWS:$PATH" MOCK_AWS_LOG="$MOCK_AWS_LOG" MOCK_MODE=headfail OMARCHY_AWS_POLL_INTERVAL=0 \
  "$AWS_BIN" --region us-east-2 --s3-bucket test-bucket "$RAW_X86" 2>&1) && headfail_rc=0 || headfail_rc=$?
if (( headfail_rc != 0 )) && grep -q "could not query S3 VersionId" <<<"$headfail_out" &&
   ! grep -q "Partial publish failed" <<<"$headfail_out" &&
   (( $(grep -c "s3api head-object" "$MOCK_AWS_LOG") == 2 )); then
  pass "omarchy-cloud-publish-aws retries S3 VersionId lookup once and fails loudly on persistent lookup failure"
else
  fail "aws head-object failure check (rc=$headfail_rc)"
fi

: >"$MOCK_AWS_LOG"
waitfail_out=$(PATH="$MOCK_AWS:$PATH" MOCK_AWS_LOG="$MOCK_AWS_LOG" MOCK_MODE=waitfail OMARCHY_AWS_POLL_INTERVAL=0 \
  "$AWS_BIN" --region us-east-2 --s3-bucket test-bucket "$RAW_X86" 2>&1) && waitfail_rc=0 || waitfail_rc=$?
if (( waitfail_rc != 0 )) && grep -q "us-east-2: ami-123" <<<"$waitfail_out"; then
  pass "omarchy-cloud-publish-aws records primary AMI before availability wait and reports it on wait failure"
else
  fail "aws primary AMI wait failure report (rc=$waitfail_rc)"
fi

: >"$MOCK_AWS_LOG"
copyfail_out=$(PATH="$MOCK_AWS:$PATH" MOCK_AWS_LOG="$MOCK_AWS_LOG" MOCK_MODE=copyfail OMARCHY_AWS_POLL_INTERVAL=0 \
  "$AWS_BIN" --region us-east-2 --s3-bucket test-bucket --copy-regions eu-north-1 "$RAW_X86" 2>&1) && copyfail_rc=0 || copyfail_rc=$?
if (( copyfail_rc != 0 )) && grep -q "us-east-2: ami-123" <<<"$copyfail_out"; then
  pass "omarchy-cloud-publish-aws reports already-created AMIs on partial multi-region copy failure"
else
  fail "aws partial copy failure report (rc=$copyfail_rc)"
fi

# 4d. omarchy-cloud-publish-gcp (--dry-run, duplicate check & mocked created-message generation cleanup)
GCP_BIN="$REPO_ROOT/bin/omarchy-cloud-publish-gcp"
gcp_dry=$("$GCP_BIN" --dry-run --bucket test-bucket --public --delete-gcs-object "$GCP_TAR")
if grep -q "UEFI_COMPATIBLE,GVNIC,VIRTIO_SCSI_MULTIQUEUE" <<<"$gcp_dry" && grep -q -- "--family=omarchy-cloud-x86-64" <<<"$gcp_dry"; then
  pass "omarchy-cloud-publish-gcp --dry-run (stable family)"
else
  fail "gcp dry-run (stable)"
fi
gcp_edge_dry=$("$GCP_BIN" --dry-run --bucket test-bucket --channel edge "$GCP_TAR")
if grep -q -- "--family=omarchy-cloud-edge-x86-64" <<<"$gcp_edge_dry"; then
  pass "omarchy-cloud-publish-gcp separates non-stable channels into channel-scoped image families"
else
  fail "gcp dry-run channel-scoped family ($gcp_edge_dry)"
fi
GCP_BARE_DIR="$WORK_DIR/gcp-bare"
mkdir -p "$GCP_BARE_DIR"
cp "$GCP_TAR" "$GCP_TAR.sha256" "$GCP_BARE_DIR/"
assert_fails_with "omarchy-cloud-publish-gcp refuses ambiguous bare tarball without .buildinfo, --channel, or --family" \
  'could not determine release channel' \
  "$GCP_BIN" --dry-run --bucket test-bucket "$GCP_BARE_DIR/$(basename "$GCP_TAR")"
MOCK_GCP="$WORK_DIR/mock-gcp" MOCK_GCP_LOG="$WORK_DIR/mock-gcp.log"
mkdir -p "$MOCK_GCP"
cat >"$MOCK_GCP/gcloud" <<'MOCK'
#!/bin/bash
echo "CALL: $*" >>"$MOCK_GCP_LOG"
case "$*" in
*"compute images describe"*) [[ ${MOCK_GCP_MODE:-ok} == dup ]] && exit 0 || exit 1 ;;
*"storage cp"*)
  dst="${*: -1}"
  echo "Created: ${dst}#1734321000123"
  exit 0 ;;
*"compute images create"*) exit 1 ;;
*) exit 0 ;;
esac
MOCK
chmod +x "$MOCK_GCP/gcloud"
: >"$MOCK_GCP_LOG"
assert_fails_with "omarchy-cloud-publish-gcp rejects duplicate image before uploading" \
  "GCP image '.*' already exists" \
  env PATH="$MOCK_GCP:$PATH" MOCK_GCP_LOG="$MOCK_GCP_LOG" MOCK_GCP_MODE=dup "$GCP_BIN" --bucket test-bucket "$GCP_TAR"
if ! grep -q "storage cp" "$MOCK_GCP_LOG"; then
  pass "omarchy-cloud-publish-gcp skips GCS upload on duplicate image"
else
  fail "gcp duplicate uploaded to GCS"
fi
: >"$MOCK_GCP_LOG"
if ! PATH="$MOCK_GCP:$PATH" MOCK_GCP_LOG="$MOCK_GCP_LOG" "$GCP_BIN" --bucket test-bucket --delete-gcs-object "$GCP_TAR" >/dev/null 2>&1 &&
   grep -q -- "--if-generation-match=0 --print-created-message" "$MOCK_GCP_LOG" &&
   grep -q "storage rm .*#1734321000123" "$MOCK_GCP_LOG" &&
   ! grep -q "storage objects describe" "$MOCK_GCP_LOG"; then
  pass "omarchy-cloud-publish-gcp captures created generation directly from cp and deletes exact generation on failure"
else
  fail "gcp cleanup"
fi

# 4e. test-cloud-boot.sh --dry-run (VGA selection & numeric validation)
BOOT_BIN="$REPO_ROOT/test/cloud/test-cloud-boot.sh"
boot_x86=$("$BOOT_BIN" --dry-run --storage nvme --vga virtio "$RAW_X86")
boot_arm=$("$BOOT_BIN" --dry-run --storage scsi --vga none --memory 04096 "$RAW_ARM")
if grep -q "qemu-system-x86_64" <<<"$boot_x86" && grep -q -- "-device virtio-vga" <<<"$boot_x86" &&
   grep -q "qemu-system-aarch64" <<<"$boot_arm" && grep -q -- "-vga none" <<<"$boot_arm"; then
  pass "test-cloud-boot.sh --dry-run (x86_64 nvme+virtio, aarch64 scsi+-vga none, octal-safe)"
else
  fail "test-cloud-boot.sh --dry-run"
fi
assert_fails_with "test-cloud-boot.sh rejects out-of-range --cpus 0" \
  'numeric option out of valid range' \
  "$BOOT_BIN" --dry-run --cpus 0 "$RAW_X86"

echo "=== Summary: $PASS_COUNT passed, $FAIL_COUNT failed, $SKIP_COUNT skipped ==="
(( FAIL_COUNT == 0 ))
