"""Render a Markdown + --attach pull request artifact for omarchy-iso install tests."""

from __future__ import annotations

import hashlib
from pathlib import Path
import re
import struct
from urllib.parse import urlparse

PNG_MAGIC = b"\x89PNG\r\n\x1a\n"
MAX_ATTACHMENT_BYTES = 10 * 1024 * 1024
MAX_PNG_DIM = 8192
MAX_ATTACHMENTS = 50
MAX_FAILURE_SHOTS = 6
MAX_TEXT_BYTES = 256 * 1024
MAX_TEXT_LINES = 60

ARM64_FAILURE_SHOTS = frozenset({"timeout.png", "halted.png", "greeter.png", "luks-stuck.png"})

# Curated screenshots in boot -> desktop order: (filename, slug, label).
CURATED_SHOTS: dict[str, list[tuple[str, str, str]]] = {
    "x86_64": [
        ("success-desktop-01-session.png", "desktop-session", "Desktop session"),
        ("success-install-first-boot.png", "first-boot", "First boot after install"),
        ("success-boot.png", "everyday-boot", "Everyday boot"),
        ("success-shortcut-apps.png", "app-launcher", "App launcher"),
        ("success-shortcut-menu.png", "omarchy-menu", "Omarchy menu"),
        ("success-shortcut-audio-panel.png", "audio-panel", "Audio panel"),
    ],
    "aarch64": [
        ("installed.png", "installed-session", "Installed session"),
        ("everyday-boot.png", "everyday-boot", "Everyday boot"),
    ],
}


def safe_url(url: str) -> str:
    parsed = urlparse(url.strip())
    if parsed.scheme in ("https", "http") and parsed.netloc:
        return url.strip()
    return ""


def safe_within(root: Path, path: Path) -> Path | None:
    try:
        root_res = root.resolve(strict=True)
        path_res = path.resolve(strict=True)
    except OSError:
        return None
    if not path_res.is_file():
        return None
    try:
        path_res.relative_to(root_res)
    except ValueError:
        return None
    return path_res


def read_valid_png(root: Path, path: Path) -> bytes | None:
    resolved = safe_within(root, path)
    if resolved is None:
        return None
    try:
        size = resolved.stat().st_size
        if size < 24 or size > MAX_ATTACHMENT_BYTES:
            return None
        raw = resolved.read_bytes()
    except OSError:
        return None
    if not raw.startswith(PNG_MAGIC) or raw[12:16] != b"IHDR":
        return None
    width, height = struct.unpack(">II", raw[16:24])
    if not (1 <= width <= MAX_PNG_DIM and 1 <= height <= MAX_PNG_DIM):
        return None
    return raw


def read_safe_text(root: Path | None, path: Path | None, *, max_lines: int = MAX_TEXT_LINES, tail: bool = False) -> str:
    if root is None or path is None:
        return ""
    resolved = safe_within(root, path)
    if resolved is None:
        return ""
    try:
        size = resolved.stat().st_size
        with resolved.open("rb") as fh:
            seeked = tail and size > MAX_TEXT_BYTES
            if seeked:
                fh.seek(size - MAX_TEXT_BYTES)
            raw = fh.read(MAX_TEXT_BYTES)
    except OSError:
        return ""
    text = raw.decode("utf-8", errors="replace").replace("\x00", "")
    if seeked and "\n" in text:
        text = text.split("\n", 1)[1]
    lines = [ln.rstrip() for ln in text.splitlines() if ln.strip()]
    if not lines:
        return ""
    if len(lines) > max_lines:
        lines = lines[-max_lines:] if tail else lines[:max_lines]
    return "\n".join(lines)


def find_latest_matching(folder: Path | None, filename: str) -> Path | None:
    if folder is None or not folder.is_dir():
        return None
    matches = sorted(
        (p for p in folder.rglob(filename) if safe_within(folder, p) is not None),
        key=lambda p: str(p),
    )
    return matches[-1] if matches else None


def find_failure_pngs(folder: Path | None) -> list[Path]:
    if folder is None or not folder.is_dir():
        return []
    found: list[Path] = []
    for p in folder.rglob("*.png"):
        if safe_within(folder, p) is None:
            continue
        if p.name.startswith("failure-") or (p.parent.name == "shots" and p.name in ARM64_FAILURE_SHOTS):
            found.append(p)
    return sorted(found, key=lambda p: str(p))


def find_failure_logs(folder: Path) -> list[tuple[str, Path]]:
    """Select logs from scenario dirs with failure evidence; fall back to latest."""
    fail_dirs: list[Path] = []
    seen_dirs: set[Path] = set()
    for p in find_failure_pngs(folder):
        d = p.parent.parent if p.parent.name == "shots" else p.parent
        if d not in seen_dirs:
            seen_dirs.add(d)
            fail_dirs.append(d)
    for p in sorted(folder.rglob("failed-units.txt"), key=lambda x: str(x)):
        if read_safe_text(folder, p, max_lines=1) and p.parent not in seen_dirs:
            seen_dirs.add(p.parent)
            fail_dirs.append(p.parent)

    logs: list[tuple[str, Path]] = []
    seen_paths: set[Path] = set()
    for d in sorted(fail_dirs, key=lambda x: str(x)):
        for log_name in ("omarchy-install.log", "install-serial.log", "serial.log"):
            cand = safe_within(folder, d / log_name)
            if cand is not None and cand not in seen_paths:
                seen_paths.add(cand)
                logs.append((f"{d.name}/{log_name}", cand))

    if logs:
        return logs
    for log_name in ("omarchy-install.log", "install-serial.log", "serial.log"):
        cand = find_latest_matching(folder, log_name)
        if cand is not None:
            logs.append((f"{cand.parent.name}/{log_name}", cand))
    return logs


def fenced_block(text: str) -> str:
    longest = max((len(m.group(0)) for m in re.finditer(r"`+", text)), default=2)
    fence = "`" * max(3, longest + 1)
    return f"{fence}text\n{text}\n{fence}"


def stage_png(attach_dir: Path, rel_name: str, raw: bytes, staged: list[str]) -> str | None:
    if len(staged) >= MAX_ATTACHMENTS:
        return None
    dest = attach_dir / rel_name
    dest.write_bytes(raw)
    rel = f"attachments/{rel_name}"
    staged.append(rel)
    return rel


def write_markdown_artifact(artifact_dir: Path, report: dict) -> None:
    """Write <artifact_dir>/install-test.md, <artifact_dir>/attachments.txt, and staged PNGs."""
    artifact_dir.mkdir(parents=True, exist_ok=True)
    attach_dir = artifact_dir / "attachments"
    attach_dir.mkdir(parents=True, exist_ok=True)

    arches: list[str] = report["arches"]
    conclusion: str = report["conclusion"]
    run_url = safe_url(report["run_url"])
    head_sha = re.sub(r"[^0-9a-fA-F]", "", report["head_sha"])[:40]
    short_sha = head_sha[:8] or "unknown"
    arch_status_text: dict[str, str] = report["arch_status_text"]
    default_status: dict[str, str] = report["default_status"]
    failed_jobs: list[tuple[str, str]] = report["failed_jobs"]
    summary_rows: list[dict] = report["summary_rows"]
    notes: list[str] = report["notes"]
    phase_sections: list[dict] = report["phase_sections"]
    pr_folders: dict[str, Path | None] = report["pr_folders"]
    base_folders: dict[str, Path | None] = report["base_folders"]

    staged: list[str] = []
    status_label = "passed" if conclusion == "success" else f"**{conclusion}**"
    run_meta = f"[Workflow run]({run_url}) · `{short_sha}`" if run_url else f"`{short_sha}`"

    lines: list[str] = [f"# Install test {status_label}", "", run_meta, ""]

    # 1. Failure evidence first.
    fail_lines: list[str] = []
    if failed_jobs:
        fail_lines.append("### Failed jobs")
        fail_lines.append("")
        for name, conc in failed_jobs:
            clean_job = name.replace("`", "")
            fail_lines.append(f"- ❌ `{clean_job}` ({conc})")
        fail_lines.append("")

    for arch in arches:
        folder = pr_folders.get(arch)
        if folder is None:
            continue
        for idx, path in enumerate(find_failure_pngs(folder)[:MAX_FAILURE_SHOTS], start=1):
            raw = read_valid_png(folder, path)
            if raw is None:
                continue
            clean_stem = re.sub(r"[^A-Za-z0-9._-]", "_", path.stem)[:60]
            rel = stage_png(attach_dir, f"{arch}-fail-{idx}-{clean_stem}.png", raw, staged)
            if rel is None:
                break
            fail_lines.extend([
                f"### `{arch}`: `{clean_stem}`",
                "",
                f"![{arch} {clean_stem}](./{rel})",
                "",
            ])
        failed_units = read_safe_text(folder, find_latest_matching(folder, "failed-units.txt"))
        if failed_units:
            fail_lines.extend([
                f"### `{arch}`: Failed systemd units",
                "",
                fenced_block(failed_units),
                "",
            ])
        if default_status.get(arch) not in ("", "success", "neutral", "skipped"):
            for log_label, log_path in find_failure_logs(folder):
                log_tail = read_safe_text(folder, log_path, max_lines=40, tail=True)
                if log_tail:
                    clean_label = log_label.replace("<", "").replace(">", "")
                    fail_lines.extend([
                        f"<details open><summary><code>{arch}</code>: <code>{clean_label}</code> (tail)</summary>",
                        "",
                        fenced_block(log_tail),
                        "",
                        "</details>",
                        "",
                    ])

    if fail_lines:
        lines.extend(["## Failure evidence", "", *fail_lines])

    # 2. Summary metrics table vs quattro.
    if arches:
        head = "| Metric |" + "".join(f" `{a}` | vs quattro |" for a in arches)
        rule = "| --- |" + "".join(" ---: | ---: |" for _ in arches)
        res_row = "| Result |" + "".join(f" {arch_status_text.get(a, '–')} | |" for a in arches)
        lines.extend(["## Timings and size vs quattro", "", head, rule, res_row])
        for row in summary_rows:
            cells = "".join(f" {row['cells'][a][0]} | {row['cells'][a][1]} |" for a in arches)
            lines.append(f"| {row['label']} |{cells}")
        if notes:
            lines.extend(["", " ".join(notes)])
        lines.append("")
    else:
        lines.extend(["No completed architecture results for this attempt.", ""])

    # 3. Visual evidence (full-resolution PNGs uploaded via --attach).
    shot_lines: list[str] = []
    for arch in arches:
        pr_folder = pr_folders.get(arch)
        base_folder = base_folders.get(arch)
        if pr_folder is None:
            continue
        arch_shots: list[str] = []
        for filename, slug, label in CURATED_SHOTS.get(arch, []):
            pr_path = find_latest_matching(pr_folder, filename)
            if pr_path is None:
                continue
            pr_raw = read_valid_png(pr_folder, pr_path)
            if pr_raw is None:
                continue
            pr_rel = stage_png(attach_dir, f"{arch}-{slug}.png", pr_raw, staged)
            if pr_rel is None:
                continue
            base_raw = None
            if base_folder is not None:
                bp = find_latest_matching(base_folder, filename)
                if bp is not None:
                    base_raw = read_valid_png(base_folder, bp)
            identical = base_raw is not None and hashlib.sha256(pr_raw).digest() == hashlib.sha256(base_raw).digest()
            base_rel = None
            if base_raw is not None and not identical:
                base_rel = stage_png(attach_dir, f"{arch}-{slug}-quattro.png", base_raw, staged)

            if base_rel is not None:
                arch_shots.extend([
                    f"#### {label}",
                    "",
                    "| quattro | This PR |",
                    "| :---: | :---: |",
                    f"| ![{arch} {label} quattro](./{base_rel}) | ![{arch} {label}](./{pr_rel}) |",
                    "",
                ])
            else:
                suffix = " *(identical to quattro)*" if identical else ""
                arch_shots.extend([
                    f"#### {label}{suffix}",
                    "",
                    f"![{arch} {label}](./{pr_rel})",
                    "",
                ])
        if arch_shots:
            shot_lines.extend([f"### `{arch}`", "", *arch_shots])

    if shot_lines:
        lines.extend(["## Screenshots", "", *shot_lines])

    # 4. Install phase breakdown.
    if phase_sections:
        lines.extend(["## Install phases", ""])
        for sec in phase_sections:
            lines.extend([
                f"### {sec['title']}",
                "",
                "| Phase | This PR | quattro | vs quattro |",
                "| --- | ---: | ---: | ---: |",
            ])
            for item in sec["rows"]:
                prefix = "↳ " if item["is_step"] else ""
                suffix = " (parallel)" if item["parallel"] else ""
                lines.append(
                    f"| {prefix}{item['name']}{suffix} | {item['pr_text']} | {item['base_text']} | {item['delta']} |"
                )
            if sec["omitted"]:
                noun = "phase" if sec["omitted"] == 1 else "phases"
                lines.extend(["", f"*{sec['omitted']} {noun} under 0.05 s on both branches omitted.*"])
            lines.append("")

    # 5. Boot & system diagnostics.
    diag_lines: list[str] = []
    for arch in arches:
        folder = pr_folders.get(arch)
        if folder is None:
            continue
        checks_text = read_safe_text(folder, find_latest_matching(folder, "checks"), max_lines=100)
        if checks_text:
            check_rows = checks_text.splitlines()
            has_fail = any(not ln.startswith("ok - ") for ln in check_rows)
            open_attr = " open" if has_fail else ""
            rendered_checks = "\n".join(
                f"- {'✅' if ln.startswith('ok - ') else '❌'} `{ln.replace('`', '')}`"
                for ln in check_rows
            )
            diag_lines.extend([
                f"<details{open_attr}><summary><code>{arch}</code>: Post-install checks ({len(check_rows)})</summary>",
                "",
                rendered_checks,
                "",
                "</details>",
                "",
            ])
        blame_text = read_safe_text(folder, find_latest_matching(folder, "systemd-analyze-blame.txt"), max_lines=20)
        if blame_text:
            diag_lines.extend([
                f"<details><summary><code>{arch}</code>: Slowest boot units (systemd-analyze blame)</summary>",
                "",
                fenced_block(blame_text),
                "",
                "</details>",
                "",
            ])

    if diag_lines:
        lines.extend(["## Boot and system checks", "", *diag_lines])

    (artifact_dir / "install-test.md").write_text("\n".join(lines).rstrip() + "\n", encoding="utf-8")
    (artifact_dir / "attachments.txt").write_text(
        ("\n".join(staged) + "\n") if staged else "",
        encoding="utf-8",
    )
