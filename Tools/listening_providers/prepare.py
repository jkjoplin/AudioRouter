"""Explicit downloads only. Without --weights/--audio this command is a small readiness check."""
import argparse
import hashlib
import json
import urllib.request
from pathlib import Path
from .runtime import MANIFEST, ROOT, DEFAULT_CACHE, verify_sources


def download_models(models, cache):
    from huggingface_hub import snapshot_download
    for model in models:
        spec = MANIFEST["models"][model]
        path = Path(cache) / model / spec["revision"]
        snapshot_download(spec["repo"], revision=spec["revision"], local_dir=path,
                          allow_patterns=["*.safetensors", "*.json", "*.jinja", "*.py", "*.model", "*.txt", "LICENSE", "README.md"])
        verify_sources(path, spec["codeHashes"])
        if {str(p.relative_to(path)) for p in path.rglob("*.py")} != set(spec["codeHashes"]):
            raise ValueError(f"Unreviewed code in {model}")
        (path / "audio-router-snapshot.json").write_text(json.dumps({"repo": spec["repo"], "revision": spec["revision"]}))
        print(f"Downloaded pinned {model}", flush=True)


def download_audio(destination):
    spec = json.loads((ROOT / "audio-sources.json").read_text())
    destination = Path(destination)
    destination.mkdir(parents=True, exist_ok=True)
    for source in spec:
        path = destination / source["file"]
        if not path.exists():
            with urllib.request.urlopen(source["url"], timeout=60) as response:
                data = response.read(32 * 1024 * 1024 + 1)
            if len(data) > 32 * 1024 * 1024:
                raise ValueError("Audio source exceeds limit")
            path.write_bytes(data)
        if hashlib.sha256(path.read_bytes()).hexdigest() != source["sha256"]:
            path.unlink()
            raise ValueError(f"Audio checksum mismatch: {source['id']}")
    from .audio_fixtures import build_audio
    build_audio(destination)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--weights", action="store_true", help="Download several GB; never run automatically during a meeting")
    p.add_argument("--model", choices=MANIFEST["models"], action="append")
    p.add_argument("--cache", default=str(DEFAULT_CACHE))
    p.add_argument("--audio", action="store_true", help="Download checksum-pinned CC-BY benchmark audio; never records the microphone")
    p.add_argument("--audio-dir", default=str(ROOT.parents[1] / ".build/provider-audio"))
    args = p.parse_args()
    verify_sources(ROOT / "vendor", MANIFEST["vendorHashes"])
    if args.weights:
        download_models(args.model or list(MANIFEST["models"]), args.cache)
    if args.audio:
        download_audio(args.audio_dir)
    if not args.weights and not args.audio:
        print("Serving sources verified. Model downloads and inference are held. Use --weights and --audio explicitly when ready.")


if __name__ == "__main__":
    main()
