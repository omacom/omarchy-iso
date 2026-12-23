"""Tests for reproducible release ISO metadata in build-release-isos.yml."""

from pathlib import Path
import hashlib
import re
import shlex
import tempfile
import subprocess
import unittest


ROOT = Path(__file__).resolve().parents[2]
WORKFLOW = ROOT / ".github/workflows/build-release-isos.yml"
REPRO_WORKFLOW = ROOT / ".github/workflows/reproducibility-check.yml"


def extract_bash_function(text: str, name: str) -> str:
    """Extract a bash function definition from workflow YAML."""
    lines = text.splitlines()
    out: list[str] = []
    indent: int | None = None
    pat = re.compile(rf"^(\s*){re.escape(name)}\(\)\s*\{{\s*$")
    for line in lines:
        if indent is None:
            m = pat.match(line)
            if m:
                indent = len(m.group(1))
                out.append(line[indent:])
        else:
            stripped = line[indent:] if len(line) >= indent else line
            out.append(stripped)
            if stripped == "}":
                return "\n".join(out)
    raise AssertionError(f"bash function {name}() not found")


class ReleaseWorkflowReproTest(unittest.TestCase):
    def setUp(self) -> None:
        self.text = WORKFLOW.read_text()

    def test_prepare_job_resolves_lastsync_and_maps_all_channels(self) -> None:
        self.assertRegex(self.text, r"(?m)^  prepare:\s*$")
        self.assertIn("epoch_x86_64:", self.text)
        self.assertIn("epoch_aarch64:", self.text)
        self.assertIn("/lastsync", self.text)
        self.assertRegex(self.text, r"(?m)^    needs:\s*prepare\s*$")

        fn_src = extract_bash_function(self.text, "mirror_host")
        expected = {
            ("rc", "x86_64"): "rc-mirror.omarchy.org",
            ("rc", "aarch64"): "arm-rc-mirror.omarchy.org",
            ("stable", "x86_64"): "stable-mirror.omarchy.org",
            ("stable", "aarch64"): "arm-stable-mirror.omarchy.org",
            ("edge", "x86_64"): "mirror.omarchy.org",
            ("edge", "aarch64"): "arm-mirror.omarchy.org",
        }
        for (channel, arch), want in expected.items():
            got = subprocess.check_output(
                ["bash", "-euo", "pipefail", "-c", f"{fn_src}\nmirror_host {channel} {arch}"],
                text=True,
            ).strip()
            self.assertEqual(got, want, f"mirror_host({channel}, {arch})")

        bad = subprocess.run(
            ["bash", "-euo", "pipefail", "-c", f"{fn_src}\nmirror_host bogus x86_64"],
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(bad.returncode, 0, "mirror_host must reject unknown channels")
        self.assertIn("unsupported channel: bogus", bad.stderr)

    def test_build_job_pins_epoch_writes_and_uploads_buildinfo(self) -> None:
        self.assertRegex(self.text, r"(?m)^\s+SOURCE_DATE_EPOCH:\s*\$\{\{.*needs\.prepare\.outputs\.epoch_")
        self.assertRegex(self.text, r"(?m)^\s+TZ:\s*UTC\s*$")
        self.assertRegex(self.text, r"(?m)^\s+LC_ALL:\s*C\.UTF-8\s*$")
        self.assertIn(".buildinfo", self.text)
        self.assertIn("source_date_epoch=", self.text)
        self.assertIn("sha256=", self.text)
        self.assertIn("commit=", self.text)
        self.assertIn("release/*.iso.buildinfo", self.text)

        fn_src = extract_bash_function(self.text, "repo_db_urls")
        x86_rc = subprocess.check_output(
            ["bash", "-euo", "pipefail", "-c", f"{fn_src}\nrepo_db_urls rc x86_64 rc-mirror.omarchy.org"],
            text=True,
        ).splitlines()
        self.assertEqual(
            x86_rc,
            [
                "https://pkgs.omarchy.org/rc/x86_64/omarchy.db",
                "https://rc-mirror.omarchy.org/core/os/x86_64/core.db",
                "https://rc-mirror.omarchy.org/extra/os/x86_64/extra.db",
                "https://rc-mirror.omarchy.org/multilib/os/x86_64/multilib.db",
            ],
        )
        arm_edge = subprocess.check_output(
            ["bash", "-euo", "pipefail", "-c", f"{fn_src}\nrepo_db_urls edge aarch64 arm-mirror.omarchy.org"],
            text=True,
        ).splitlines()
        self.assertEqual(
            arm_edge,
            [
                "https://pkgs.omarchy.org/edge/aarch64/omarchy.db",
                "https://arm-mirror.omarchy.org/aarch64/core/core.db",
                "https://arm-mirror.omarchy.org/aarch64/extra/extra.db",
                "https://arm-mirror.omarchy.org/aarch64/alarm/alarm.db",
                "https://arm-mirror.omarchy.org/aarch64/aur/aur.db",
            ],
        )


    def test_hash_repo_dbs_writes_digests_and_fails_on_curl_error(self) -> None:
        urls_fn = extract_bash_function(self.text, "repo_db_urls")
        hash_fn = extract_bash_function(self.text, "hash_repo_dbs")
        with tempfile.TemporaryDirectory() as td:
            script = f"""
set -euo pipefail
db_work={td!r}
CHANNEL=rc ARCH=x86_64 MIRROR_HOST=rc-mirror.omarchy.org
curl() {{
  local out="" url=""
  while [[ $# -gt 0 ]]; do
    case $1 in
      -o) out=$2; shift 2 ;;
      --retry) shift 2 ;;
      -*) shift ;;
      *) url=$1; shift ;;
    esac
  done
  printf '%s' "$url" >"$out"
}}
{urls_fn}
{hash_fn}
hash_repo_dbs
"""
            out = subprocess.check_output(["bash", "-c", script], text=True).splitlines()
            self.assertEqual(len(out), 4)
            self.assertTrue(all(re.match(r"^db https://\S+ [0-9a-f]{64}$", line) for line in out), out)

            fail_script = f"""
set -euo pipefail
db_work={td!r}
CHANNEL=rc ARCH=x86_64 MIRROR_HOST=rc-mirror.omarchy.org
curl() {{ return 22; }}
{urls_fn}
{hash_fn}
hash_repo_dbs
"""
            bad = subprocess.run(["bash", "-c", fail_script], capture_output=True, text=True)
            self.assertEqual(bad.returncode, 22, "hash_repo_dbs must propagate curl exit status")
            self.assertEqual(bad.stdout, "")


    def test_iso_make_clears_stale_sidecars_on_rename(self) -> None:
        make_src = (ROOT / "bin/omarchy-iso-make").read_text()
        self.assertIn('mv -f "$latest_iso" "$iso_ref"\nrm -f "$iso_ref.sha256" "$iso_ref.buildinfo"', make_src)

        fn_src = extract_bash_function(self.text, "repo_db_urls")
        bad = subprocess.run(
            ["bash", "-euo", "pipefail", "-c", f"{fn_src}\nrepo_db_urls rc riscv64 rc-mirror.omarchy.org"],
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(bad.returncode, 0, "repo_db_urls must reject unknown arch")
        self.assertIn("unsupported arch: riscv64", bad.stderr)


    def test_resolve_epoch_uses_max_of_lastsync_and_omarchy_db(self) -> None:
        for wf in (WORKFLOW, REPRO_WORKFLOW):
            with self.subTest(workflow=wf.name):
                fn_src = extract_bash_function(wf.read_text(), "resolve_epoch")
                with tempfile.TemporaryDirectory() as td:
                    td_path = Path(td)
                    db_dir = td_path / "db"
                    (db_dir / "omarchy-keyring-20261203-2").mkdir(parents=True)
                    (db_dir / "omarchy-keyring-20261203-2" / "desc").write_text(
                        "%NAME%\nomarchy-keyring\n\n%BUILDDATE%\n1796772088\n"
                    )
                    (db_dir / "omarchy-settings-1-1").mkdir(parents=True)
                    (db_dir / "omarchy-settings-1-1" / "desc").write_text(
                        "%NAME%\nomarchy-settings\n\n%BUILDDATE%\n1797323950\n"
                    )
                    db_zst = td_path / "omarchy.db"
                    subprocess.run(
                        ["tar", "--zstd", "-cf", str(db_zst), "-C", str(db_dir), "."],
                        check=True,
                    )

                    def run_resolve(lastsync_text: str, db_path: Path, curl_rc: int = 0) -> subprocess.CompletedProcess:
                        script = f"""
set -euo pipefail
curl() {{
  local out="" url=""
  while [[ $# -gt 0 ]]; do
    case $1 in
      -o) out=$2; shift 2 ;;
      --retry) shift 2 ;;
      -*) shift ;;
      *) url=$1; shift ;;
    esac
  done
  if (( {curl_rc} != 0 )); then return {curl_rc}; fi
  case "$url" in
    */lastsync) printf %s {shlex.quote(lastsync_text)} >"$out" ;;
    */omarchy.db) cp {shlex.quote(str(db_path))} "$out" ;;
    *) echo "unexpected url: $url" >&2; return 99 ;;
  esac
}}
{fn_src}
resolve_epoch stable aarch64 arm-stable-mirror.omarchy.org
"""
                        return subprocess.run(["bash", "-c", script], capture_output=True, text=True)

                    db_sha = hashlib.sha256(db_zst.read_bytes()).hexdigest()

                    # Frozen mirror older than omarchy.db: omarchy.db wins and returns db sha.
                    res = run_resolve("1796220287\n", db_zst)
                    self.assertEqual(res.returncode, 0, res.stderr)
                    self.assertEqual(res.stdout.strip(), f"1797323950 {db_sha}")

                    # Mirror newer than omarchy.db: /lastsync wins and returns db sha.
                    res = run_resolve("1798000000\n", db_zst)
                    self.assertEqual(res.returncode, 0, res.stderr)
                    self.assertEqual(res.stdout.strip(), f"1798000000 {db_sha}")

                    # Build job pins the prepare omarchy.db digest against pre-build drift.
                    self.assertIn("EXPECTED_OMARCHY_DB_SHA", wf.read_text())

                    # Curl failure propagates.
                    bad = run_resolve("1796220287\n", db_zst, curl_rc=22)
                    self.assertNotEqual(bad.returncode, 0)
                    self.assertEqual(bad.stdout.strip(), "")

                    # Corrupt omarchy.db fails.
                    corrupt = td_path / "corrupt.db"
                    corrupt.write_bytes(b"not a tar archive")
                    bad = run_resolve("1796220287\n", corrupt)
                    self.assertNotEqual(bad.returncode, 0)
                    self.assertEqual(bad.stdout.strip(), "")

                    # Malformed %BUILDDATE% fails even after a valid entry.
                    (db_dir / "zzz-bad-1-1").mkdir(parents=True)
                    (db_dir / "zzz-bad-1-1" / "desc").write_text(
                        "%NAME%\nzzz-bad\n\n%BUILDDATE%\nnot-a-number\n"
                    )
                    bad_db = td_path / "bad.db"
                    subprocess.run(
                        ["tar", "--zstd", "-cf", str(bad_db), "-C", str(db_dir), "."],
                        check=True,
                    )
                    bad = run_resolve("1796220287\n", bad_db)
                    self.assertNotEqual(bad.returncode, 0)
                    self.assertEqual(bad.stdout.strip(), "")

if __name__ == "__main__":
    unittest.main()
