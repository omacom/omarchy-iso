#!/bin/bash
#
# qcom_oem_firmware_packages finds the Snapdragon OEM firmware packages in a
# repository database by the qcom-firmware-<folder> name each provides.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

source "$ROOT/builder/qcom-oem-firmware.sh"

# desc <dir> <name> [provides...]: one package entry the way repo-add writes it
desc() {
  local dir=$1 name=$2
  shift 2
  mkdir -p "$fixture/db/$dir"
  {
    printf '%%FILENAME%%\n%s-1-1-aarch64.pkg.tar.zst\n\n' "$name"
    printf '%%NAME%%\n%s\n\n' "$name"
    printf '%%VERSION%%\n1-1\n\n'
    if (($#)); then
      printf '%%PROVIDES%%\n'
      printf '%s\n' "$@"
      printf '\n'
    fi
    printf '%%ARCH%%\naarch64\n\n'
  } >"$fixture/db/$dir/desc"
}

desc acer-aspire-14-ai-firmware-20261102-2 acer-aspire-14-ai-firmware qcom-firmware-x1p42100-acer-a14-11m
desc asus-zenbook-a14-firmware-20261102-3 asus-zenbook-a14-firmware \
  qcom-firmware-x1e80100-asustek-zenbook-a14 qcom-firmware-x1p42100-asustek-zenbook-a14
desc linux-omarchy-7.3-19 linux-omarchy linux=7.3 WIREGUARD-MODULE
desc omarchy-settings-3.2-1 omarchy-settings

mkdir -p "$fixture/db/anduril-bluechip-support-1-11"
cat >"$fixture/db/anduril-bluechip-support-1-11/desc" <<'EOF'
%FILENAME%
anduril-bluechip-support-1-11-aarch64.pkg.tar.zst

%NAME%
anduril-bluechip-support

%VERSION%
1-11

%GROUPS%
omarchy-platform-qualcomm

%ARCH%
aarch64

EOF
mkdir -p "$fixture/db/other-platform-1-1"
cat >"$fixture/db/other-platform-1-1/desc" <<'EOF'
%FILENAME%
other-platform-1-1-aarch64.pkg.tar.zst

%NAME%
other-platform

%VERSION%
1-1

%GROUPS%
omarchy-platform-nvidia

%ARCH%
aarch64

EOF
(cd "$fixture/db" && bsdtar -czf "$fixture/omarchy.db" -- *)

mkdir -p "$fixture/other/hello-1-1"
printf '%%NAME%%\nhello\n\n%%PROVIDES%%\nqcom-firmware-in-another-repo\n\n' >"$fixture/other/hello-1-1/desc"
mkdir -p "$fixture/other/microsoft-surface-laptop-8-support-1-7"
cat >"$fixture/other/microsoft-surface-laptop-8-support-1-7/desc" <<'EOF'
%FILENAME%
microsoft-surface-laptop-8-support-1-7-aarch64.pkg.tar.zst

%NAME%
microsoft-surface-laptop-8-support

%VERSION%
1-7

%GROUPS%
omarchy-platform-qualcomm

%ARCH%
aarch64

EOF
(cd "$fixture/other" && bsdtar -czf "$fixture/other.db" -- *)

got=$(qcom_oem_firmware_packages "$fixture/omarchy.db")
expected=$'acer-aspire-14-ai-firmware\nasus-zenbook-a14-firmware'
[[ $got == "$expected" ]] || fail "expected the two firmware packages, once each, got: $got"

got=$(qcom_oem_firmware_packages "$fixture/omarchy.db" "$fixture/other.db")
[[ $got == *hello* ]] || fail "reads every database it is given"

[[ -z $(qcom_oem_firmware_packages) ]] || fail "no databases, no packages"

got=$(qcom_platform_package_files "$fixture/omarchy.db")
expected='anduril-bluechip-support-1-11-aarch64.pkg.tar.zst'
[[ $got == "$expected" ]] || fail "expected only omarchy-platform-qualcomm package file, got: $got"

got=$(qcom_platform_package_files "$fixture/omarchy.db" "$fixture/other.db")
expected=$'anduril-bluechip-support-1-11-aarch64.pkg.tar.zst\nmicrosoft-surface-laptop-8-support-1-7-aarch64.pkg.tar.zst'
[[ $got == "$expected" ]] || fail "expected omarchy-platform-qualcomm files across databases, got: $got"

[[ -z $(qcom_platform_package_files) ]] || fail "no databases, no platform package files"

# Corrupt or missing repository databases must fail the lookup rather than
# returning partial or empty results.
head -c 20 "$fixture/omarchy.db" >"$fixture/truncated.db"

if qcom_oem_firmware_packages "$fixture/truncated.db" "$fixture/omarchy.db" >"$fixture/out" 2>"$fixture/err"; then
  fail "qcom_oem_firmware_packages succeeded on a truncated database"
fi
grep -q 'bsdtar:' "$fixture/err" || fail "missing bsdtar diagnostic on truncated oem db: $(<"$fixture/err")"

if qcom_oem_firmware_packages "$fixture/missing.db" >"$fixture/out" 2>"$fixture/err"; then
  fail "qcom_oem_firmware_packages succeeded on a missing database"
fi
grep -q 'bsdtar:' "$fixture/err" || fail "missing bsdtar diagnostic on missing oem db: $(<"$fixture/err")"

if qcom_platform_package_files "$fixture/truncated.db" "$fixture/omarchy.db" >"$fixture/out" 2>"$fixture/err"; then
  fail "qcom_platform_package_files succeeded on a truncated database"
fi
grep -q 'bsdtar:' "$fixture/err" || fail "missing bsdtar diagnostic on truncated platform db: $(<"$fixture/err")"

if qcom_platform_package_files "$fixture/missing.db" >"$fixture/out" 2>"$fixture/err"; then
  fail "qcom_platform_package_files succeeded on a missing database"
fi
grep -q 'bsdtar:' "$fixture/err" || fail "missing bsdtar diagnostic on missing platform db: $(<"$fixture/err")"

# Intersecting platform packages with offline-mirror.shipped keeps only shipped
# omarchy-platform-qualcomm packages and fails closed on db or list errors.
mkdir -p "$fixture/combined" "$fixture/no-platform/linux-omarchy-7.3-19"
cp -R "$fixture/db"/* "$fixture/other"/* "$fixture/combined/"
(cd "$fixture/combined" && bsdtar -czf "$fixture/combined.db" -- *)
cp "$fixture/db/linux-omarchy-7.3-19/desc" "$fixture/no-platform/linux-omarchy-7.3-19/desc"
(cd "$fixture/no-platform" && bsdtar -czf "$fixture/no-platform.db" -- *)

cat >"$fixture/shipped.list" <<'EOF'
other-platform-1-1-aarch64.pkg.tar.zst
anduril-bluechip-support-1-11-aarch64.pkg.tar.zst
linux-omarchy-7.3-19-aarch64.pkg.tar.zst
EOF
: >"$fixture/empty.list"

got=$(qcom_shipped_platform_package_files "$fixture/combined.db" "$fixture/shipped.list" "$fixture/mirror")
expected="$fixture/mirror/anduril-bluechip-support-1-11-aarch64.pkg.tar.zst"
[[ $got == "$expected" ]] || fail "expected only shipped omarchy-platform-qualcomm package, got: $got"

got=$(qcom_shipped_platform_package_files "$fixture/combined.db" "$fixture/empty.list" "$fixture/mirror")
[[ -z $got ]] || fail "expected no matches for empty shipped list, got: $got"

got=$(qcom_shipped_platform_package_files "$fixture/no-platform.db" "$fixture/shipped.list" "$fixture/mirror")
[[ -z $got ]] || fail "expected no matches when db has no qualcomm platform packages, got: $got"

if qcom_shipped_platform_package_files "$fixture/truncated.db" "$fixture/shipped.list" "$fixture/mirror" >"$fixture/out" 2>"$fixture/err"; then
  fail "qcom_shipped_platform_package_files succeeded on a truncated database"
fi
grep -q 'bsdtar:' "$fixture/err" || fail "missing bsdtar diagnostic from qcom_shipped_platform_package_files: $(<"$fixture/err")"

if qcom_shipped_platform_package_files "$fixture/combined.db" "$fixture/missing.list" "$fixture/mirror" >"$fixture/out" 2>"$fixture/err"; then
  fail "qcom_shipped_platform_package_files succeeded on a missing shipped list"
fi
grep -q 'cannot read shipped package list' "$fixture/err" || fail "missing shipped list diagnostic: $(<"$fixture/err")"

# stage_snapdragon_firmware in builder/build-iso.sh must propagate database read
# failures under build-iso.sh's own `set -e` (without pipefail) instead of
# hiding them inside process substitutions.
stage_fn=$(sed -n '/^stage_snapdragon_firmware() {$/,/^}$/p' "$ROOT/builder/build-iso.sh")
[[ -n $stage_fn ]] || fail "could not extract stage_snapdragon_firmware from builder/build-iso.sh"

run_stage_snapdragon() {
  local db_src=$1 shipped_src=$2 out_file=$3 err_file=$4
  local mirror=$fixture/stage-mirror
  rm -rf "$mirror" "$out_file" "$err_file"
  mkdir -p "$mirror" "$fixture/root-image" "$fixture/provided-root"
  cp "$db_src" "$mirror/offline.db.tar.gz"
  (
    set +euo pipefail
    set -e
    # shellcheck disable=SC2034
    OMARCHY_SNAPDRAGON=1
    # shellcheck disable=SC2034
    OMARCHY_KERNEL=linux-omarchy
    # shellcheck disable=SC2034
    online_pacman_conf=/dev/null
    # shellcheck disable=SC2034
    offline_mirror_dir=$mirror
    # shellcheck disable=SC2034
    root_image_dir=$fixture/root-image
    # shellcheck disable=SC2034
    shipped_list=$shipped_src
    # shellcheck disable=SC2034
    qcom_oem_firmware=(acer-aspire-14-ai-firmware)
    pacman() {
      printf '%s\n' \
        'linux-omarchy linux-omarchy-7.3-19-aarch64.pkg.tar.zst' \
        'acer-aspire-14-ai-firmware acer-aspire-14-ai-firmware-1-1-aarch64.pkg.tar.zst'
    }
    bash() {
      [[ ${1:-} == /builder/qualcomm/stage-medium-firmware.sh ]] || command bash "$@"
    }
    stage_live_qcom_provided_lists() {
      shift
      printf '%s\n' "$@" >"$out_file"
    }
    eval "$stage_fn"
    stage_snapdragon_firmware "$fixture/provided-root"
  ) 2>"$err_file"
}

run_stage_snapdragon "$fixture/combined.db" "$fixture/shipped.list" "$fixture/staged.out" "$fixture/staged.err" ||
  fail "stage_snapdragon_firmware failed on valid database: $(<"$fixture/staged.err")"
expected=$fixture/stage-mirror/acer-aspire-14-ai-firmware-1-1-aarch64.pkg.tar.zst$'\n'$fixture/stage-mirror/anduril-bluechip-support-1-11-aarch64.pkg.tar.zst
[[ $(<"$fixture/staged.out") == "$expected" ]] ||
  fail "stage_snapdragon_firmware passed unexpected packages: $(<"$fixture/staged.out")"

run_stage_snapdragon "$fixture/no-platform.db" "$fixture/shipped.list" "$fixture/staged-oem.out" "$fixture/staged-oem.err" ||
  fail "stage_snapdragon_firmware failed when no qualcomm platform packages exist: $(<"$fixture/staged-oem.err")"
expected=$fixture/stage-mirror/acer-aspire-14-ai-firmware-1-1-aarch64.pkg.tar.zst
[[ $(<"$fixture/staged-oem.out") == "$expected" ]] ||
  fail "stage_snapdragon_firmware passed unexpected OEM-only packages: $(<"$fixture/staged-oem.out")"

if run_stage_snapdragon "$fixture/truncated.db" "$fixture/shipped.list" "$fixture/staged-bad.out" "$fixture/staged-bad.err"; then
  fail "stage_snapdragon_firmware succeeded on a truncated offline.db.tar.gz"
fi
grep -q 'bsdtar:' "$fixture/staged-bad.err" ||
  fail "stage_snapdragon_firmware did not surface bsdtar error: $(<"$fixture/staged-bad.err")"
[[ ! -e $fixture/staged-bad.out ]] ||
  fail "stage_snapdragon_firmware called stage_live_qcom_provided_lists after a db read failure"

! grep -Eq '<\(qcom_(oem_firmware_packages|platform_package_files)\b' "$ROOT/builder/build-iso.sh" ||
  fail "builder/build-iso.sh still wraps qcom db helpers in process substitutions"

echo "ok - qcom_oem_firmware_packages, qcom_platform_package_files, and qcom_shipped_platform_package_files"
