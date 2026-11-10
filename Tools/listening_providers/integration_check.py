"""Silent release controls and real loopback checks. Loads weights; never plays or captures audio."""
import argparse
import base64
import json
import math
import threading
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from http.server import ThreadingHTTPServer
from pathlib import Path
from .runtime import Runtime, MANIFEST, DEFAULT_CACHE, ROOT


def controls(runtime):
    criteria = {"billing": "Charges, refunds, and invoices", "shipping": "Delivery and missing parcels",
                "technical": "Login failures and software errors"}
    cases = [("A duplicate charge appears on my invoice. Please refund it.", "billing"),
             ("My parcel has not arrived. Where is my shipment?", "shipping"),
             ("The app crashes when I try to log in. I need help fixing this error.", "technical")]
    rows = []
    for state, expected in cases:
        for reverse in (False, True):
            options = dict(reversed(list(criteria.items()))) if reverse else criteria
            raw, _, _ = runtime.measured(state, {"team": {"type": "choice", "instructions": "Which team should handle this message?", "criteria": options}})
            rows.append({"state": state, "criteria": options, "expected": expected,
                         "correct": raw["answers"]["team"]["choice"] == expected, "raw": raw})
    return {"check": "semantic controls with reversed option order; not a quality benchmark", "rows": rows,
            "passed": all(r["correct"] for r in rows)}


def burst(runtime, manifest):
    import soundfile as sf
    import numpy as np
    from .server import handler_for
    cases = json.loads(Path(manifest).read_text())
    selected = [next(c for c in cases if c["kind"] == kind and c["windowSeconds"] == 2) for kind in ("music", "speech", "mixed")]
    server = ThreadingHTTPServer(("127.0.0.1", 0), handler_for({runtime.model_id: runtime}))
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()

    def post(case):
        pcm, rate = sf.read(case["path"], dtype="float32")
        observed = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        body = {"schemaVersion": 1, "model": runtime.model_id, "observedAt": observed,
                "sampleRate": rate, "channels": 1, "encoding": "f32le",
                "audio": base64.b64encode(np.asarray(pcm, dtype="<f4").tobytes()).decode()}
        request = urllib.request.Request(f"http://127.0.0.1:{server.server_port}/v1/audio-classify",
                                         json.dumps(body).encode(), {"Content-Type": "application/json"})
        with urllib.request.urlopen(request, timeout=4) as response:
            result = json.load(response)
            passed = (response.status == 200 and result["provider"] == runtime.model_id
                      and result["observedAt"] == observed and result["kind"] in ("music", "speech", "mixed", "unknown")
                      and math.isfinite(result["score"]) and 0 <= result["score"] <= 1)
            return {"fixture": case["id"], "httpStatus": response.status, "passed": passed, "response": result}

    try:
        with ThreadPoolExecutor(max_workers=3) as pool:
            rows = list(pool.map(post, selected))
        return {"check": "three simultaneous real-model audio requests through loopback; no playback", "rows": rows,
                "passed": all(r["passed"] for r in rows)}
    finally:
        server.shutdown(); server.server_close(); thread.join()


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--model", choices=MANIFEST["models"], required=True)
    p.add_argument("--cache", default=str(DEFAULT_CACHE))
    p.add_argument("--device", choices=("mps", "cpu", "cuda"), default="mps")
    p.add_argument("--audio-manifest", default=str(ROOT.parents[1] / ".build/provider-audio/manifest.json"))
    p.add_argument("--output", default=".build/provider-integration")
    args = p.parse_args()
    runtime = Runtime(args.model, args.cache, args.device)
    result = burst(runtime, args.audio_manifest) if args.model == "d1-omni-2b" else controls(runtime)
    result["provenance"] = runtime.provenance
    destination = Path(args.output)
    destination.mkdir(parents=True, exist_ok=True)
    (destination / f"{args.model}.json").write_text(json.dumps(result, indent=2) + "\n")
    print(args.model, "PASS" if result["passed"] else "FAIL", result["check"], flush=True)
    if not result["passed"]:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
