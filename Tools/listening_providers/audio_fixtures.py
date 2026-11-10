"""Build identical 16 kHz mono WAVs for Apple and Omni; never opens audio hardware."""
import hashlib
import json
from pathlib import Path
import numpy as np
import soundfile as sf
from scipy.signal import resample_poly
from fractions import Fraction
from .runtime import ROOT


def unit_rms(x):
    return x / max(float(np.sqrt(np.mean(x * x))), 1e-6)


def build_audio(destination):
    destination = Path(destination)
    sources = json.loads((ROOT / "audio-sources.json").read_text())
    rate = 16000
    clips = {}
    for s in sources:
        data, sr = sf.read(destination / s["file"], dtype="float32", always_2d=True)
        data = data.mean(axis=1)
        ratio = Fraction(rate, sr)
        clips[s["id"]] = resample_poly(data, ratio.numerator, ratio.denominator).astype(np.float32)
    rows = []
    out = destination / "windows"
    out.mkdir(exist_ok=True)

    def add(name, group, kind, pcm, seconds, reference):
        pcm = np.asarray(pcm, dtype=np.float32)
        peak = float(np.max(np.abs(pcm)))
        if peak > .95:
            pcm = pcm * (.95 / peak)
        path = out / f"{name}.wav"
        sf.write(path, pcm, rate, subtype="PCM_16")
        rows.append({"id": name, "group": group, "path": str(path.resolve()), "kind": kind,
                     "windowSeconds": seconds, "sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
                     "reference": reference, "labelStatus": "reference label; crop requires human review" if kind != "unknown" else "synthetic or non-speech reference"})

    for seconds in (.5, 1, 2):
        n = int(seconds * rate)
        for s in sources:
            for offset in (2, 6, 10):
                pcm = clips[s["id"]][offset * rate:offset * rate + n]
                if len(pcm) != n:
                    continue
                add(f"{s['id']}-{offset}-{seconds}", s["id"], s["kind"], pcm, seconds, s["url"])
        speech = unit_rms(clips["libri1"][2 * rate:2 * rate + n])
        music = unit_rms(clips["vibeace"][6 * rate:6 * rate + n])
        for snr in (-6, 0, 6):
            mixed = .1 * (speech * (10 ** (snr / 20)) + music)
            add(f"mixed-{snr}-{seconds}", "mixed-libri1-vibeace", "mixed", mixed, seconds,
                f"libri1 + vibeace; speech/music RMS ratio {snr} dB")
        rng = np.random.default_rng(42)
        for name, pcm in [("silence", np.zeros(n)), ("noise", rng.normal(0, .03, n)),
                          ("tone", .1 * np.sin(2 * np.pi * 880 * np.arange(n) / rate))]:
            add(f"{name}-{seconds}", name, "unknown", pcm, seconds, "deterministic synthetic")
    (destination / "manifest.json").write_text(json.dumps(rows, indent=2) + "\n")
    print(f"Prepared {len(rows)} offline windows; review crop labels before interpreting accuracy.")
