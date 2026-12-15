"""Render a self-contained HTML pull request artifact for omarchy-iso install tests."""

from __future__ import annotations

import base64
from decimal import Decimal
import hashlib
import html
from pathlib import Path
import re
import shutil
import struct
import subprocess
from urllib.parse import urlparse

PNG_MAGIC = b"\x89PNG\r\n\x1a\n"
MAX_RAW_PNG_BYTES = 10 * 1024 * 1024
MAX_PNG_DIM = 8192
MAX_EMBEDDED_IMAGE_BYTES = 550_000
MAX_FAILURE_SHOTS = 6
MAX_TEXT_BYTES = 256 * 1024
MAX_TEXT_LINES = 60

ARM64_FAILURE_SHOTS = frozenset({"timeout.png", "halted.png", "greeter.png", "luks-stuck.png"})

# Curated screenshots in boot -> desktop order: (filename, label).
CURATED_SHOTS: dict[str, list[tuple[str, str]]] = {
    "x86_64": [
        ("success-desktop-01-session.png", "Desktop session"),
        ("success-install-first-boot.png", "First boot after install"),
        ("success-boot.png", "Everyday boot"),
        ("success-shortcut-apps.png", "App launcher"),
        ("success-shortcut-menu.png", "Omarchy menu"),
        ("success-shortcut-audio-panel.png", "Audio panel"),
    ],
    "aarch64": [
        ("installed.png", "Installed session"),
        ("everyday-boot.png", "Everyday boot"),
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
        if size < 24 or size > MAX_RAW_PNG_BYTES:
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


def compress_png(raw: bytes) -> tuple[str, bytes]:
    """Compress PNG to WebP when smaller; fall back safely to original PNG."""
    if len(raw) <= 32_768:
        return "image/png", raw
    cwebp = shutil.which("cwebp")
    if cwebp:
        try:
            proc = subprocess.run(
                [cwebp, "-quiet", "-q", "75", "-resize", "960", "0", "-o", "-", "--", "-"],
                input=raw, capture_output=True, timeout=15, check=False,
            )
            if proc.returncode == 0 and proc.stdout and len(proc.stdout) < len(raw):
                return "image/webp", proc.stdout
        except (subprocess.TimeoutExpired, OSError):
            return "image/png", raw
    magick = shutil.which("magick")
    if magick:
        try:
            proc = subprocess.run(
                [
                    magick, "-limit", "memory", "128MiB", "-limit", "map", "256MiB",
                    "-limit", "time", "10", "png:-", "-strip", "-resize", "960x>",
                    "-quality", "75", "webp:-",
                ],
                input=raw, capture_output=True, timeout=15, check=False,
            )
            if proc.returncode == 0 and proc.stdout and len(proc.stdout) < len(raw):
                return "image/webp", proc.stdout
        except (subprocess.TimeoutExpired, OSError):
            return "image/png", raw
    return "image/png", raw


def to_data_uri(mime: str, payload: bytes) -> str:
    return f"data:{mime};base64,{base64.b64encode(payload).decode('ascii')}"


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


def collect_screenshots(
    arches: list[str],
    pr_folders: dict[str, Path | None],
    base_folders: dict[str, Path | None],
) -> tuple[list[dict], list[dict], int]:
    """Collect failure and curated screenshots under a strict byte budget."""
    budget = MAX_EMBEDDED_IMAGE_BYTES
    omitted = 0
    failures: list[dict] = []
    gallery: list[dict] = []

    for arch in arches:
        folder = pr_folders.get(arch)
        if folder is None:
            continue
        for path in find_failure_pngs(folder)[:MAX_FAILURE_SHOTS]:
            raw = read_valid_png(folder, path)
            if raw is None:
                continue
            mime, enc = compress_png(raw)
            if len(enc) > budget:
                omitted += 1
                continue
            budget -= len(enc)
            clean_name = re.sub(r"[^A-Za-z0-9._-]", "_", path.stem)[:80]
            failures.append({
                "arch": arch,
                "label": clean_name,
                "pr_uri": to_data_uri(mime, enc),
            })

    staged: list[dict] = []
    for arch in arches:
        pr_folder = pr_folders.get(arch)
        base_folder = base_folders.get(arch)
        if pr_folder is None:
            continue
        for filename, label in CURATED_SHOTS.get(arch, []):
            pr_path = find_latest_matching(pr_folder, filename)
            if pr_path is None:
                continue
            pr_raw = read_valid_png(pr_folder, pr_path)
            if pr_raw is None:
                continue
            mime, enc = compress_png(pr_raw)
            if len(enc) > budget:
                omitted += 1
                continue
            budget -= len(enc)
            base_raw = None
            if base_folder is not None:
                bp = find_latest_matching(base_folder, filename)
                if bp is not None:
                    base_raw = read_valid_png(base_folder, bp)
            identical = base_raw is not None and hashlib.sha256(pr_raw).digest() == hashlib.sha256(base_raw).digest()
            staged.append({
                "arch": arch,
                "label": label,
                "filename": filename,
                "pr_uri": to_data_uri(mime, enc),
                "base_raw": None if identical else base_raw,
                "base_uri": "",
                "identical": identical,
            })

    for item in staged:
        base_raw = item.pop("base_raw")
        if base_raw is not None:
            mime, enc = compress_png(base_raw)
            if len(enc) <= budget:
                budget -= len(enc)
                item["base_uri"] = to_data_uri(mime, enc)
            else:
                omitted += 1
        gallery.append(item)

    return failures, gallery, omitted


def delta_class(delta_text: str) -> str:
    if "🔴" in delta_text:
        return "delta-bad"
    if "🟢" in delta_text:
        return "delta-good"
    return "delta-flat"


def clean_delta(delta_text: str) -> str:
    return delta_text.replace("🔴 ", "").replace("🟢 ", "").replace("**", "").strip()


def status_pill(status: str) -> str:
    esc = html.escape(status or "unknown", quote=True)
    if status == "success":
        return '<span class="pill pill-pass">Passed</span>'
    if status in ("failure", "timed_out", "startup_failure", "cancelled", "action_required"):
        return f'<span class="pill pill-fail">{esc}</span>'
    return f'<span class="pill pill-neutral">{esc}</span>'


def render_phase_cards(phase_sections: list[dict]) -> str:
    if not phase_sections:
        return ""
    cards: list[str] = []
    for sec in phase_sections:
        rows = sec["rows"]
        if not rows:
            continue
        max_val = max(
            [Decimal("0.1")] + [
                v for r in rows for v in (r["pr"], r["base"]) if v is not None
            ]
        )
        tr_html: list[str] = []
        for r in rows:
            pr_w = float((r["pr"] / max_val) * 100) if r["pr"] is not None else 0.0
            base_w = float((r["base"] / max_val) * 100) if r["base"] is not None else 0.0
            cls = delta_class(r["delta"])
            d_txt = html.escape(clean_delta(r["delta"]), quote=True)
            row_cls = "step-row" if r["is_step"] else "phase-row"
            prefix = '<span class="step-arrow">↳</span> ' if r["is_step"] else ""
            par_badge = ' <span class="tag">parallel</span>' if r["parallel"] else ""
            name_html = f'{prefix}{html.escape(r["name"], quote=True)}{par_badge}'
            bar_html = (
                '<div class="bars">'
                f'<div class="bar bar-pr {cls}" style="width:{pr_w:.1f}%" title="This PR: {html.escape(r["pr_text"], quote=True)}"></div>'
                + (
                    f'<div class="bar bar-base" style="width:{base_w:.1f}%" title="quattro: {html.escape(r["base_text"], quote=True)}"></div>'
                    if r["base"] is not None else ""
                )
                + "</div>"
            )
            tr_html.append(
                f'<tr class="{row_cls}">'
                f'<td class="col-name">{name_html}</td>'
                f'<td class="col-bar">{bar_html}</td>'
                f'<td class="num">{html.escape(r["pr_text"], quote=True)}</td>'
                f'<td class="num muted">{html.escape(r["base_text"], quote=True)}</td>'
                f'<td class="num"><span class="{cls}">{d_txt}</span></td>'
                "</tr>"
            )
        omitted_note = ""
        if sec["omitted"]:
            noun = "phase" if sec["omitted"] == 1 else "phases"
            omitted_note = f'<p class="footnote">{sec["omitted"]} {noun} under 0.05 s on both branches omitted.</p>'
        cards.append(
            '<section class="card" data-arch="{arch}">'
            '<div class="card-head"><h3>{title}</h3>'
            '<div class="legend"><span class="swatch swatch-pr"></span>This PR '
            '<span class="swatch swatch-base"></span>quattro</div></div>'
            '<div class="table-wrap"><table class="phase-table">'
            '<thead><tr><th>Phase</th><th>Comparison</th><th class="num">This PR</th>'
            '<th class="num">quattro</th><th class="num">vs quattro</th></tr></thead>'
            "<tbody>{rows}</tbody></table></div>{note}</section>".format(
                arch=html.escape(sec["arch"], quote=True),
                title=html.escape(sec["title"], quote=True),
                rows="".join(tr_html),
                note=omitted_note,
            )
        )
    return "".join(cards)


def render_diagnostics(
    arches: list[str],
    pr_folders: dict[str, Path | None],
    default_status: dict[str, str],
    failed_jobs: list[tuple[str, str]],
) -> tuple[str, str]:
    """Return (failure_text_html, diagnostics_section_html)."""
    fail_blocks: list[str] = []
    diag_blocks: list[str] = []

    if failed_jobs:
        items = "".join(
            f'<li class="check-fail"><span class="check-mark">✕</span>'
            f'<code>{html.escape(name, quote=True)}</code> ({html.escape(conc, quote=True)})</li>'
            for name, conc in failed_jobs
        )
        fail_blocks.append(f'<div class="diag-block"><h4>Failed jobs</h4><ul class="check-list">{items}</ul></div>')

    for arch in arches:
        folder = pr_folders.get(arch)
        if folder is None:
            continue
        esc_arch = html.escape(arch, quote=True)

        failed_units = read_safe_text(folder, find_latest_matching(folder, "failed-units.txt"))
        if failed_units:
            fail_blocks.append(
                f'<div class="diag-block"><h4>{esc_arch}: Failed systemd units</h4>'
                f'<pre>{html.escape(failed_units, quote=True)}</pre></div>'
            )

        checks_text = read_safe_text(folder, find_latest_matching(folder, "checks"), max_lines=100)
        if checks_text:
            items_list: list[str] = []
            has_fail = False
            for line in checks_text.splitlines():
                ok = line.startswith("ok - ")
                if not ok:
                    has_fail = True
                cls = "check-ok" if ok else "check-fail"
                mark = "✓" if ok else "✕"
                items_list.append(f'<li class="{cls}"><span class="check-mark">{mark}</span>{html.escape(line, quote=True)}</li>')
            block = (
                f'<details class="diag-details"{" open" if has_fail else ""}>'
                f'<summary>{esc_arch}: Post-install checks ({len(items_list)})</summary>'
                f'<ul class="check-list">{"".join(items_list)}</ul></details>'
            )
            diag_blocks.append(block)

        blame_text = read_safe_text(folder, find_latest_matching(folder, "systemd-analyze-blame.txt"), max_lines=20)
        if blame_text:
            diag_blocks.append(
                f'<details class="diag-details"><summary>{esc_arch}: Slowest boot units (systemd-analyze blame)</summary>'
                f'<pre>{html.escape(blame_text, quote=True)}</pre></details>'
            )

        if default_status.get(arch) not in ("", "success", "neutral", "skipped"):
            for log_label, log_path in find_failure_logs(folder):
                log_tail = read_safe_text(folder, log_path, max_lines=40, tail=True)
                if log_tail:
                    fail_blocks.append(
                        f'<details class="diag-details" open><summary>{esc_arch}: {html.escape(log_label, quote=True)} (tail)</summary>'
                        f'<pre>{html.escape(log_tail, quote=True)}</pre></details>'
                    )

    diag_html = ""
    if diag_blocks:
        diag_html = f'<section class="card"><h2>Boot &amp; system checks</h2>{"".join(diag_blocks)}</section>'
    return "".join(fail_blocks), diag_html


def render_html(report: dict) -> str:
    arches: list[str] = report["arches"]
    conclusion: str = report["conclusion"]
    run_url = safe_url(report["run_url"])
    head_sha = re.sub(r"[^0-9a-fA-F]", "", report["head_sha"])[:40]
    short_sha = head_sha[:8] or "unknown"
    arch_status: dict[str, str] = report["arch_status"]
    default_status: dict[str, str] = report["default_status"]
    failed_jobs: list[tuple[str, str]] = report["failed_jobs"]
    summary_rows: list[dict] = report["summary_rows"]
    notes: list[str] = report["notes"]
    phase_sections: list[dict] = report["phase_sections"]
    pr_folders: dict[str, Path | None] = report["pr_folders"]
    base_folders: dict[str, Path | None] = report["base_folders"]

    failures, gallery, omitted_images = collect_screenshots(arches, pr_folders, base_folders)
    fail_text_html, diag_html = render_diagnostics(arches, pr_folders, default_status, failed_jobs)

    run_link = (
        f'<a href="{html.escape(run_url, quote=True)}" target="_blank" rel="noopener noreferrer">Workflow run</a>'
        if run_url else "Workflow run"
    )
    arch_badges = "".join(
        f'<span class="arch-chip"><code>{html.escape(a, quote=True)}</code> {status_pill(arch_status.get(a, ""))}</span>'
        for a in arches
    )

    failure_section = ""
    if failures or fail_text_html:
        fail_cards = "".join(
            '<figure class="shot-card shot-fail">'
            f'<figcaption><span class="tag tag-fail">{html.escape(f["arch"], quote=True)}</span> '
            f'<code>{html.escape(f["label"], quote=True)}</code></figcaption>'
            f'<img src="{f["pr_uri"]}" alt="{html.escape(f["label"], quote=True)}"></figure>'
            for f in failures
        )
        failure_section = (
            '<section class="card card-danger"><h2>Failure evidence</h2>'
            + (f'<div class="shot-grid">{fail_cards}</div>' if fail_cards else "")
            + fail_text_html
            + "</section>"
        )

    if arches:
        th_cells = "".join(
            f'<th class="num"><code>{html.escape(a, quote=True)}</code></th><th class="num">vs quattro</th>'
            for a in arches
        )
        body_rows: list[str] = []
        for row in summary_rows:
            tds = []
            for a in arches:
                val, delta = row["cells"][a]
                cls = delta_class(delta)
                tds.append(f'<td class="num">{html.escape(val, quote=True)}</td>')
                tds.append(f'<td class="num"><span class="{cls}">{html.escape(clean_delta(delta), quote=True)}</span></td>')
            body_rows.append(f'<tr><td class="metric-label">{html.escape(row["label"], quote=True)}</td>{"".join(tds)}</tr>')
        summary_html = (
            '<section class="card"><h2>Timings &amp; size vs quattro</h2>'
            '<div class="table-wrap"><table class="summary-table">'
            f'<thead><tr><th>Metric</th>{th_cells}</tr></thead>'
            f'<tbody>{"".join(body_rows)}</tbody></table></div>'
            + (f'<p class="footnote">{html.escape(" ".join(notes), quote=True)}</p>' if notes else "")
            + "</section>"
        )
    else:
        summary_html = '<section class="card"><p>No completed architecture results for this attempt.</p></section>'

    shots_html = ""
    if gallery:
        has_slider = any(s["base_uri"] for s in gallery)
        arch_filter = ""
        if len(arches) > 1:
            btns = ['<button type="button" class="seg-btn active" data-filter="all">All</button>']
            for a in arches:
                esc_a = html.escape(a, quote=True)
                btns.append(f'<button type="button" class="seg-btn" data-filter="{esc_a}">{esc_a}</button>')
            arch_filter = f'<div class="seg" role="group" aria-label="Architecture filter">{"".join(btns)}</div>'
        mode_toggle = ""
        if has_slider:
            mode_toggle = (
                '<div class="seg" role="group" aria-label="Comparison view">'
                '<button type="button" class="seg-btn active" data-mode="slider">Slider</button>'
                '<button type="button" class="seg-btn" data-mode="side">Side-by-side</button>'
                '<button type="button" class="seg-btn" data-mode="pr">This PR</button>'
                "</div>"
            )
        cards: list[str] = []
        for s in gallery:
            esc_arch = html.escape(s["arch"], quote=True)
            esc_label = html.escape(s["label"], quote=True)
            badge = ""
            if s["identical"]:
                badge = '<span class="tag tag-good">Identical to quattro</span>'
            elif s["base_uri"]:
                badge = '<span class="tag">vs quattro</span>'
            if s["base_uri"]:
                visual = (
                    '<div class="compare-wrap">'
                    '<div class="pane pane-base" style="clip-path: inset(0 50% 0 0);">'
                    '<span class="corner corner-left">quattro</span>'
                    f'<img src="{s["base_uri"]}" alt="{esc_label} (quattro)">'
                    '</div>'
                    '<div class="pane pane-pr">'
                    '<span class="corner corner-right">This PR</span>'
                    f'<img src="{s["pr_uri"]}" alt="{esc_label} (This PR)">'
                    '</div>'
                    '<div class="compare-divider" style="left:50%"></div>'
                    '<input type="range" class="compare-range" min="0" max="100" value="50" '
                    f'aria-label="Compare {esc_label} between quattro and this PR">'
                    '</div>'
                )
            else:
                visual = f'<div class="single-shot"><img src="{s["pr_uri"]}" alt="{esc_label}"></div>'
            cards.append(
                f'<figure class="shot-card" data-arch="{esc_arch}">'
                f'<figcaption><div class="shot-title"><span class="tag">{esc_arch}</span> '
                f'<strong>{esc_label}</strong></div>{badge}</figcaption>'
                f'{visual}</figure>'
            )
        budget_note = (
            f'<p class="footnote">{omitted_images} additional screenshot(s) omitted to stay within the inline HTML budget.</p>'
            if omitted_images else ""
        )
        shots_html = (
            '<section class="card" id="screenshots-section" data-mode="slider">'
            f'<div class="card-head"><h2>Screenshots</h2><div class="controls">{arch_filter}{mode_toggle}</div></div>'
            f'<div class="shot-grid">{"".join(cards)}</div>{budget_note}</section>'
        )

    phases_html = render_phase_cards(phase_sections)

    return f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Install test · {html.escape(short_sha, quote=True)}</title>
<style>
:root {{
  color-scheme: light dark;
  --font-sans: -apple-system, BlinkMacSystemFont, "Segoe UI", "Noto Sans", Helvetica, Arial, sans-serif;
  --font-mono: ui-monospace, SFMono-Regular, "SF Mono", Menlo, Consolas, monospace;
  --bg: #f6f8fa; --card: #ffffff; --subtle: #f6f8fa; --border: #d1d9e0;
  --fg: #1f2328; --muted: #59636e;
  --pass-fg: #1a7f37; --pass-bg: #dafbe1;
  --fail-fg: #d1242f; --fail-bg: #ffebe9;
  --accent: #0969da; --bar-base: #8c959f66;
}}
@media (prefers-color-scheme: dark) {{
  :root {{
    --bg: #010409; --card: #0d1117; --subtle: #151b23; --border: #30363d;
    --fg: #e6edf3; --muted: #8b949e;
    --pass-fg: #3fb950; --pass-bg: #2ea04326;
    --fail-fg: #f85149; --fail-bg: #f8514926;
    --accent: #58a6ff; --bar-base: #6e768180;
  }}
}}
*, *::before, *::after {{ box-sizing: border-box; }}
body {{ margin: 0; padding: 14px; background: var(--bg); color: var(--fg); font: 13.5px/1.45 var(--font-sans); }}
code, pre {{ font-family: var(--font-mono); font-size: 12px; }}
a {{ color: var(--accent); text-decoration: none; }}
a:hover {{ text-decoration: underline; }}
.wrap {{ max-width: 1080px; margin: 0 auto; display: flex; flex-direction: column; gap: 12px; }}
.header {{ display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: 8px; padding: 12px 16px; background: var(--card); border: 1px solid var(--border); border-radius: 8px; }}
.header-left {{ display: flex; align-items: center; gap: 10px; flex-wrap: wrap; }}
.header h1 {{ margin: 0; font-size: 16px; font-weight: 600; }}
.header-meta {{ color: var(--muted); font-size: 12.5px; display: flex; gap: 8px; align-items: center; flex-wrap: wrap; }}
.arch-chip {{ display: inline-flex; align-items: center; gap: 5px; }}
.pill {{ display: inline-block; padding: 1px 8px; border-radius: 999px; font-size: 11.5px; font-weight: 600; }}
.pill-pass {{ color: var(--pass-fg); background: var(--pass-bg); }}
.pill-fail {{ color: var(--fail-fg); background: var(--fail-bg); }}
.pill-neutral {{ color: var(--muted); background: var(--subtle); border: 1px solid var(--border); }}
.card {{ background: var(--card); border: 1px solid var(--border); border-radius: 8px; padding: 14px 16px; }}
.card-danger {{ border-color: var(--fail-fg); }}
.card h2 {{ margin: 0 0 10px; font-size: 14.5px; font-weight: 600; }}
.card h3 {{ margin: 0; font-size: 14px; font-weight: 600; }}
.card-head {{ display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: 8px; margin-bottom: 10px; }}
.controls {{ display: flex; flex-wrap: wrap; gap: 8px; }}
.seg {{ display: inline-flex; border: 1px solid var(--border); border-radius: 6px; overflow: hidden; background: var(--subtle); }}
.seg-btn {{ border: 0; background: transparent; color: var(--muted); padding: 4px 10px; font: 12px/1.2 var(--font-sans); cursor: pointer; }}
.seg-btn.active {{ background: var(--card); color: var(--fg); font-weight: 600; }}
.table-wrap {{ overflow-x: auto; }}
table {{ width: 100%; border-collapse: collapse; font-size: 13px; }}
th, td {{ padding: 6px 10px; border-bottom: 1px solid var(--border); text-align: left; vertical-align: middle; }}
th {{ font-weight: 600; color: var(--muted); background: var(--subtle); font-size: 12px; }}
tr:last-child td {{ border-bottom: 0; }}
.num {{ text-align: right; font-variant-numeric: tabular-nums; white-space: nowrap; }}
.muted {{ color: var(--muted); }}
.metric-label {{ font-weight: 500; }}
.delta-bad {{ color: var(--fail-fg); font-weight: 600; }}
.delta-good {{ color: var(--pass-fg); font-weight: 600; }}
.delta-flat {{ color: var(--muted); }}
.col-name {{ width: 32%; }}
.col-bar {{ width: 34%; min-width: 140px; }}
.step-row td {{ font-size: 12.5px; color: var(--muted); }}
.step-arrow {{ margin-left: 10px; opacity: 0.7; }}
.bars {{ display: flex; flex-direction: column; gap: 3px; }}
.bar {{ height: 7px; border-radius: 3px; min-width: 2px; }}
.bar-pr {{ background: var(--accent); }}
.bar-pr.delta-bad {{ background: var(--fail-fg); }}
.bar-pr.delta-good {{ background: var(--pass-fg); }}
.bar-base {{ background: var(--bar-base); height: 5px; }}
.legend {{ font-size: 12px; color: var(--muted); display: flex; align-items: center; gap: 8px; }}
.swatch {{ display: inline-block; width: 10px; height: 6px; border-radius: 2px; margin-right: 3px; vertical-align: middle; }}
.swatch-pr {{ background: var(--accent); }}
.swatch-base {{ background: var(--bar-base); }}
.tag {{ display: inline-block; padding: 1px 6px; border-radius: 4px; font-size: 11px; background: var(--subtle); border: 1px solid var(--border); color: var(--muted); }}
.tag-good {{ color: var(--pass-fg); background: var(--pass-bg); border-color: transparent; }}
.tag-fail {{ color: var(--fail-fg); background: var(--fail-bg); border-color: transparent; }}
.shot-grid {{ display: grid; grid-template-columns: repeat(auto-fit, minmax(380px, 1fr)); gap: 12px; }}
.shot-card {{ margin: 0; border: 1px solid var(--border); border-radius: 6px; overflow: hidden; background: var(--subtle); }}
.shot-card.hidden {{ display: none; }}
.shot-card figcaption {{ display: flex; align-items: center; justify-content: space-between; gap: 8px; padding: 8px 10px; border-bottom: 1px solid var(--border); background: var(--card); font-size: 12.5px; }}
.shot-title {{ display: flex; align-items: center; gap: 6px; }}
.single-shot img, .shot-fail img, .pane img {{ display: block; width: 100%; height: auto; }}
.compare-wrap {{ position: relative; overflow: hidden; user-select: none; line-height: 0; }}
.compare-wrap .pane img {{ pointer-events: none; }}
.compare-wrap .pane-pr {{ position: relative; }}
.compare-wrap .pane-base {{ position: absolute; inset: 0; z-index: 2; pointer-events: none; }}
.compare-divider {{ position: absolute; top: 0; bottom: 0; z-index: 3; width: 2px; background: #fff; box-shadow: 0 0 4px rgba(0,0,0,0.8); pointer-events: none; transform: translateX(-1px); }}
.compare-range {{ position: absolute; inset: 0; z-index: 4; width: 100%; height: 100%; margin: 0; opacity: 0; cursor: ew-resize; }}
.corner {{ position: absolute; bottom: 8px; padding: 2px 6px; border-radius: 4px; background: rgba(0,0,0,0.68); color: #fff; font: 11px/1.3 var(--font-sans); pointer-events: none; }}
.corner-left {{ left: 8px; }}
.corner-right {{ right: 8px; }}
#screenshots-section[data-mode="side"] .compare-wrap {{ display: grid; grid-template-columns: 1fr 1fr; gap: 2px; background: var(--border); }}
#screenshots-section[data-mode="side"] .pane-base {{ position: relative; inset: auto; z-index: auto; clip-path: none !important; }}
#screenshots-section[data-mode="side"] .compare-divider,
#screenshots-section[data-mode="side"] .compare-range {{ display: none; }}
#screenshots-section[data-mode="pr"] .pane-base,
#screenshots-section[data-mode="pr"] .compare-divider,
#screenshots-section[data-mode="pr"] .compare-range,
#screenshots-section[data-mode="pr"] .corner {{ display: none; }}
.diag-details {{ border: 1px solid var(--border); border-radius: 6px; padding: 8px 10px; margin-top: 8px; background: var(--subtle); }}
.diag-details summary {{ cursor: pointer; font-weight: 500; font-size: 13px; }}
.diag-details pre, .diag-block pre {{ margin: 8px 0 0; padding: 8px 10px; background: var(--card); border: 1px solid var(--border); border-radius: 4px; overflow-x: auto; white-space: pre-wrap; word-break: break-word; }}
.check-list {{ list-style: none; margin: 8px 0 0; padding: 0; display: flex; flex-direction: column; gap: 4px; }}
.check-list li {{ font-size: 12.5px; display: flex; gap: 6px; }}
.check-ok .check-mark {{ color: var(--pass-fg); font-weight: 700; }}
.check-fail .check-mark {{ color: var(--fail-fg); font-weight: 700; }}
.footnote {{ margin: 8px 0 0; color: var(--muted); font-size: 12px; }}
</style>
</head>
<body>
<div class="wrap">
  <header class="header">
    <div class="header-left">
      <h1>Install test</h1>
      {status_pill(conclusion)}
      {arch_badges}
    </div>
    <div class="header-meta">
      {run_link} · <code>{html.escape(short_sha, quote=True)}</code>
    </div>
  </header>
  {failure_section}
  {summary_html}
  {shots_html}
  {phases_html}
  {diag_html}
</div>
<script>
(() => {{
  document.querySelectorAll('.compare-range').forEach((input) => {{
    const wrap = input.closest('.compare-wrap');
    const basePane = wrap.querySelector('.pane-base');
    const divider = wrap.querySelector('.compare-divider');
    const update = () => {{
      const pct = Number(input.value);
      basePane.style.clipPath = 'inset(0 ' + (100 - pct) + '% 0 0)';
      divider.style.left = pct + '%';
    }};
    input.addEventListener('input', update);
  }});
  const sec = document.getElementById('screenshots-section');
  if (sec) {{
    sec.querySelectorAll('[data-mode]').forEach((btn) => {{
      if (btn.tagName !== 'BUTTON') return;
      btn.addEventListener('click', () => {{
        sec.dataset.mode = btn.dataset.mode;
        btn.parentElement.querySelectorAll('.seg-btn').forEach((b) => b.classList.toggle('active', b === btn));
      }});
    }});
    sec.querySelectorAll('[data-filter]').forEach((btn) => {{
      btn.addEventListener('click', () => {{
        const f = btn.dataset.filter;
        btn.parentElement.querySelectorAll('.seg-btn').forEach((b) => b.classList.toggle('active', b === btn));
        sec.querySelectorAll('.shot-card').forEach((card) => {{
          card.classList.toggle('hidden', f !== 'all' && card.dataset.arch !== f);
        }});
      }});
    }});
  }}
}})();
</script>
</body>
</html>
"""
