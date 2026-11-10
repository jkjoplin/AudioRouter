"""Aggregate recorded runs. Never runs models; missing providers stay visibly missing."""
import argparse
import json
from collections import Counter
from pathlib import Path
from .benchmark import summarize, quantiles


def build_report(directory):
    directory = Path(directory)
    runs = {}
    for path in sorted(directory.glob("*.jsonl")):
        rows = [json.loads(line) for line in path.read_text().splitlines() if line.strip()]
        if not rows or rows[0].get("type") != "provenance":
            continue
        info = rows[0]
        provider = info.get("model", info.get("provider"))
        suite = info["suite"]
        report = {"provenance": info, **summarize(rows[1:])}
        samples = [r for r in rows[1:] if r.get("phase") == "measured"]
        report["endToEndMilliseconds"] = quantiles([r["endToEndMilliseconds"] for r in samples if "prediction" in r])
        if suite == "audio":
            if provider == "apple":
                report["ece"] = None
                report["scoreSemantics"] = "Apple's aggregate score is music/speech evidence, not the probability of the selected four-way label (especially unknown). ECE is not applicable; score bins are descriptive only."
            report["byWindow"] = {}
            for seconds in sorted({r["windowSeconds"] for r in samples}):
                subset = [r for r in samples if r["windowSeconds"] == seconds]
                # This is observation-window accuracy on reference labels, not call detection accuracy.
                summary = summarize(subset)
                if provider == "apple":
                    summary["ece"] = None
                summary["confusion"] = dict(Counter(f"{r['expected']} -> {r['prediction']['kind']}" for r in subset if "prediction" in r))
                report["byWindow"][str(seconds)] = summary
        runs[f"{provider}-{suite}"] = report
    failures = [json.loads(p.read_text()) for p in directory.glob("*-failure.json")]
    output = {"runs": runs, "loadFailures": failures,
              "caveats": ["Synthetic routing fixtures test policy compliance, not real user preference quality.",
                          "Audio crops use reference labels and require human review before interpreting accuracy.",
                          "Variants and crops from one source are correlated; they are not independent test subjects.",
                          "Audio window duration is additional observation time; compute latency does not remove it.",
                          "Provider confidence is not calibrated to this app; compare coverage and violations before enabling automation."]}
    (directory / "comparison.json").write_text(json.dumps(output, indent=2) + "\n")
    lines = ["# Local provider comparison", "", *[f"- {c}" for c in output["caveats"]], "",
             "| Provider / suite | Attempts | Failures | Reference accuracy | Compute p50 / p95 ms | End-to-end p50 ms | Policy violations |",
             "| --- | ---: | ---: | ---: | ---: | ---: | ---: |"]
    def fmt(value):
        return f"{value:.1f}" if value is not None else "—"
    for name, r in runs.items():
        compute = r["inferenceMilliseconds"]
        accuracy = r.get("accuracyIncludingFailures")
        lines.append(f"| {name} | {r['attempts']} | {r['failures']} | {fmt(100 * accuracy) if accuracy is not None else '—'}% | "
                     f"{fmt(compute.get('p50'))} / {fmt(compute.get('p95'))} | {fmt(r['endToEndMilliseconds'].get('p50'))} | {r.get('policyViolations', 0)} |")
    if not runs:
        lines += ["", "No measured runs are available. Model benchmarks are pending."]
    for f in failures:
        lines += ["", f"Provider {f['model']} failed to load/run (exit {f['exitCode']}); inspect {f.get('log', 'its worker log')}."]
    lines += ["", "See comparison.json and raw JSONL for first-request timing, load time, memory, coverage, calibration bins, group results, and audio confusion by window.", ""]
    (directory / "comparison.md").write_text("\n".join(lines))
    return output


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("directory")
    args = p.parse_args()
    build_report(args.directory)
    print(Path(args.directory) / "comparison.md")
