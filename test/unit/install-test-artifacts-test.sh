#!/bin/bash
#
# The install test hands each architecture's ISO from the build job to its
# install jobs as an artifact. "Re-run failed jobs" starts a new attempt
# without the build jobs that passed, and their install jobs then fetch the
# ISO an earlier attempt uploaded (download-artifact reads the run's earlier
# attempts too). So the ISO's name must not carry the attempt, and a build
# that does run again replaces its ISO, since a name is unique in a run.
# The test results stay per attempt: the comment workflow reads the three
# exact per-attempt result artifacts (x86_64 default, x86_64 encrypted, aarch64).

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
WORKFLOW="$ROOT/.github/workflows/install-test.yml"

fail() { echo "FAIL: $*" >&2; exit 1; }

# Every step that names this artifact, each from its "- " line to the next
# line indented no deeper, separated by a line holding "--".
steps_of() {
  awk -v name="$1" '
    function flush() { if (keep) printf "%s--\n", block; keep = 0 }
    match($0, /^ *- /) { flush(); indent = RLENGTH - 2; block = ""; open = 1 }
    open && $0 !~ /^ *$/ && !match($0, /^ *- /) { match($0, /^ */); if (RLENGTH <= indent) { flush(); open = 0 } }
    open { block = block $0 "\n" }
    open && (index($0, "name: " name) || index($0, "\"" name "\"")) { keep = 1 }
    END { flush() }
  ' "$WORKFLOW"
}

isos=$(sed -nE 's/^ *name: (iso-.*)$/\1/p' "$WORKFLOW")
# The build's own name ends in its architecture's expression, the install
# jobs' in the architecture itself.
# One name, which the build uploads under.
upload=$(grep -vE -- '-(x86_64|aarch64)$' <<<"$isos" | sort -u) || fail "the build uploads no per-architecture ISO artifact"
[[ $(grep -c "" <<<"$upload") == 1 ]] || fail "more than one ISO upload name: $upload"
grep -F 'run_attempt' <<<"$isos" && fail "an ISO artifact name carries the attempt, which a partial re-run's install jobs never find"
for arch in x86_64 aarch64; do
  want=${upload%-*}-$arch
  grep -Fxq "$want" <<<"$isos" || fail "no install job fetches $want, the ISO the $arch build uploads"
done
trusted_if="github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name == github.repository"
untrusted_if="github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name != github.repository"

uploads=$(steps_of "$upload")
[[ $(grep -c '^--$' <<<"$uploads") == 2 ]] || fail "expected 2 ISO upload steps (Namespace + GitHub), found $(grep -c '^--$' <<<"$uploads")"
[[ $(grep -cE '^ *overwrite: true$' <<<"$uploads") == 1 ]] \
  || fail "GitHub ISO upload step cannot replace its ISO when a build runs again"
grep -Fq "if: $trusted_if" <<<"$uploads" && grep -Fq "./test/nsc-iso-artifact upload " <<<"$uploads" \
  || fail "missing trusted Namespace ISO upload step"
grep -Fq "if: $untrusted_if" <<<"$uploads" && grep -Fq "uses: actions/upload-artifact@" <<<"$uploads" \
  || fail "missing untrusted GitHub ISO upload step"

# Trusted runs fetch raw ISOs via Namespace ResolveArtifact + tuned aria2c;
# fork PRs fetch from GitHub with a timeout and retry.
for arch in x86_64 aarch64; do
  fetches=$(steps_of "iso-\${{ github.run_id }}-$arch")
  ns_fetches=$(grep -Fc "./test/nsc-iso-artifact fetch " <<<"$fetches" || true)
  gh_firsts=$(grep -c '^ *id: fetch-iso$' <<<"$fetches" || true)
  gh_first_ifs=$(grep -Fxc "        if: $untrusted_if" <<<"$fetches" || true)
  gh_retries=$(grep -Fc "if: $untrusted_if && steps.fetch-iso.outcome != 'success'" <<<"$fetches" || true)
  ((ns_fetches > 0 && ns_fetches == gh_firsts)) || fail "$arch has $ns_fetches Namespace ISO fetches vs $gh_firsts GitHub ISO fetches"
  ((gh_first_ifs == gh_firsts)) || fail "$gh_firsts $arch GitHub ISO fetches but $gh_first_ifs untrusted gates"
  ((gh_retries == gh_firsts)) || fail "$gh_firsts $arch GitHub ISO fetches but $gh_retries retries"
  [[ $(grep -c '^ *continue-on-error: true$' <<<"$fetches") == "$gh_firsts" ]] \
    || fail "a first $arch GitHub ISO fetch stops the job when it fails, so its retry never runs"
  [[ $(grep -c '^ *timeout-minutes: [0-9]' <<<"$fetches") == "$(grep -c '^--$' <<<"$fetches")" ]] \
    || fail "an $arch ISO fetch has no timeout, and a stalled download holds its job to the job's own limit"
done

# Trusted runs use our standard Namespace profiles and Namespace artifact
# storage; fork PRs stay on the identical-shape Restricted profiles and never
# run a namespace-actions/* step.
want_x86="\${{ ($trusted_if) && 'namespace-profile-linux-amd64-16x32' || 'namespace-profile-untrusted-amd64-16x32' }}"
want_arm="\${{ ($trusted_if) && 'namespace-profile-arm64-linux-apple-12x32' || 'namespace-profile-untrusted-arm64-apple-12x32' }}"
awk -v trusted="$trusted_if" -v want_x86="$want_x86" -v want_arm="$want_arm" '
  function check_job() {
    if (!job) return
    if (job == "arches" || job == "result") want = "ubuntu-26.04"
    else want = job ~ /aarch64/ ? want_arm : want_x86
    if (runs != want) { print job " runs on " (runs ? runs : "no runner") ", not " want; bad = 1 }
  }
  function check_step() {
    if (step_ns && step_if != trusted) {
      print job " runs namespace-actions without exact trusted gate: if=" step_if; bad = 1
    }
    step_ns = 0; step_if = ""
  }
  /^jobs:$/ { jobs = 1; next }
  /^[^ #]/ { if (jobs) { check_step(); check_job() }; jobs = 0; job = "" }
  jobs && /^  [A-Za-z0-9_-]+: *(#.*)?$/ { check_step(); check_job(); job = $1; sub(/:.*/, "", job); runs = "" }
  jobs && /^    runs-on:/ { runs = $0; sub(/^    runs-on: */, "", runs); sub(/ +#.*$/, "", runs) }
  jobs && /^      - / { check_step() }
  jobs && /^        if:/ { step_if = $0; sub(/^        if: */, "", step_if) }
  jobs && (/^ *(- )?uses: *["\047]?namespace-actions\// || /test\/nsc-iso-artifact/) { step_ns = 1 }
  END { if (jobs) { check_step(); check_job() }; exit bad }
' "$WORKFLOW" || fail "a job runs off its trusted/Restricted Namespace profile pair, or a namespace-actions step lacks an exact trusted gate (above)"

# Every test-result artifact keeps the run and the attempt, as the comment
# workflow reads them.
results=$(sed -nE 's/^ *name: (install-test-.*)$/\1/p' "$WORKFLOW")
[[ $(grep -c "" <<<"$results") == 2 ]] || fail "expected the x86_64 and aarch64 result artifacts, found: $results"
while read -r name; do
  [[ $name == *'${{ github.run_id }}-${{ github.run_attempt }}-'* ]] || fail "result artifact $name does not carry its run and attempt"
done <<<"$results"
grep -Fq -- '"install-test-$run_id-$a-x86_64"' "$ROOT/.github/workflows/install-test-comment.yml" \
  || fail "the comment workflow no longer reads install-test-<run>-<attempt>-x86_64"
grep -Fq -- '"install-test-$run_id-$a-aarch64"' "$ROOT/.github/workflows/install-test-comment.yml" \
  || fail "the comment workflow no longer reads install-test-<run>-<attempt>-aarch64"

# Each install job waits for its own architecture's build and no other. A
# job that needs a matrix job waits for all of its legs and is skipped when
# any of them fails, so one architecture's failed build would skip the other
# architecture's installs, though its ISO built.
job_of() {
  LC_ALL=C awk -v job="$1" '/^  [A-Za-z0-9_-]+:/ { keep = ($0 == "  " job ":") } keep' "$WORKFLOW"
}
for arch in x86_64 aarch64; do
  build_block=$(job_of "build-$arch")
  grep -Eq "^      ARCH: $arch\$" <<<"$build_block" || fail "no build-$arch job builds the $arch ISO"
  fetchers=0
  for job in $(LC_ALL=C sed -nE 's/^  ([A-Za-z0-9_-]+):$/\1/p' "$WORKFLOW"); do
    block=$(job_of "$job")
    grep -Fxq "          name: iso-\${{ github.run_id }}-$arch" <<<"$block" || continue
    fetchers=$((fetchers + 1))
    needs=$(sed -nE 's/^    needs: *//p' <<<"$block")
    builds=$(LC_ALL=C grep -oE 'build[A-Za-z0-9_-]*' <<<"$needs" | paste -sd ' ' - || true)
    [[ $builds == "build-$arch" ]] || fail "$job fetches the $arch ISO but waits for ${builds:-no build}, not only build-$arch (needs: $needs)"
  done
  ((fetchers > 0)) || fail "no install job fetches the $arch ISO"
done
grep -Fq -- 'jobs.tsv' "$ROOT/.github/workflows/install-test-comment.yml" \
  || fail "the comment workflow no longer writes jobs.tsv for test/install-test-comment"
grep -Eq '^ +- variant: default$' "$WORKFLOW" \
  || fail "x86_64 default variant missing (test/install-test-comment expects 'x86_64: default')"
grep -Eq '^ +name: "x86_64: \$\{\{ matrix\.variant \}\}"$' "$WORKFLOW" \
  || fail "x86_64 job name template changed"
grep -Eq '^ +name: "aarch64: \$\{\{ matrix\.name \}\}"$' "$WORKFLOW" \
  || fail "aarch64 job name template changed"
grep -Eq '^ +- name: install it unattended, boot the result$' "$WORKFLOW" \
  || fail "aarch64 default job name changed (test/install-test-comment expects it)"

# Every scenario in default's except list must be owned by another job, every
# scenario named in the matrix must exist, every live: true scenario must run
# without a saved base image or a default-variant guard, and the Ventoy stick
# step must match the job(s) that run ventoy.
except_list=$(awk '
  /^ +- variant: default$/ { in_def = 1; next }
  in_def && /^ +- / { in_def = 0 }
  in_def && /^ +except: / { sub(/^ +except: /, ""); print; exit }
' "$WORKFLOW")
[[ -n $except_list ]] || fail "x86_64 default variant has no except list"
install_job=$(job_of install)
for name in $except_list; do
  grep -Eq "^ +scenarios: (.* )?$name( |$)" <<<"$install_job" \
    || fail "scenario $name is in default except: but no other x86_64 job runs it"
done

while read -r line; do
  for name in $line; do
    [[ -f "$ROOT/test/integration.d/$name-test.sh" ]] \
      || fail "matrix references missing scenario $name"
  done
done < <(sed -nE 's/^ +scenarios: (.*)$/\1/p' "$WORKFLOW")

live_scenarios=$(awk '
  function flush() { if (live && scen != "") print scen; live = 0; scen = "" }
  /^ +- (variant|name): / { flush(); next }
  /^ +scenarios: / { sub(/^ +scenarios: /, ""); scen = $0 }
  /^ +live: true$/ { live = 1 }
  END { flush() }
' "$WORKFLOW")
for name in $live_scenarios; do
  script="$ROOT/test/integration.d/$name-test.sh"
  grep -Eq '(^|[^_A-Za-z0-9])base_image_ready([^_A-Za-z0-9]|$)' "$script" \
    && fail "live scenario $name calls base_image_ready (would fail without install_phase)"
  grep -Eq 'VARIANT:-default.*!= default' "$script" \
    && fail "live scenario $name skips when VARIANT != default"
done

ventoy_step=$(awk '
  /^ *- name: Make a Ventoy stick with the ISO$/ { keep = 1; next }
  keep && /^ *- / { exit }
  keep { print }
' "$WORKFLOW")
grep -Fq 'if: matrix.ventoy' <<<"$ventoy_step" \
  || fail "Make a Ventoy stick step must be gated on if: matrix.ventoy"

awk '
  function flush() {
    if (v == "") return
    has_ventoy = ((" " scen " ") ~ / ventoy /)
    if (flag && !has_ventoy) { print v " sets ventoy: true without running ventoy"; bad = 1 }
    if (!flag && has_ventoy) { print v " runs ventoy without setting ventoy: true"; bad = 1 }
  }
  /^ +- variant: / { flush(); v = $3; scen = ""; flag = 0; next }
  /^ +scenarios: / { sub(/^ +scenarios: /, ""); scen = $0 }
  /^ +ventoy: true$/ { flag = 1; vcount++ }
  END { flush(); if (!vcount) { print "no job sets ventoy: true"; bad = 1 } exit bad }
' <<<"$install_job" || fail "ventoy: true flag and ventoy scenario assignment disagree"

# boot-test.sh records systemd-analyze before running read-only command and
# bootloader checks in the same boot, avoiding extra cold boots.
boot_script="$ROOT/test/integration.d/boot-test.sh"
analyze_line=$(grep -n 'systemd-analyze.txt' "$boot_script" | head -1 | cut -d: -f1)
cmd_line=$(grep -n 'required-commands.txt' "$boot_script" | head -1 | cut -d: -f1)
fw_line=$(grep -n 'installed_boot_loader' "$boot_script" | head -1 | cut -d: -f1)
[[ -n $analyze_line && -n $cmd_line && -n $fw_line ]] \
  || fail "boot-test.sh must run required-commands and firmware/bootloader checks in the same boot"
((cmd_line > analyze_line && fw_line > analyze_line)) \
  || fail "boot-test.sh must collect systemd-analyze before post-boot checks"

echo "install test artifact names passed"

# The CI wrapper keeps argument boundaries and reports build failures after
# restoring artifact ownership, without operating the test machine's engine.
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
mkdir -p "$fixture/repo with spaces/builder" "$fixture/repo with spaces/release" "$fixture/bin"
cp "$ROOT/builder/run-ci.sh" "$fixture/repo with spaces/builder/run-ci.sh"
cat >"$fixture/bin/docker" <<'SH'
#!/bin/bash
printf '%s\0' "$@" >"$CI_ARGUMENTS"
exit "$CI_BUILD_RESULT"
SH
cat >"$fixture/bin/sudo" <<'SH'
#!/bin/bash
printf '%s\0' "$@" >"$CI_OWNERSHIP"
SH
chmod +x "$fixture/bin/docker" "$fixture/bin/sudo"
for expected in 0 23; do
  actual=0
  CI_ARGUMENTS="$fixture/arguments" CI_OWNERSHIP="$fixture/ownership" CI_BUILD_RESULT="$expected" PATH="$fixture/bin:$PATH" \
    bash "$fixture/repo with spaces/builder/run-ci.sh" --arch aarch64 --package-dir 'package path with spaces' --no-boot-offer || actual=$?
  ((actual == expected)) || fail "CI wrapper lost build status $expected: got $actual"
  python3 - "$fixture" <<'PY'
from pathlib import Path
import sys
fixture = Path(sys.argv[1])
args = (fixture / 'arguments').read_bytes().decode().rstrip('\0').split('\0')
assert args[-5:] == ['--arch', 'aarch64', '--package-dir', 'package path with spaces', '--no-boot-offer']
assert '--privileged' in args and '--cgroupns=host' in args
assert args[args.index('-w') + 1] == str(fixture / 'repo with spaces')
ownership = (fixture / 'ownership').read_bytes().decode().rstrip('\0').split('\0')
assert ownership[:2] == ['chown', '-R']
assert ownership[-1] == str(fixture / 'repo with spaces/release')
PY
done
echo "CI builder argument, failure and artifact routing passed"
