"""Exact release adapters. Importing this module never loads weights or initializes a GPU."""
import hashlib
import importlib.util
import json
import os
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent
MANIFEST = json.loads((ROOT / "manifest.json").read_text())
DEFAULT_CACHE = ROOT.parents[1] / ".build/provider-models"


def verify_sources(path, hashes):
    for name, expected in hashes.items():
        p = path / name
        if not p.is_file() or hashlib.sha256(p.read_bytes()).hexdigest() != expected:
            raise ValueError(f"Source hash mismatch: {p}")


def snapshot(model, cache=DEFAULT_CACHE):
    spec = MANIFEST["models"][model]
    path = Path(cache) / model / spec["revision"]
    marker = json.loads((path / "audio-router-snapshot.json").read_text())
    if marker["revision"] != spec["revision"] or marker["repo"] != spec["repo"]:
        raise ValueError("Wrong model snapshot")
    verify_sources(path, spec["codeHashes"])
    actual_code = {str(p.relative_to(path)) for p in path.rglob("*.py")}
    if actual_code != set(spec["codeHashes"]):
        raise ValueError("Unreviewed model code; update the pinned source manifest before loading")
    if not list(path.glob("*.safetensors")):
        raise FileNotFoundError("Model weights have not been downloaded")
    return path


def synchronize(device):
    import torch
    if str(device).startswith("mps"):
        torch.mps.synchronize()
    elif str(device).startswith("cuda"):
        torch.cuda.synchronize(device)


class Runtime:
    def __init__(self, model, cache=DEFAULT_CACHE, device="mps", compile_model=False):
        # Offline flags are set before importing Transformers or audited custom code.
        os.environ["HF_HUB_OFFLINE"] = "1"
        os.environ["TRANSFORMERS_OFFLINE"] = "1"
        os.environ["TOKENIZERS_PARALLELISM"] = "false"
        import torch
        if device == "mps" and not torch.backends.mps.is_available():
            raise RuntimeError("MPS unavailable; select --device cpu explicitly (no silent fallback)")
        if compile_model and not model.startswith("d1-"):
            raise ValueError("Compiled profile is available only for d1's release compile API")
        self.model_id, self.device = model, device
        self.dtype = "float32" if device == "cpu" else "bfloat16"
        path = snapshot(model, cache)
        verify_sources(ROOT / "vendor", MANIFEST["vendorHashes"])
        self.path = path
        started = time.perf_counter()
        if model.startswith("d1-"):
            from transformers import AutoModel
            self.model = AutoModel.from_pretrained(str(path), local_files_only=True, trust_remote_code=True,
                                                   use_safetensors=True, dtype=getattr(torch, self.dtype)).to(device).eval()
            self.invoke = self.model.system_one
        elif model == "joey-1":
            # Use Joey's pinned, patched qev serving path and checkpoint readout config.
            if json.loads((path / "readout.json").read_text()).get("readout") != "slot_lm":
                raise ValueError("This pinned Joey adapter expects slot_lm; no pickle head will be loaded")
            sys.path.insert(0, str(ROOT / "vendor"))
            from qev.engine import DecisionEngine
            from qev.schema import SystemOneRequest
            self.model = DecisionEngine(str(path), device=device, dtype=self.dtype)
            def invoke(state, questions):
                response, _ = self.model.decide(SystemOneRequest(state=state, questions=questions))
                return response.model_dump()
            self.invoke = invoke
        elif model == "clef-flash":
            spec = importlib.util.spec_from_file_location("audio_router_clef_release", ROOT / "vendor/clef_release.py")
            module = importlib.util.module_from_spec(spec)
            sys.modules[spec.name] = module
            spec.loader.exec_module(module)
            self.model, processor = module.load_release_model(path, device=device, dtype=getattr(torch, self.dtype),
                                                              local_files_only=True, use_safetensors=True)
            self.invoke = lambda state, questions: module.systemone(self.model, processor,
                                      {"model": model, "state": state, "questions": questions})
        else:
            raise ValueError(f"Unknown provider {model}")
        synchronize(device)
        self.load_ms = (time.perf_counter() - started) * 1000
        self.compile_setup_ms = 0
        if compile_model:
            started = time.perf_counter()
            self.model.compile()
            synchronize(device)
            self.compile_setup_ms = (time.perf_counter() - started) * 1000
        self.provenance = {"model": model, **MANIFEST["models"][model], "device": device, "dtype": self.dtype,
                           "compiled": compile_model, "loadMilliseconds": self.load_ms,
                           "compileSetupMilliseconds": self.compile_setup_ms,
                           "note": "Lazy compilation and runtime autotuning may occur in the cold request."}
        if model == "joey-1":
            self.provenance["qev"] = vars(self.model.info)

    def measured(self, state, questions, media=None):
        import torch
        synchronize(self.device)
        started, cpu = time.perf_counter(), time.process_time()
        with torch.inference_mode():
            if media is None:
                result = self.invoke(state, questions)
            elif self.model_id == "d1-omni-2b":
                result = self.invoke(state, questions, media=media)
            else:
                raise ValueError("This provider does not accept audio")
        synchronize(self.device)
        return result, (time.perf_counter() - started) * 1000, (time.process_time() - cpu) * 1000

    def route(self, context, observed_at):
        from .contracts import route_request, decode_plan
        state, questions = route_request(context)
        raw, elapsed, cpu = self.measured(state, questions)
        return decode_plan(raw, context, self.model_id, observed_at, elapsed), raw, cpu

    def audio(self, samples, rate, observed_at):
        import numpy as np
        from scipy.signal import resample_poly
        from fractions import Fraction
        from .contracts import KINDS, probability
        started = time.perf_counter()
        ratio = Fraction(16000 / rate).limit_denominator(10000)
        pcm = resample_poly(samples, ratio.numerator, ratio.denominator).astype(np.float32) if rate != 16000 else samples
        preprocessing = (time.perf_counter() - started) * 1000
        raw, elapsed, cpu = self.measured(None, {"kind": {"type": "choice", "instructions": "Classify the audible content.",
            "criteria": {"music": "Music, including instrumental music or a singer with accompaniment.",
                         "speech": "Spoken voice without music, such as a podcast or conversation. Speech alone does not prove a call.",
                         "mixed": "Independent spoken voice and music playing together, not a singer performing a song.",
                         "unknown": "Silence, noise, notification tones, or other non-speech non-music sounds."}}},
            media=[{"type": "audio", "audio": pcm, "sampling_rate": 16000}])
        answer = raw["answers"]["kind"]
        if answer["choice"] not in KINDS or set(answer["probabilities"]) != set(KINDS):
            raise ValueError("Unexpected audio classes")
        for value in answer["probabilities"].values():
            probability(value)
        if abs(sum(answer["probabilities"].values()) - 1) > .03:
            raise ValueError("Invalid audio distribution")
        result = {"provider": self.model_id, "kind": answer["choice"], "score": probability(answer["probabilities"][answer["choice"]]),
                  "label": answer["choice"], "observedAt": observed_at, "inferenceMilliseconds": elapsed + preprocessing}
        return result, raw, cpu, preprocessing
