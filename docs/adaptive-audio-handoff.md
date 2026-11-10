# Adaptive audio handoff

Branch: `codex/adaptive-listening-providers`

This branch preserves the working implementation, including the Gather integration and UI groundwork that the assistant builds on. The native app requires macOS; the JSON provider contracts and Python model helper are separate from the Core Audio implementation. Cross-platform capture/routing backends have not been built.

## Current installation — November 10, 2026

**Audio Router 1.2.0 (build 8) is installed and running at `/Applications/audio-router.app`.** It adds the 1.2 interface redesign to 1.1.0. It is Developer ID–signed, notarized, stapled, and accepted by Gatekeeper. The existing settings were preserved. See [release/install verification](releases/1.2.0.md); the [1.1.0 notes](releases/1.1.0.md) cover the adaptive-listening release.

## Implementation and evaluation

- Listening Assistant, output roles/profiles, confidence and stability thresholds, scoped remembered choices, manual holds, undo, call priority, and media pause/mute are implemented.
- Device test-tone startup runs away from the main thread and reports the selected output's failure. Gather credential refresh updates the existing Keychain item instead of deleting it. These fixes still need a real-device retest after the meeting.
- Apple Sound Analysis and local d1-Omni-2B are selectable audio providers. Rules, d1-2B, joey-1, and Clef-flash are selectable decision providers. Local decision advice is shadow-only; deterministic policy controls routing.
- Exact pinned model revisions, source hashes, release-specific serving adapters, a loopback helper, and sequential benchmark tools are checked in. Joey uses the patched OneJev runtime; Clef retains its joint head.
- Validation on the development Mac: **81 Swift tests and 21 Python helper tests pass**; release build and staged Developer ID signature verification pass. All four models loaded and ran on MPS. Text semantic controls and the real Omni three-request loopback burst pass.
- **The requested silent benchmarks are complete:** 2,304 measured attempts, zero inference/processing failures. [Results, environment, and compressed raw records](benchmarks/2026-10-30/README.md) are checked in. Apple + rules remain the recommended defaults under the initial contract. Model agreement with the detailed routing policy was insufficient for automatic control.
- The user subsequently authorized silent offline downloads and inference, superseding the earlier meeting hold. Keep speaker playback and test tones out of these sessions. No meeting audio was recorded, output volume changed, or live app replaced for these runs.
- The production install supersedes the earlier staged alpha. Generated bundles, build caches, model weights, private settings backups, and test logs remain outside Git. Rebuild on another computer; release packaging resolves the active SwiftPM build system's output directory.

## Resume on another Mac

```sh
rtk git clone --branch codex/adaptive-listening-providers git@github.com:jkjoplin/audio-router.git
```

In an existing clone, fetch `origin` and check out `codex/adaptive-listening-providers`. Run the following from that repository root. The development machine uses Xcode **27.1 (27A9275)**; `Package.swift` requires Swift tools **6.3**. Full Xcode must have completed its first-launch/license setup.

```sh
rtk proxy env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --build-system native --scratch-path .build/xcode
rtk proxy env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build -c release --scratch-path .build/release-xcode
rtk proxy uv venv --python 3.12 .build/provider-venv
rtk proxy uv pip sync --python .build/provider-venv/bin/python Tools/listening_providers/requirements.lock
rtk proxy .build/provider-venv/bin/python -m Tools.listening_providers.prepare
rtk proxy .build/provider-venv/bin/python -m pytest -q Tools/listening_providers/tests
```

`rtk` and `uv` are development tools, not app dependencies. Build products can have different paths across SwiftPM build systems; the verified release path here is `.build/release-xcode/out/Products/Release/audio-router`.

User settings, device approvals, output UIDs, Gather credentials, signing identities, and macOS capture permissions are machine-specific and are not in this branch. Configure the new machine's outputs and permissions normally. Local models require the explicit helper; the app does not download or launch it automatically.

## Next work

1. Read the [completed comparison](benchmarks/2026-10-30/README.md). To reproduce on another Mac, follow [silent execution instructions](local-providers.md#run-silent-local-benchmarks), download the pinned weights/audio there, and keep eager/compiled runs separate. The direct HTTP download override is documented if Hugging Face's default transfer stalls.
2. Review short crop labels and use new held-out material before generalizing quality. For useful model work, evaluate semantic evidence/intent upstream of deterministic policy. Keep low-confidence/blocked advice visible in shadow mode. The helper has a bounded wait for normal concurrent polling; larger live streaming workloads remain to qualify.
3. The production package is installed and its silent checks passed. At a suitable quiet time, retest the reported Test sound failure on the ASUS display output and music suppression during a real meeting. Keep a manual call fallback available while qualifying Gather.
4. Test headphone connect/disconnect, manual overrides, recording holds, and restoration on real devices. Whole Chrome output is one stream; per-tab identity/routing and non-macOS audio backends are not implemented.

Full behavior: [Listening Assistant](listening-assistant.md). Provider setup and benchmark interpretation: [Local providers](local-providers.md). Research and pinned checkpoint context: [Decision model research](decision-model-research.md).
