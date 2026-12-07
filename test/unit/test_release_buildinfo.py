"""Tests for reproducible release ISO metadata in build-release-isos.yml."""

from pathlib import Path
import re
import subprocess
import unittest


ROOT = Path(__file__).resolve().parents[2]
WORKFLOW = ROOT / ".github/workflows/build-release-isos.yml"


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
    raise AssertionError(f"bash function {name}() not found in {WORKFLOW.name}")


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
        import tempfile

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


if __name__ == "__main__":
    unittest.main()
