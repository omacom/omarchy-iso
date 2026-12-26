#!/bin/bash

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/repo/bin" "$work/repo/configs" "$work/repo/release" "$work/stubs" "$work/home"
cp "$ROOT/bin/omarchy-iso-make" "$work/repo/bin/"
cp "$ROOT/configs/profiledef.sh" "$work/repo/configs/"

cat >"$work/stubs/git" <<'STUB'
#!/bin/bash
if [[ $1 == "submodule" ]]; then
  printf '%s\n' "$*" >>"$TEST_GIT_LOG"
fi
STUB

cat >"$work/stubs/sudo" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$TEST_SUDO_LOG"
exec "$@"
STUB

cat >"$work/stubs/podman" <<'STUB'
#!/bin/bash
if [[ $1 == --version ]]; then echo "${TEST_CLIENT:-Docker} version"; exit 0; fi
if [[ $1 == version ]]; then exit "${TEST_SOCKET_STATUS:-0}"; fi
echo "${0##*/}" >>"$TEST_ENGINE_LOG"
if [[ $1 == "run" ]]; then
  printf '%s\n' "$@" >>"$TEST_RUN_LOG"
  if [[ ${TEST_RUN_FAIL:-0} == 1 ]]; then
    exit 23
  fi
  printf 'fake iso\n' >"$TEST_RELEASE/omarchy-test-x86_64.iso"
fi
STUB

chmod +x "$work/stubs"/*
# Don't discover engines installed on the test host.
for tool in sed find realpath id mkdir ls head mv rm; do
  ln -s "$(command -v "$tool")" "$work/stubs/$tool"
done
export TEST_ENGINE_LOG="$work/engine.log"
export TEST_RUN_LOG="$work/run.log" TEST_SUDO_LOG="$work/sudo.log"
export TEST_GIT_LOG="$work/git.log" TEST_RELEASE="$work/repo/release"
image="docker.io/archlinux/archlinux@sha256:a1cd6a460b8c8d2c9e9482d7853b7acab4888f448a7914fdc676ce037ff0a5dc"

fail() {
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}

run_builder() {
  : >"$TEST_RUN_LOG"
  : >"$TEST_SUDO_LOG"
  : >"$TEST_ENGINE_LOG"
  : >"$TEST_GIT_LOG"
  rm -f "$TEST_RELEASE"/*.iso
  (cd "$work/repo" && PATH="$work/stubs" HOME="$work/home" \
    "$work/repo/bin/omarchy-iso-make" --keep-pkg-cache --no-boot-offer "$@") >"$work/output" 2>&1
}

assert_pinned_run() {
  [[ $(head -n1 "$TEST_RUN_LOG") == "run" ]] || fail "container run was not captured"
  [[ $(grep -cFx 'run' "$TEST_RUN_LOG") == 1 ]] || fail "builder launched another container"
  [[ $(grep -cFx "$image" "$TEST_RUN_LOG") == 1 ]] || fail "builder image is not the exact pin"
  [[ $(tail -n1 "$TEST_RUN_LOG") == "/builder/build-iso.sh" ]] || fail "builder command changed"
  grep -qxF -- '--privileged' "$TEST_RUN_LOG" || fail "privileged build flag changed"
  [[ $(cat "$TEST_GIT_LOG") == "submodule update --init --recursive --jobs=8" ]] || fail "submodule setup changed"
}

assert_rootful_podman() {
  [[ $(<"$TEST_ENGINE_LOG") == podman ]] || fail "wrong Podman engine"
  if (( EUID == 0 )); then
    [[ ! -s $TEST_SUDO_LOG ]] || fail "root must be able to use Podman without sudo"
  else
    [[ $(<"$TEST_SUDO_LOG") == "podman run"* ]] || fail "builder selected rootless storage"
  fi
}

run_builder || fail "warm builder launch failed"
assert_pinned_run
if grep -qxF -- '--pull=always' "$TEST_RUN_LOG"; then fail "warm build pulled unconditionally"; fi
[[ -f $TEST_RELEASE/omarchy-test-x86_64-quattro.iso ]] || fail "warm build did not finish"
printf 'ok - warm build uses pinned image\n'

run_builder --no-cache || fail "cold builder launch failed"
assert_pinned_run
grep -qxF -- '--pull=always' "$TEST_RUN_LOG" || fail "cold build lost pull behavior"
[[ -f $TEST_RELEASE/omarchy-test-x86_64-quattro.iso ]] || fail "cold build did not finish"
printf 'ok - cold build refreshes pinned image\n'

assert_rootful_podman
printf 'ok - builder uses rootful Podman with the pinned image\n'

if TEST_RUN_FAIL=1 run_builder; then fail "failed warm Podman launch returned success"; fi
assert_pinned_run
if grep -qxF -- '--pull=always' "$TEST_RUN_LOG"; then fail "failed warm build pulled unconditionally"; fi
[[ ! -e $TEST_RELEASE/omarchy-test-x86_64-quattro.iso ]] || fail "failed warm launch produced an ISO"
printf 'ok - failed warm Podman launch stops without image fallback\n'

if TEST_RUN_FAIL=1 run_builder --no-cache; then fail "failed cold Podman launch returned success"; fi
assert_pinned_run
grep -qxF -- '--pull=always' "$TEST_RUN_LOG" || fail "failed cold build lost pull behavior"
[[ ! -e $TEST_RELEASE/omarchy-test-x86_64-quattro.iso ]] || fail "failed cold launch produced an ISO"
printf 'ok - failed cold pull stops without image fallback\n'

# --quattro names a ref, as --edge and --rc do, and wins over one the
# environment already holds.
OMARCHY_ISO_REF=rc run_builder --quattro || fail "quattro builder launch failed"
grep -qxF 'OMARCHY_ISO_REF=quattro' "$TEST_RUN_LOG" ||
  fail "--quattro left the builder with $(grep '^OMARCHY_ISO_REF=' "$TEST_RUN_LOG")"
printf 'ok - --quattro builds from the quattro ref\n'

ln -s podman "$work/stubs/docker"
run_builder || fail "symlinked Podman launch failed"
assert_pinned_run
assert_rootful_podman
rm "$work/stubs/docker"

cp "$work/stubs/podman" "$work/stubs/docker"
TEST_CLIENT=podman run_builder || fail "podman-docker launch failed"
assert_pinned_run
assert_rootful_podman

run_builder || fail "Docker launch failed"
assert_pinned_run
[[ $(cat "$TEST_ENGINE_LOG") == docker && ! -s $TEST_SUDO_LOG ]] || fail "accessible Docker did not take precedence"
TEST_SOCKET_STATUS=1 run_builder --no-cache || fail "sudo Docker launch failed"
assert_pinned_run
[[ $(cat "$TEST_SUDO_LOG") == docker\ run* ]] || fail "inaccessible Docker socket did not use sudo"
grep -qxF -- '--pull=always' "$TEST_RUN_LOG" || fail "cold Docker build lost pull behavior"
if TEST_RUN_FAIL=1 run_builder; then fail "failed Docker launch returned success"; fi
assert_pinned_run
printf 'ok - Docker socket access, sudo fallback and podman-docker detection\n'

image=ghcr.io/menci/archlinuxarm@sha256:3e1074c407fc1a57c2a2117af6920c96a7cc906fa6f1f2da8a4a7fd3aa2c2f4e
for engine in docker podman; do
  if [[ $engine == podman ]]; then rm "$work/stubs/docker"; fi
  run_builder --arch aarch64 || fail "$engine ARM launch failed"
  assert_pinned_run
  [[ $(cat "$TEST_ENGINE_LOG") == "$engine" ]] || fail "wrong ARM engine"
  [[ $(sed -n '2,3p' "$TEST_RUN_LOG") == $'--platform\nlinux/arm64' ]] || fail "missing ARM platform"
done
rm "$work/stubs/podman"
if run_builder; then fail "build succeeded without an engine"; fi
grep -q "install Docker or Podman" "$work/output" || fail "missing engine diagnosis"
printf 'ok - both engines use the pinned ARM image and platform, and neither is required on the test host\n'
