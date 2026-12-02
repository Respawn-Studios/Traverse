#!/usr/bin/env python3
"""Check staging seal or publication boundaries in fresh disposable test processes."""
from __future__ import annotations

import argparse
import json
import subprocess
import sys
import uuid

sys.dont_write_bytecode = True
from dev import ROOT, environment, local_directory, stamp
from verify_recovery_crashes import read_summary


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--storage", choices=("adjacent", "private"), default="adjacent",
                        help="Check adjacent staging or the ordinary same-volume private profile.")
    parser.add_argument("--after-publication", action="store_true",
                        help="Check explicit Verify Output and Undo of one published private Copy.")
    args = parser.parse_args()
    storage, published = args.storage, args.after_publication
    if published and storage != "private":
        parser.error("Checking after publication requires --storage private.")
    run = stamp()
    receipt = local_directory("evidence") / f"staging-process-crash-{run}.json"
    cases: list[dict] = []
    report = {
        "passed": False,
        "storage": storage,
        "cases": cases,
        "scope": ("One generated private Copy worker exits after the exclusive publication rename. Independent processes explicitly inspect, verify, and undo it."
                  if published else "Generated Copy workers exit before or after the durable staging seal. A fresh process inspects those retained stages."),
        "limits": ["Process interruption on generated files", "No application or shared process is stopped",
                   "No automatic cleanup, resumption or rollback"],
    }
    try:
        for boundary in ("after-publication",) if published else ("before-seal", "after-seal"):
            root = local_directory("test-fixtures") / f"staging-crash-{str(uuid.uuid4()).upper()}"
            case: dict = {"boundary": boundary, "fixture": str(root.relative_to(ROOT)), "phases": [], "passed": False}
            cases.append(case)
            summaries: list[dict[str, str]] = []
            phases = (boundary, "inspect", "verify", "undo") if published else (boundary, "inspect")
            for phase in phases:
                env = environment()
                env["MAC_EXPLORER_STAGING_CRASH_ROOT"] = str(root)
                env["MAC_EXPLORER_STAGING_CRASH_PHASE"] = phase
                env["MAC_EXPLORER_STAGING_CRASH_BOUNDARY"] = boundary
                env["MAC_EXPLORER_STAGING_CRASH_STORAGE"] = storage
                log = local_directory("logs") / f"staging-process-{run}-{boundary}-{phase}.log"
                with log.open("xb") as output:
                    result = subprocess.run([sys.executable, str(ROOT / "tools/dev.py"), "test", "--filter", "stagingCrashQualificationWorker"],
                                            cwd=ROOT, env=env, stdout=output, stderr=subprocess.STDOUT,
                                            timeout=300, check=False)
                summary = read_summary(root / ("termination-summary.json" if phase == boundary else f"{phase}-summary.json"))
                summaries.append(summary)
                case["phases"].append({"phase": phase, "wrapperExit": result.returncode,
                                       "log": str(log.relative_to(ROOT)), "worker": summary})
                if phase == boundary:
                    if result.returncode != 1 or summary.get("terminationCode") != "86":
                        raise RuntimeError(f"Worker did not reach requested {boundary} boundary")
                elif result.returncode != 0:
                    raise RuntimeError(f"Fresh inspection failed after {boundary}; see {log}")
                if summary.get("phase") != phase or summary.get("storage") != storage or not summary.get("pid", "").isdigit():
                    raise RuntimeError("Worker phase/process receipt is invalid")
            ended, inspected, *later = summaries
            if len({record["pid"] for record in summaries}) != len(summaries) or any(
                    item.get("recordID") != ended.get("recordID") for item in summaries[1:]):
                raise RuntimeError("The same job was not checked by independent processes")
            if published:
                checks = [inspected] + later
                states = [(observed.get("state"), observed.get("publishedPresent")) for observed in checks]
                if states != [("mutating", "true"), ("committed", "true"), ("undone", "false")] or any(
                        observed.get("expectedRoot") != "true" or observed.get("sourcePresent") != "true"
                        for observed in checks):
                    raise RuntimeError("The cold Copy procedure lost an exact publication or Undo boundary")
                case["passed"] = True
                continue
            expected_seal = "true" if boundary == "after-seal" else "false"
            expected_attention = storage != "private" or boundary != "after-seal"
            if (inspected.get("expectedRoot") != "true"
                    or inspected.get("hasSeal") != expected_seal or inspected.get("canCleanup") != expected_seal
                    or inspected.get("requiresAttention") != str(expected_attention).lower()
                    or inspected.get("attentionCount") != str(int(expected_attention))
                    or inspected.get("payloadPresent") != "true" or inspected.get("sourcePresent") != "true"
                    or inspected.get("publishedPresent") != "false" or inspected.get("trashCount") != "0"):
                raise RuntimeError("Fresh inspection lost the expected staging proof boundary")
            case["passed"] = True
        report["passed"] = True
    except (OSError, ValueError, RuntimeError, subprocess.TimeoutExpired) as error:
        report["failure"] = str(error)
    with receipt.open("x") as output:
        json.dump(report, output, indent=2, sort_keys=True)
        output.write("\n")
    print(f"Staging process qualification {'passed' if report['passed'] else 'FAILED'}: {receipt}")
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
