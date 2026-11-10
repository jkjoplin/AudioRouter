"""Sequential, isolated local benchmarks. Running this module performs real inference."""
import argparse
import hashlib
import json
import os
import platform
import random
import resource
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
import numpy as np
from .contracts import policy_rejection
from .runtime import Runtime, MANIFEST, DEFAULT_CACHE, ROOT


def quantiles(values):
    return {f"p{p}": float(np.percentile(values, p)) for p in (50, 95, 99)} if values else {}


def summarize(rows):
    def maximum_recorded(key):
        values = [r[key] for r in rows if key in r]
        return max(values) if values else None

    measured = [r for r in rows if r.get("phase") == "measured"]
    successful = [r for r in measured if "prediction" in r]
    output = {"attempts": len(measured), "successes": len(successful),
              "failures": len(measured) - len(successful),
              "inferenceMilliseconds": quantiles([r["prediction"]["inferenceMilliseconds"] for r in successful]),
              "cold": [r for r in rows if r.get("phase") == "cold"],
              "maximumObservedRSSBytes": maximum_recorded("rssBytes"),
              "processPeakRSSBytes": maximum_recorded("processPeakRSSBytes"),
              "maximumObservedMPSAllocatedBytes": maximum_recorded("mpsAllocatedBytes"),
              "maximumObservedMPSDriverBytes": maximum_recorded("mpsDriverBytes"),
              "cpuMilliseconds": quantiles([r["cpuMilliseconds"] for r in successful if "cpuMilliseconds" in r])}
    if not measured:
        return output
    correct = lambda r: r.get("correct", False)
    output["accuracyIncludingFailures"] = sum(correct(r) for r in measured) / len(measured)
    output["boundaryRejections"] = sum(bool(r.get("policyRejection")) for r in successful)
    output["confidenceRejections"] = sum(r.get("policyRejection") == "low_confidence" for r in successful)
    output["policyViolations"] = sum(r.get("policyRejection") not in (None, "low_confidence") for r in successful)
    output["coverage"] = {}
    for threshold in (.65, .8, .9, .95):
        accepted = [r for r in successful if r["prediction"].get("confidence", r["prediction"].get("score", 0)) >= threshold and not r.get("policyRejection")]
        output["coverage"][str(threshold)] = {"fraction": len(accepted) / len(measured),
                            "accuracy": sum(correct(r) for r in accepted) / len(accepted) if accepted else None}
    # Calibration remains empirical; these confidence values are not interchangeable across providers.
    calibration = []
    for low in np.arange(0, 1, .1):
        bucket = [r for r in successful if low <= r["prediction"].get("confidence", r["prediction"].get("score", 0)) < low + .1 + (1e-9 if low > .89 else 0)]
        if bucket:
            conf = np.mean([r["prediction"].get("confidence", r["prediction"].get("score", 0)) for r in bucket])
            acc = np.mean([correct(r) for r in bucket])
            calibration.append({"lower": float(low), "count": len(bucket), "meanConfidence": float(conf), "accuracy": float(acc)})
    output["calibrationBins"] = calibration
    output["ece"] = sum(b["count"] * abs(b["meanConfidence"] - b["accuracy"]) for b in calibration) / len(successful) if successful else None
    groups = sorted({r["group"] for r in measured})
    output["byGroup"] = {g: {"attempts": sum(r["group"] == g for r in measured),
                           "correct": sum(r["group"] == g and correct(r) for r in measured)} for g in groups}
    return output


def memory():
    import psutil
    import torch
    peak = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    out = {"rssBytes": psutil.Process().memory_info().rss,
           "processPeakRSSBytes": peak if sys.platform == "darwin" else peak * 1024}
    if torch.backends.mps.is_available():
        out.update(mpsAllocatedBytes=torch.mps.current_allocated_memory(), mpsDriverBytes=torch.mps.driver_allocated_memory())
    return out


def worker(args):
    import torch
    import soundfile as sf
    torch.manual_seed(42)
    np.random.seed(42)
    cases_path = Path(args.cases)
    cases = json.loads(cases_path.read_text())
    if args.limit:
        cases = cases[:args.limit]
    if not cases:
        raise ValueError("No benchmark cases")
    runtime = Runtime(args.model, args.cache, args.device, args.compiled)
    output = Path(args.output)
    output.mkdir(parents=True, exist_ok=True)
    rows = []
    run_info = {"type": "provenance", **runtime.provenance, "python": sys.version, "platform": platform.platform(),
                "torch": torch.__version__, "casesSHA256": hashlib.sha256(cases_path.read_bytes()).hexdigest(),
                "suite": args.suite, "repetitions": args.repetitions, "seed": 42,
                "audioLabelCaveat": "Reference crop labels require human review; scores are exploratory, not production accuracy."}
    import transformers
    run_info["transformers"] = transformers.__version__
    with (output / f"{args.model}-{args.suite}.jsonl").open("w") as stream:
        stream.write(json.dumps(run_info) + "\n")

        def run(case, phase, repetition):
            row = {"type": "sample", "phase": phase, "id": case["id"], "group": case["group"], "repetition": repetition}
            started = time.perf_counter()
            try:
                observed = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
                if args.suite == "decisions":
                    prediction, raw, cpu = runtime.route(case["context"], observed)
                    target = prediction.get("targetUID") if prediction["action"] in ("move", "suggest") else None
                    row["correct"] = {"action": prediction["action"], "targetUID": target} == case["expected"]
                    row["policyRejection"] = policy_rejection(prediction, case["context"])
                else:
                    path = Path(case["path"])
                    if hashlib.sha256(path.read_bytes()).hexdigest() != case["sha256"]:
                        raise ValueError("Audio fixture checksum mismatch")
                    pcm, rate = sf.read(path, dtype="float32")
                    if pcm.ndim != 1:
                        raise ValueError("Audio fixtures must be mono")
                    prediction, raw, cpu, preprocessing = runtime.audio(pcm, rate, observed)
                    row.update(correct=prediction["kind"] == case["kind"], preprocessingMilliseconds=preprocessing,
                               windowSeconds=case["windowSeconds"], expected=case["kind"])
                row.update(prediction=prediction, raw=raw, cpuMilliseconds=cpu)
            except Exception as error:
                row.update(error=f"{type(error).__name__}: {error}", correct=False)
            row.update(endToEndMilliseconds=(time.perf_counter() - started) * 1000, **memory())
            rows.append(row)
            stream.write(json.dumps(row, allow_nan=False) + "\n")
            stream.flush()

        run(cases[0], "cold", 0)
        for i in range(args.warmup):
            run(cases[i % len(cases)], "warmup", i)
        for repetition in range(args.repetitions):
            for case in cases:
                run(case, "measured", repetition)
    report = {"provenance": run_info, **summarize(rows)}
    (output / f"{args.model}-{args.suite}-summary.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps({"model": args.model, "attempts": report["attempts"], "failures": report["failures"],
                      "latency": report["inferenceMilliseconds"]}), flush=True)
    if report["successes"] == 0:
        raise RuntimeError("No successful requests; inspect the failure records")


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--suite", choices=("decisions", "audio"), required=True)
    p.add_argument("--cases", help="Decision fixtures or audio manifest; defaults depend on suite")
    p.add_argument("--output", default=".build/provider-results")
    p.add_argument("--model", choices=MANIFEST["models"])
    p.add_argument("--cache", default=str(DEFAULT_CACHE))
    p.add_argument("--device", choices=("mps", "cpu", "cuda"), default="mps")
    p.add_argument("--repetitions", type=int, default=3)
    p.add_argument("--warmup", type=int, default=3)
    p.add_argument("--limit", type=int, default=0, help="Smoke test only; not a representative benchmark")
    p.add_argument("--compiled", action="store_true", help="Separate d1 compiled run; use a separate output directory")
    p.add_argument("--worker", action="store_true", help=argparse.SUPPRESS)
    p.add_argument("--swift-bin", required=False, help="Built audio-router binary for Apple or rules baseline")
    args = p.parse_args()
    if not 1 <= args.repetitions <= 20 or args.warmup < 0 or args.limit < 0:
        p.error("Invalid run counts")
    if args.model and ((args.suite == "audio") != (args.model == "d1-omni-2b")):
        p.error("Use d1-omni-2b for audio; use d1-2b, joey-1, or clef-flash for decisions")
    if args.compiled and (not args.model or not args.model.startswith("d1-")):
        p.error("A compiled run requires an explicit d1 --model and a separate output directory")
    args.cases = args.cases or str(ROOT / "fixtures/decisions.json" if args.suite == "decisions" else ROOT.parents[1] / ".build/provider-audio/manifest.json")
    if args.worker:
        if not args.model:
            p.error("Worker requires --model")
        worker(args)
        return
    output = Path(args.output)
    output.mkdir(parents=True, exist_ok=True)
    if args.swift_bin:
        command = "assistant-policy-benchmark" if args.suite == "decisions" else "assistant-audio-benchmark"
        baseline = "rules" if args.suite == "decisions" else "apple"
        subprocess.run([args.swift_bin, command, "--manifest", args.cases, "--output", str(output / f"{baseline}-{args.suite}.jsonl"),
                        "--repetitions", str(args.repetitions)], check=True)
    models = [args.model] if args.model else ["d1-omni-2b"] if args.suite == "audio" else ["d1-2b", "joey-1", "clef-flash"]
    failures = []
    for model in models:
        # Each model gets its own process, allowing Metal memory to be released completely.
        command = [sys.executable, "-m", "Tools.listening_providers.benchmark", "--worker", "--suite", args.suite,
                   "--model", model, "--cases", args.cases, "--output", args.output, "--cache", args.cache,
                   "--device", args.device, "--repetitions", str(args.repetitions), "--warmup", str(args.warmup), "--limit", str(args.limit)]
        if args.compiled:
            command.append("--compiled")
        log_path = output / f"{model}-{args.suite}-worker.log"
        with log_path.open("w") as log:
            result = subprocess.run(command, stdout=log, stderr=subprocess.STDOUT)
        print(f"{model} exited {result.returncode}; log: {log_path}", flush=True)
        if result.returncode:
            failures.append(model)
            (output / f"{model}-{args.suite}-failure.json").write_text(json.dumps({"model": model, "exitCode": result.returncode,
                "log": str(log_path), "note": "Load/runtime failure; no fabricated timing. Check worker log."}, indent=2) + "\n")
    if failures:
        raise SystemExit("Failed providers: " + ", ".join(failures))


if __name__ == "__main__":
    main()
