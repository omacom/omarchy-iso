#!/bin/bash
#
# Install test skips x86_64 and/or aarch64 jobs on docs-only and single-arch
# PRs via the arches job. Its result rollup job must run on skipped/failed
# upstream jobs, depend on every other job in install-test.yml, and pass only
# when every upstream job succeeded or was skipped for an unrequested arch.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
WORKFLOW="$ROOT/.github/workflows/install-test.yml"

fail() { echo "FAIL: $*" >&2; exit 1; }

# Workflow-level path filters on pull_request skip the entire workflow and
# leave a required status check hanging in "Expected" forever.
pr_trigger=$(awk '
  /^on:$/ { in_on = 1; next }
  in_on && /^[^ #]/ { exit }
  in_on && /^  pull_request:/ { in_pr = 1; next }
  in_pr && /^  [A-Za-z0-9_-]+:/ { exit }
  in_pr { print }
' "$WORKFLOW")
grep -Eq '^    paths(-ignore)?:' <<<"$pr_trigger" \
  && fail "install-test.yml pull_request trigger has paths/paths-ignore filters"

mapfile -t all_jobs < <(awk '
  /^jobs:$/ { in_jobs = 1; next }
  in_jobs && /^[^ #]/ { exit }
  in_jobs && /^  [A-Za-z0-9_-]+: *(#.*)?$/ { job = $1; sub(/:.*/, "", job); print job }
' "$WORKFLOW")

result_block=$(awk '
  /^jobs:$/ { in_jobs = 1; next }
  in_jobs && /^[^ #]/ { exit }
  in_jobs && /^  [A-Za-z0-9_-]+: *(#.*)?$/ { keep = ($0 ~ /^  result: *(#.*)?$/) }
  keep { print }
' "$WORKFLOW")
[[ -n $result_block ]] || fail "install-test.yml has no result rollup job"

grep -Eq '^    name: *result$' <<<"$result_block" \
  || fail "result job must set name: result for the required status check context"
grep -Eq '^    if: *\$\{\{ *!cancelled\(\) *\}\}$' <<<"$result_block" \
  || fail "result job must set if: \${{ !cancelled() }}"

needs_raw=$(awk '
  /^    needs:/ {
    line = $0; sub(/^    needs: */, "", line)
    if (line ~ /^\[/) { gsub(/[\[\],]/, " ", line); print line; exit }
    in_list = 1; next
  }
  in_list && /^      - / { sub(/^      - /, ""); print; next }
  in_list { exit }
' <<<"$result_block")
mapfile -t needs_jobs < <(printf '%s\n' "$needs_raw" | tr ' ' '\n' | awk 'NF' | sort -u)
mapfile -t want_needs < <(printf '%s\n' "${all_jobs[@]}" | grep -vx 'result' | sort -u)
[[ "${needs_jobs[*]}" == "${want_needs[*]}" ]] \
  || fail "result.needs (${needs_jobs[*]}) must match every other job (${want_needs[*]})"

script=$(awk '
  /^      - / { in_step = 1 }
  in_step && !indent && /^        run: \|$/ { match($0, /^ */); indent = RLENGTH; next }
  indent {
    if ($0 !~ /^ *$/) { match($0, /^ */); if (RLENGTH <= indent) exit }
    print
  }
' <<<"$result_block")
[[ -n $script ]] || fail "could not extract run script from result job"

case_json() {
  jq -cn \
    --arg ar "$1" --arg x "$2" --arg a "$3" \
    --arg bx "$4" --arg ba "$5" --arg i "$6" --arg fs "$7" --arg p "$8" --arg nv "$9" --arg oem "${10}" --arg ia "${11}" \
    '{
      arches: {result: $ar, outputs: {x86_64: $x, aarch64: $a}},
      "build-x86_64": {result: $bx, outputs: {}}, "build-aarch64": {result: $ba, outputs: {}},
      install: {result: $i, outputs: {}}, "free-space": {result: $fs, outputs: {}},
      provision: {result: $p, outputs: {}}, "nvidia-hybrid": {result: $nv, outputs: {}},
      oem: {result: $oem, outputs: {}}, "install-aarch64": {result: $ia, outputs: {}}
    }'
}

check() {
  local want=$1 desc=$2 json=$3 rc=0
  NEEDS_JSON="$json" bash -euo pipefail -c "$script" >/dev/null 2>&1 || rc=$?
  [[ ($want == pass && $rc -eq 0) || ($want == fail && $rc -ne 0) ]] \
    || fail "$desc: expected $want, got exit $rc"
}

check pass "docs-only PR"              "$(case_json success false false skipped skipped skipped skipped skipped skipped skipped skipped)"
check pass "x86_64-only PR"            "$(case_json success true  false success skipped success success success success success skipped)"
check pass "aarch64-only PR"           "$(case_json success false true  skipped success skipped skipped skipped skipped skipped success)"
check pass "both-arches PR"            "$(case_json success true  true  success success success success success success success success)"

check fail "arches failed"             "$(case_json failure false false skipped skipped skipped skipped skipped skipped skipped skipped)"
check fail "arches invalid outputs"    "$(case_json success ""    false skipped skipped skipped skipped skipped skipped skipped skipped)"
check fail "x86_64 build failed"       "$(case_json success true  true  failure success skipped skipped skipped skipped skipped success)"
check fail "aarch64 install failed"    "$(case_json success false true  skipped success skipped skipped skipped skipped skipped failure)"
check fail "job timed out (cancelled)" "$(case_json success true  false success skipped cancelled success success success success skipped)"
check fail "unrequested job cancelled" "$(case_json success false false skipped skipped cancelled skipped skipped skipped skipped skipped)"
check fail "requested x86_64 skipped"  "$(case_json success true  false success skipped skipped success success success success skipped)"
check fail "requested aarch64 skipped" "$(case_json success false true  skipped success skipped skipped skipped skipped skipped skipped)"

echo "ok - install-test result rollup job passes all outcome checks"
