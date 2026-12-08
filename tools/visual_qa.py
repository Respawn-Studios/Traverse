#!/usr/bin/env python3
"""Reusable Visual QA screenshot harness for Traverse.

Launches the Debug build of Traverse against a disposable fixture directory,
renders deterministic Retina PNG captures for key UI scenes, and writes a
manifest report under `.build/visual-qa/<run-id>/`.
"""
from __future__ import annotations

import argparse
import datetime as dt
import json
import pathlib
import shutil
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
DEFAULT_SCENES = ["this_mac", "local_browser", "dual_pane", "connect_sheet", "settings_general", "properties_window", "batch_rename"]


def debug_app_binary() -> pathlib.Path:
    candidates = [
        ROOT / ".build/xcode/Build/Products/Debug/Traverse.app/Contents/MacOS/Traverse",
        ROOT / ".build/xcode/Build/Products/Debug/Mac Explorer.app/Contents/MacOS/Mac Explorer",
    ]
    for candidate in candidates:
        if candidate.is_file():
            return candidate
    raise FileNotFoundError(
        "Debug app binary not found. Run `python3 -B tools/dev.py build` first."
    )


def create_disposable_fixture(fixture_root: pathlib.Path) -> None:
    projects = fixture_root / "Projects"
    archive = fixture_root / "Archive"
    (projects / "Design Assets").mkdir(parents=True, exist_ok=True)
    (projects / "Source Code").mkdir(parents=True, exist_ok=True)
    (archive / "2026 Releases").mkdir(parents=True, exist_ok=True)
    (projects / "README.md").write_text("# Traverse Visual QA Fixture\n\nSample markdown file.\n")
    (projects / "notes.txt").write_text("Quick plain text fixture for visual QA.\n")
    (projects / "report.pdf").write_bytes(b"%PDF-1.4\n% Traverse QA fixture\n")
    (projects / "script.swift").write_text("import Foundation\nprint(\"Traverse\")\n")
    (projects / "bundle.zip").write_bytes(b"PK\x05\x06" + b"\x00" * 18)
    (archive / "changelog.txt").write_text("v0.6.0 Visual QA fixture\n")
    (archive / "release-notes.md").write_text("## Release Notes\n- Visual QA verified.\n")


def run_capture(scenes: list[str], appearance: str, run_id: str | None) -> int:
    binary = debug_app_binary()
    stamp = run_id or dt.datetime.now().strftime("%Y%m%d-%H%M%S")
    run_dir = ROOT / ".build/visual-qa" / stamp
    fixture_dir = run_dir / "fixture"
    output_dir = run_dir / "captures"
    if run_dir.exists():
        shutil.rmtree(run_dir)
    create_disposable_fixture(fixture_dir)
    output_dir.mkdir(parents=True, exist_ok=True)

    manifest_path = run_dir / "manifest.json"
    manifest_path.write_text(
        json.dumps(
            {
                "outputDirectory": str(output_dir),
                "fixtureRoot": str(fixture_dir),
                "scenes": scenes,
                "appearance": appearance,
            },
            indent=2,
        )
    )

    cmd = [str(binary), "--verify-ui", "--visual-qa-manifest", str(manifest_path)]
    proc = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, timeout=120)
    if proc.returncode != 0:
        sys.stderr.write(proc.stdout)
        sys.stderr.write(proc.stderr)
        return proc.returncode

    report_path = output_dir / "manifest-report.json"
    if not report_path.is_file():
        sys.stderr.write("Visual QA did not produce manifest-report.json\n")
        return 1

    report = json.loads(report_path.read_text())
    print(json.dumps({"runDir": str(run_dir), "report": report}, indent=2))
    return 0 if report.get("ok") else 1


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description="Traverse Visual QA screenshot harness")
    sub = parser.add_subparsers(dest="command", required=True)
    cap = sub.add_parser("capture", help="Capture UI scenes as Retina PNGs")
    cap.add_argument(
        "--scenes",
        default="all",
        help="Comma-separated scene names or 'all' (%s)" % ",".join(DEFAULT_SCENES),
    )
    cap.add_argument("--appearance", choices=["dark", "light", "system"], default="dark")
    cap.add_argument("--run-id", default=None)
    args = parser.parse_args(argv)

    if args.command == "capture":
        scenes = DEFAULT_SCENES if args.scenes == "all" else [s.strip() for s in args.scenes.split(",") if s.strip()]
        return run_capture(scenes, args.appearance, args.run_id)
    return 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
