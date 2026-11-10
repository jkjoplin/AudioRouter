import base64
import copy
import json
import threading
import urllib.error
import urllib.request
import importlib.util
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from http.server import ThreadingHTTPServer
import numpy as np
import pytest
from Tools.listening_providers.contracts import (decode_audio, decode_plan, policy_rejection, probability,
                                                route_request, validate_context, validate_envelope)
from Tools.listening_providers.fixtures import decision_cases
from Tools.listening_providers.runtime import ROOT, MANIFEST, verify_sources
from Tools.listening_providers.server import handler_for
from Tools.listening_providers.benchmark import summarize
from Tools.listening_providers.report import build_report


def context():
    return decision_cases()[0]["context"]


def envelope():
    return {"schemaVersion": 1, "model": "d1-2b", "context": context(),
            "observedAt": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")}


def test_all_shared_contexts_and_pinned_sources_are_valid():
    assert len(decision_cases()) == 128
    for c in decision_cases():
        validate_context(c["context"])
    verify_sources(ROOT / "vendor", MANIFEST["vendorHashes"])
    assert all(len(m["revision"]) == 40 for m in MANIFEST["models"].values())


def test_release_serving_code_imports_without_loading_weights():
    sys.path.insert(0, str(ROOT / "vendor"))
    from qev.engine import DecisionEngine
    from qev.schema import SystemOneRequest
    assert callable(DecisionEngine.decide)
    state, questions = route_request(context())
    request = SystemOneRequest(state=state, questions=questions)
    assert set(request.questions) == {"plan"}
    spec = importlib.util.spec_from_file_location("test_clef_release", ROOT / "vendor/clef_release.py")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    assert callable(module.load_release_model) and callable(module.systemone)


@pytest.mark.parametrize("value", [float("nan"), float("inf"), -.1, 1.1, True, "0.9", None])
def test_invalid_probabilities_rejected(value):
    with pytest.raises(ValueError):
        probability(value)


def test_bad_contexts_and_duplicate_ids_rejected():
    for key, value in [("purpose", "something"), ("audioScore", float("nan")), ("inputActive", 1), ("outputs", [context()["outputs"][0]] * 2)]:
        c = context()
        c[key] = value
        with pytest.raises(ValueError):
            validate_context(c)


def test_raw_unauthorized_choice_is_retained_and_counted():
    c = context()
    _, questions = route_request(c)
    options = questions["plan"]["criteria"]
    choice = "move:dock-usb"
    probs = {k: float(k == choice) for k in options}
    raw = {"answers": {"plan": {"choice": choice, "probabilities": probs}}}
    advice = decode_plan(raw, c, "test", envelope()["observedAt"], 10)
    assert advice["targetUID"] == "dock-usb"
    assert policy_rejection(advice, c) == "invalid_output"
    raw["answers"]["plan"]["choice"] = "suggest:invented"
    with pytest.raises(ValueError):
        decode_plan(raw, c, "test", envelope()["observedAt"], 10)


def test_advice_uses_the_friendly_output_name():
    c = context()
    c["outputs"][0]["name"] = "Desk speakers"
    target = c["outputs"][0]["id"]
    _, questions = route_request(c)
    choice = "suggest:" + target
    raw = {"answers": {"plan": {"choice": choice, "probabilities": {k: float(k == choice) for k in questions["plan"]["criteria"]}}}}
    advice = decode_plan(raw, c, "test", envelope()["observedAt"], 10)
    assert advice["targetUID"] == target
    assert "Desk speakers" in advice["reason"]
    assert target not in advice["reason"]


def test_policy_holds_and_confidence_guard():
    advice = dict(action="suggest", targetUID="klipsch", confidence=.99)
    assert policy_rejection(advice, context()) is None
    assert policy_rejection(dict(advice, confidence=.2), context()) == "low_confidence"
    for flag in ("callActive", "manualHold", "recording"):
        c = context(); c[flag] = True
        assert policy_rejection(advice, c) == "held_by_policy"
    advice["action"] = "move"
    assert policy_rejection(advice, context()) == "automatic_not_authorized"


def test_audio_decode_checks_duration_alignment_and_nonfinite():
    body = dict(model="d1-omni-2b", sampleRate=16000, channels=1, encoding="f32le",
                audio=base64.b64encode(np.zeros(8000, dtype="<f4")).decode())
    pcm, rate = decode_audio(body)
    assert pcm.shape == (8000,) and rate == 16000
    for data in [np.zeros(1, dtype="<f4").tobytes(), np.full(8000, np.nan, dtype="<f4").tobytes(), b"abc"]:
        bad = dict(body, audio=base64.b64encode(data).decode())
        with pytest.raises(ValueError):
            decode_audio(bad)


def test_observation_does_not_become_fresh_on_completion():
    validate_envelope(envelope())
    for timestamp in ("2020-01-01T00:00:00Z", "2099-01-01T00:00:00Z", "2026-10-30", "garbage"):
        with pytest.raises(ValueError):
            validate_envelope(dict(envelope(), observedAt=timestamp))


def test_summary_counts_failures_and_excludes_cold_timing():
    rows = [dict(phase="cold", group="a", prediction=dict(inferenceMilliseconds=999)),
            dict(phase="measured", group="a", correct=True, prediction=dict(inferenceMilliseconds=10, confidence=.95)),
            dict(phase="measured", group="b", correct=False, error="failed")]
    report = summarize(rows)
    assert report["failures"] == 1
    assert report["accuracyIncludingFailures"] == .5
    assert report["inferenceMilliseconds"]["p50"] == 10
    assert report["coverage"]["0.9"]["fraction"] == .5
    assert report["maximumObservedMPSDriverBytes"] is None


def test_audio_fixture_builder_uses_exact_shared_window_lengths(tmp_path, monkeypatch):
    import soundfile as sf
    from Tools.listening_providers import audio_fixtures
    sources = []
    for name, kind in [("vibeace", "music"), ("fishin", "music"), ("libri1", "speech"), ("libri2", "speech"), ("libri3", "speech"), ("robin", "unknown")]:
        sources.append(dict(id=name, file=name + ".wav", kind=kind, url="synthetic-test"))
        sf.write(tmp_path / (name + ".wav"), np.random.default_rng(0).normal(0, .05, 12 * 16000), 16000)
    (tmp_path / "audio-sources.json").write_text(json.dumps(sources))
    monkeypatch.setattr(audio_fixtures, "ROOT", tmp_path)
    audio_fixtures.build_audio(tmp_path)
    rows = json.loads((tmp_path / "manifest.json").read_text())
    assert len(rows) == 72
    for row in rows:
        info = sf.info(row["path"])
        assert info.channels == 1 and info.samplerate == 16000
        assert info.frames == int(16000 * row["windowSeconds"])


def test_empty_report_does_not_invent_results(tmp_path):
    report = build_report(tmp_path)
    assert report["runs"] == {}
    assert "benchmarks are pending" in (tmp_path / "comparison.md").read_text()


def test_apple_aggregate_evidence_is_not_reported_as_a_calibrated_class_probability(tmp_path):
    rows = [dict(type="provenance", provider="apple", suite="audio"),
            dict(type="sample", phase="measured", id="silence", group="silence", windowSeconds=2,
                 expected="unknown", correct=True, endToEndMilliseconds=10,
                 prediction=dict(kind="unknown", score=.01, inferenceMilliseconds=1))]
    (tmp_path / "apple-audio.jsonl").write_text("\n".join(json.dumps(r) for r in rows))
    report = build_report(tmp_path)["runs"]["apple-audio"]
    assert report["ece"] is None
    assert report["byWindow"]["2"]["ece"] is None
    assert "evidence" in report["scoreSemantics"]


def test_loopback_helper_with_fake_model_never_downloads_or_logs_audio():
    class Fake:
        provenance = {"fake": True}
        def route(self, c, observed):
            return dict(provider="d1-2b", action="keep", targetUID=None, confidence=.9,
                        observedAt=observed, inferenceMilliseconds=1, reason="fixture"), {}, 0
    server = ThreadingHTTPServer(("127.0.0.1", 0), handler_for({"d1-2b": Fake()}))
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    url = f"http://127.0.0.1:{server.server_port}/v1/route-advice"
    try:
        body = envelope()
        request = urllib.request.Request(url, json.dumps(body).encode(), {"Content-Type": "application/json"})
        result = json.load(urllib.request.urlopen(request))
        assert result["observedAt"] == body["observedAt"]
        for model, origin, expected in [("clef-flash", None, 503), ("d1-2b", "https://example.com", 403)]:
            headers = {"Content-Type": "application/json"}
            if origin:
                headers["Origin"] = origin
            req = urllib.request.Request(url, json.dumps(dict(body, model=model)).encode(), headers)
            with pytest.raises(urllib.error.HTTPError) as error:
                urllib.request.urlopen(req)
            assert error.value.code == expected
    finally:
        server.shutdown(); server.server_close(); thread.join()


def test_simultaneous_sources_are_serialized_and_overload_stays_bounded():
    class Fake:
        provenance = {"fake": True}
        active = 0
        maximum = 0
        entered = threading.Event()
        release = threading.Event()
        block = False

        def route(self, c, observed):
            self.active += 1
            self.maximum = max(self.maximum, self.active)
            try:
                if self.block:
                    self.entered.set()
                    assert self.release.wait(2)
                else:
                    time.sleep(.03)
                return dict(provider="d1-2b", action="keep", targetUID=None, confidence=.9,
                            observedAt=observed, inferenceMilliseconds=1, reason="fixture"), {}, 0
            finally:
                self.active -= 1

    fake = Fake()

    def exercise(capacity, blocked):
        fake.block = blocked
        fake.entered.clear()
        fake.release.clear()
        server = ThreadingHTTPServer(("127.0.0.1", 0), handler_for({"d1-2b": fake}, max_pending=capacity))
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        url = f"http://127.0.0.1:{server.server_port}/v1/route-advice"

        def post():
            req = urllib.request.Request(url, json.dumps(envelope()).encode(), {"Content-Type": "application/json"})
            return json.load(urllib.request.urlopen(req, timeout=3))

        try:
            with ThreadPoolExecutor(max_workers=3) as pool:
                if blocked:
                    pending = pool.submit(post)
                    assert fake.entered.wait(1)
                    try:
                        with pytest.raises(urllib.error.HTTPError) as error:
                            post()
                        assert error.value.code == 503
                    finally:
                        fake.release.set()
                    assert pending.result()["provider"] == "d1-2b"
                else:
                    assert all(r["provider"] == "d1-2b" for r in pool.map(lambda _: post(), range(3)))
        finally:
            fake.release.set()
            server.shutdown(); server.server_close(); thread.join()

    exercise(5, False)
    exercise(1, True)
    assert fake.maximum == 1
