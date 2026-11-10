# Local providers and benchmark preparation

Status, October 30, 2026: provider integration and silent local benchmarks are complete. All four pinned releases load and run on MPS; 2,304 measured attempts completed without inference/processing failures. See the [results and raw records](benchmarks/2026-10-30/README.md). The user explicitly authorized silent offline testing, superseding the earlier meeting hold. No speaker playback or meeting capture was used, and the installed/running app has not been replaced.

## App behavior

Preferences → Local providers selects audio classification independently from decision comparison. Existing configurations continue to use **Apple Sound Analysis + built-in rules**. Provider errors surface in the assistant; they do not stall Core Audio's render callback. The helper does not start automatically.

Audio choices are Apple or local d1-Omni-2B. Both return music, speech, mixed, or unknown evidence from copied app-output samples. The observation window is configurable from 0.5 to 4 seconds. Apple uses its native streaming classifier; Omni receives bounded mono float PCM over loopback. Neither captures microphone samples. Audio is not saved by the live provider. Losing the helper removes evidence; it does not invent a successful classification or silently switch models.

Decision choices are rules, local d1-2B, local joey-1, and local Clef-flash. **Local decision advice is shadow-only**: it appears in Now, but does not move outputs, pause playback, create remembered rules, or change call state. Fresh recommendations below a threshold or blocked by policy remain visible with a Withheld explanation. Existing deterministic policy retains control. Selecting Omni changes classification evidence used by that policy, so start comparison with automatic saved-choice routing disabled.

Provider advice is checked for observation freshness, matching provider/request time, approved connected outputs, confidence, and policy holds. Manual choices, recordings, call priority, ignored sources, and saved-choice opt-in stay under app control. Microphone *activity metadata* remains a call hint; classifying speech cannot establish a call. Calls still prefer approved headphones then the configured fallback and retain the existing music pause/mute behavior.

There are at most three analyzed sources, two pending advice requests, and one in-flight audio request per source. Discontinuities, engine changes, configuration changes, and cancellation invalidate old work. HTTP requests have a short timeout. Samples and model computation are outside the audio playback path, so inference does not add buffering to playback; a recommendation still needs observation time, processing, and stability before it can become useful.

The wire contract is platform-neutral JSON, with `schemaVersion: 1`, source metadata, user profile, approved output roles/priorities, and stable device identifiers. macOS Core Audio and Apple Sound Analysis remain platform-specific implementations. Windows/Linux capture and routing backends are future work.

## Pinned serving implementations

Exact repositories, commits, licenses, and reviewed source hashes are in `Tools/listening_providers/manifest.json`.

| Provider | Serving implementation | License |
| --- | --- | --- |
| d1-2B | LiquidAI custom `AutoModel.system_one` | LFM Open License 1.0 |
| joey-1 | OneJev `qev` at `81ce62f1597c91e46767d4d02d6ac2e18534fe94` plus Joey's pinned `serve.patch`; checkpoint readout and attention settings | Model card: MIT; qev: Apache-2.0 |
| Clef-flash | Cloudflare's unchanged `joint_schema_model.py`, including the released joint head | Apache-2.0 |
| d1-Omni-2B | LiquidAI custom `system_one`, native waveform media input | LFM Open License 1.0 |

The custom decision heads are retained. No chat-backbone approximation is substituted. Vendored serving code and notices live under `Tools/listening_providers/vendor`; d1's pinned custom code is verified before loading. Downloads include safetensors rather than pickle checkpoints. The Joey adapter requires its `slot_lm` configuration and does not load a pickle head. The helper loads only a completed local snapshot, with offline mode enabled, and never downloads on a request. Pinning source code is provenance, not a comprehensive security audit.

The prepared environment is Python 3.12 with torch 2.15.0 and Transformers 5.22.1; all installed dependencies are frozen in `requirements.lock`. Default inference is MPS bfloat16 on this M4 Max. CPU float32 and CUDA are explicit alternatives. Unsupported operations or load failures are recorded; CPU fallback is not silently enabled. The current MPS results favor Apple classification and deterministic routing for this app's initial fixtures. This environment lock was captured on Apple Silicon macOS.

## Prepare without inference

Run commands from the repository root. These commands create an isolated environment and verify sources; they do not download weights or run a model.

```sh
rtk proxy uv venv --python 3.12 .build/provider-venv
rtk proxy uv pip sync --python .build/provider-venv/bin/python Tools/listening_providers/requirements.lock
rtk proxy .build/provider-venv/bin/python -m Tools.listening_providers.prepare
rtk proxy .build/provider-venv/bin/python -m pytest -q Tools/listening_providers/tests
rtk proxy env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --build-system native --scratch-path .build/xcode
rtk proxy env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build -c release --scratch-path .build/release-xcode
```

## Run silent local benchmarks

These commands download several GB, then use substantial local compute. They do not open audio hardware, play sounds, record the meeting, modify routing settings, or replace the app. Download once, then benchmark each model in its own sequential worker process to release GPU memory between models.

```sh
rtk proxy .build/provider-venv/bin/python -m Tools.listening_providers.prepare --weights --audio
rtk proxy .build/provider-venv/bin/python -m Tools.listening_providers.benchmark --suite decisions --swift-bin .build/release-xcode/out/Products/Release/audio-router
rtk proxy .build/provider-venv/bin/python -m Tools.listening_providers.benchmark --suite audio --swift-bin .build/release-xcode/out/Products/Release/audio-router
rtk proxy .build/provider-venv/bin/python -m Tools.listening_providers.report .build/provider-results
```

Use `--model d1-2b --limit 4 --repetitions 1` for a decision smoke test and `--model d1-omni-2b --limit 4 --repetitions 1` for audio. Smoke results are not representative. For a separate d1 compiled profile, supply `--compiled --model d1-2b --output .build/provider-results-compiled`; compilation setup and the cold request are reported separately. Do not combine compiled/eager results in one directory. A fresh output directory also avoids mixing old runs with new fixtures. Every run includes model revision, dependency versions, fixture hash, dtype, device, load time, and raw predictions. Worker failures have log paths and nonzero exit status.

Once weights are present, start a live helper explicitly:

```sh
rtk proxy .build/provider-venv/bin/python -m Tools.listening_providers.server --model d1-2b --model d1-omni-2b
```

It binds only `127.0.0.1:8766`, rejects browser-origin POSTs, limits request bodies, and serializes model work. Up to five requests may execute/wait in total, with a two-second wait limit; excess requests receive 503. This accommodates simultaneous source polling without an unbounded analysis queue. Waiting never refreshes an observation timestamp and never buffers playback. `/health` lists loaded models and provenance. The app accepts only literal loopback HTTP endpoints and refuses redirects. Start with one decision model; choosing a different model requires launching it in the helper. Loading multiple large models simultaneously increases memory use and is not how the comparative benchmark is run.

Silent integration checks use six simple semantic controls per text release or three simultaneous real Omni requests through loopback:

```sh
rtk proxy .build/provider-venv/bin/python -m Tools.listening_providers.integration_check --model d1-2b
rtk proxy .build/provider-venv/bin/python -m Tools.listening_providers.integration_check --model joey-1
rtk proxy .build/provider-venv/bin/python -m Tools.listening_providers.integration_check --model clef-flash
rtk proxy .build/provider-venv/bin/python -m Tools.listening_providers.integration_check --model d1-omni-2b
```

The default Hugging Face chunk download stalled on this machine; direct HTTP succeeded. If that recurs, prefix the preparation command with `rtk proxy env HF_HUB_DISABLE_XET=1` in place of `rtk proxy`. This is Hugging Face's [documented transfer override](https://huggingface.co/docs/huggingface_hub/package_reference/environment_variables#hfhubdisablexet), not an inference setting.

## What the benchmark measures

- **Routing:** 32 independently specified policy scenarios, four app/profile/output-order variants each, for 128 cases. Manual hold, call priority, recording, browser input, podcasts, music, unknown/mixed content, thresholds, remembered choices, disconnections, unapproved USB outputs, role preferences, priority ties, and an instruction-like app name are included. The production Swift rules are tested against the same expectations. The models receive identical context and options, including unauthorized alternatives. Raw correctness and boundary rejections are separate metrics. These are policy-compliance fixtures, not evidence that the model predicts a user's unspoken preferences.
- **Audio:** the same mono 16 kHz PCM WAV windows go to Apple and Omni at 0.5, 1, and 2 seconds. The checksum-pinned sources contain instrumental music, vocal music, three spoken readers, and bird sounds. Synthetic silence, noise, tones, and controlled speech/music mixes supplement them. Only CC-BY sources are used; attributions are under `Tools/listening_providers/licenses`. No meeting audio is used. Crop labels are based on source identity and need human review, especially near silence and mixed transitions; reported accuracy is exploratory reference accuracy.
- **Timing:** model load, optional compile setup, cold request, discarded warmups, measured repetitions, synchronized compute, preprocessing, and end-to-end fixture processing remain separate. Audio observation-window length is additional time and is never described as compute latency. Apple also records effective window duration and first-result time. Files and fixtures remain identical across providers.
- **Reliability:** errors count in the denominator. Summaries include p50/p95/p99, process peak RSS and observed memory, policy violations, confidence coverage, empirical calibration bins, case groups, and audio confusion by window. Correlated variants/crops are grouped and are not independent real-world samples. No model becomes an automatic routing authority from these fixtures alone.

The initial comparison will answer whether these exact released runtimes load on MPS, which are fast enough at this app's context/window sizes, how often they follow policy, and whether Omni adds useful audio distinctions over Apple's classifier. It will not establish per-tab browser routing, real call identification from microphone audio, or cross-platform audio routing support.
