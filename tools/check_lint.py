"""Validate devecocli check lint --format json independently of its exit code."""
import json
from collections import Counter
from pathlib import Path
import sys


def check_report(report):
    if not isinstance(report, dict) or not isinstance(report.get("issues"), list):
        raise ValueError("Missing lint findings array")
    summary = report.get("summary")
    if not isinstance(summary, dict):
        raise ValueError("Missing lint summary")
    findings = report["issues"]
    counts = Counter()
    for item in findings:
        if not isinstance(item, dict) or item.get("severity") not in ("Error", "Warning", "Suggestion"):
            raise ValueError("Unknown lint finding")
        counts[item["severity"]] += 1
    expected = {"issues": len(findings), "errors": counts["Error"],
                "warnings": counts["Warning"], "suggestions": counts["Suggestion"]}
    for key, value in expected.items():
        if type(summary.get(key)) is not int or summary[key] != value:
            raise ValueError(f"Lint summary mismatch for {key}")
    if counts["Error"]:
        raise ValueError(f"Lint failed with {counts['Error']} error(s)")


def main(path):
    try:
        report = json.loads(path.read_text(encoding="utf-8-sig"))
        if isinstance(report, dict) and isinstance(report.get("issues"), list):
            for issue in report["issues"]:
                if isinstance(issue, dict):
                    print("{file}:{line} {severity} {rule} {message}".format_map(
                        {key: issue.get(key, "?") for key in ("file", "line", "severity", "rule", "message")}))
        check_report(report)
    except (OSError, ValueError) as exc:
        print(f"{path}: {exc}", file=sys.stderr)
        return 1
    print(f"Lint passed. Report: {path}")
    return 0


if __name__ == "__main__":
    sys.exit(main(Path(sys.argv[1])))
