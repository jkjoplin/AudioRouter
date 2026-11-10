# Adaptive audio: providers and platform backends

Status: proposed next iteration. The implemented macOS alpha uses Apple's Sound Analysis classifier and a deterministic policy. The providers, alternate models, learned preferences, and Windows/Linux backends described below are not implemented. This design does not alter the running application.

The broader [October 30 model research](decision-model-research.md) updates the first experiments: compare d1-2B and joey-1 for compact local decisions, Clef-flash as a reference, and d1-Omni-2B for direct audio input. Some newer decision models can accept audio; separate interfaces describe responsibilities, not a requirement to load a different neural model for each.

## Product goal

Route audio according to intent with minimal intervention: music on approved speakers, calls on approved headphones with a built-in fallback, and reviewable suggestions for ambiguous sources. Offer provider choices under Advanced while keeping a useful local default. The device role/profile model should transfer across machines; raw endpoint identifiers and application identifiers remain platform-specific.

## Is the current classifier enough?

Apple's built-in classifier is a credible baseline for broad sound events. It is optimized for local execution and has configurable observation windows. We have verified that it executes on synthetic audio, but have not measured music/speech/mixed accuracy, routing mistakes, battery use, or first-decision latency on representative playback.

Recognizing speech does not establish that a call is happening. Music with vocals, spoken videos, dictation, and a meeting can overlap acoustically. Conversely, a muted or silent meeting is still a meeting. Conversation occupancy, source identity, user confirmation, and input-activity metadata remain important even with a better audio model.

Current implementation timing includes a two-second analysis window, one-second polling, and a three-second stability requirement for content-driven actions. Their combined effect must be measured; inference execution time alone does not describe responsiveness. Known app purposes can already supply evidence without waiting for a content classification. Reliable call events should gain an event-driven fast path; uncertain input activity still needs confirmation or a configurable debounce.

Audio playback and inference remain independent. Copy bounded samples to analysis workers; never await a model, HTTP response, or classification window in the render callback. Faster decisions do not require adding audio playback buffering. Identifying an unfamiliar sound before enough of it has occurred is not possible; preconfigured app rules can choose an initial route before classification.

## Provider boundaries

| Interface | Responsibility | Example implementations |
| --- | --- | --- |
| Context provider | Emit timestamped app, input-use, conversation, device, and user-action evidence | Native process activity; Gather; Discord; optional browser companion |
| Audio classifier | Consume copied app-output samples; emit labels and raw model scores | Apple Sound Analysis; a portable acoustic classifier; speech-presence detector |
| Preference advisor | Rank approved output roles/devices or recommend asking, with reasons | Existing rules; later a small locally trained ranking model; optional local/hosted assistant |
| Routing policy | Resolve evidence, profile intent, ownership, recording state, and explicit choices into an allowed action | Shared policy and session state machine |
| Platform backend | Execute supported device, stream, mute, and output operations and report verified results | Core Audio; Windows audio APIs; PipeWire/WirePlumber |

An advisor proposes actions; the routing policy checks them and the platform backend executes them. Providers cannot write hardware state directly. Models cannot override an excluded output, a recording hold, or the user's current manual choice.

Classifier results need source/session identity, provider and model version, audio time range, observation time, completion time, labels, raw scores, and health. Timestamp the sampled audio, not just the completion callback. Reject results from an old process, route, device generation, or expired observation.

Provider descriptions should declare task capability, local/remote execution, required sample format, observation window, resource budget, cancellation support, and supported platforms. A speech detector must not be presented as a music/call classifier. A text-only model cannot accept PCM samples without a separate audio front end.

Scores from different models are not interchangeable. Keep classifier scores separate from the estimated suitability of a routing action. Calibrate each provider against evaluation data; present provenance and uncertainty. Apply bounded queues, deadlines, and cancellation outside the audio callback. A provider failure keeps the existing route and surfaces its health; confirmed call priority and manual control remain usable.

## Candidate implementations

1. **Apple Sound Analysis:** retain as the macOS default and benchmark shorter supported windows. Test accuracy and oscillation before reducing stability guards.
2. **Portable acoustic classifier:** evaluate YAMNet as a baseline for music/speech/mixed evidence. Its MobileNet-based model predicts AudioSet events. Validate licensing, model conversion, streaming behavior, and packaged-runtime support before selecting ONNX Runtime or LiteRT; an arbitrary model file is not automatically compatible.
3. **Silero VAD:** optional early speech-presence signal on app-output audio. The project publishes fast ONNX inference results, but those timings are not measurements of this app. It cannot independently decide whether speech is a call, or whether music should use speakers.
4. **Local preference learning:** start with saved choices; later evaluate a small ranking model trained from opt-in accept/reject/undo events and context features. This targets the user's output preference rather than asking an acoustic model to infer intent. Preserve explicit rules and a cold-start fallback.
5. **System One decision advisor:** Cloudflare Clef/Clef-flash and TypeSafe Jev take contextual state plus typed questions and return probabilities over allowed answers. Clef-flash is a 9B model with Apache-2.0 weights; Clef is 27B. Their Workers AI endpoint is hosted, but the open weights permit a local prototype. These models do not replace the PCM acoustic classifier: feed them source identity, audio evidence, device capabilities, profiles, and user intent. The reference Clef-flash implementation includes a custom joint schema head and was tested with PyTorch/Transformers on an H200; local Mac performance and compatibility need validation. Loading the Qwen backbone alone into a chat runtime would not reproduce the decision model. A local service is a practical first adapter, with native packaging considered after a benchmark. Jev/Workers AI can be optional hosted adapters behind the same typed decision interface. Keep hosted paths opt-in and outside urgent call handling.

For a decision advisor, restrict available actions to `keep`, `suggest`, and `move`; restrict device choices to currently available, approved endpoints. Ask separately whether evidence supports call handling and whether a user prompt is appropriate. Check its result against deterministic ownership and call rules before acting. Typed output prevents malformed choices, not incorrect reasoning. A decision model does not supply free-form explanations; derive UI reasons from evidence and structured reason codes. Its probability calibration still needs validation on this task.

Advanced settings should choose providers by task, not expose a single interchangeable "AI model" dropdown. Useful controls include Audio detection: Automatic / selected local provider; Use for: suggestions / approved automatic choices; Responsiveness and stability; Resource budget; and explicit data permissions for external providers. Show unsupported capabilities, model-download size, health, and the active fallback. Default users should not need to select an engine.

## Cross-platform shape

Keep a portable event schema, device-role model, preference store, decision contract, and conformance scenarios. Each platform supplies app identity, stable endpoint identity, physical-device grouping where reliable, readiness, transport/role hints, available operations, and permission state. Never substitute a temporary process ID or display name for stable identity. Treat Bluetooth profile endpoints and docks as device-mapping problems rather than assuming transport determines purpose.

The current project is a SwiftUI macOS executable with Core Audio throughout its routing engine. Supporting other platforms needs native backends. A shared UI framework alone cannot supply per-app capture, source silencing, stream moves, or correct restoration ownership.

| Platform | Starting point | Gate before claiming support |
| --- | --- | --- |
| macOS | Preserve the current Core Audio process-tap backend and SwiftUI app | Validate calls, capture permissions, hotplug, Bluetooth transitions, and recording ownership |
| Windows | Native audio-session/device adapter and process-loopback capture where supported | Separately prove live rerouting and original-source suppression; process capture alone does not redirect playback. Avoid depending silently on undocumented policy interfaces. Investigate a virtual-device approach if required. |
| Linux | PipeWire graph and WirePlumber linking policy | Prove stream moves, monitor capture, session-manager ownership, and hotplug on the supported distro/session combinations |

If the platform prototypes succeed, a Rust core is a reasonable candidate for shared policy, provider scheduling, persistence, and inference bindings. Retain native audio backends behind a narrow ABI or local IPC contract. A Tauri desktop UI can then be evaluated against keeping native UIs. Neither Rust nor Tauri is selected or implemented by this proposal; preserve the functioning macOS path while proving the boundaries.

## Evaluation and implementation order

1. Extract the classifier and context-provider contracts around the current implementation, preserving existing behavior. Add event replay and a shadow mode in which another provider can propose decisions without moving audio.
2. Build an opt-in benchmark from user-selected local fixtures and synthetic event traces. Do not record meetings, save raw audio, or upload audio as a side effect of evaluation. Include vocal/instrumental music, podcasts, videos with background music, mixed browser tabs, notification sounds, silence, and app/input transitions.
3. Compare Apple against a portable/direct-audio candidate, and compare rule-only routing against rules plus a compact advisor on identical contextual traces. Use the research shortlist above rather than treating Clef-flash as the automatic first choice. Measure first useful result, first stable action, p50/p95 inference and action latency, unknown/mixed outcomes, false moves, route oscillation, CPU, memory, and energy over sustained use with up to three sources. Separate cold-start costs, observation-window duration, inference time, and policy waits. Vendor GPU timings are not local app measurements; no latency or accuracy target is a measured app result yet.
4. Replay real routing situations: overlapping calls, muted calls, degraded Gather/Discord health, disconnect/reconnect, manual output changes, recording holds, and provider timeout/crash. Measure unwanted routing changes per playback session as well as label accuracy.
5. Expose the alternate provider after it passes evaluation. Add per-provider calibration and persistence/migration tests before automatic selection. Test transitions back to the default provider without duplicate capture or stale results.
6. Prove Windows and Linux capability slices on actual target systems before a shared-core/UI migration. Publish an honest capability matrix and degrade explicitly where a platform cannot perform an operation.

## Primary references

- [Apple: built-in Sound Analysis classification, observation windows, and local execution](https://developer.apple.com/videos/play/wwdc2021/10036/)
- [TensorFlow: YAMNet sound classification](https://www.tensorflow.org/hub/tutorials/yamnet)
- [Silero VAD: supported tasks, runtime options, and published performance](https://github.com/snakers4/silero-vad)
- [ONNX Runtime: local inference](https://onnxruntime.ai/inference)
- [Cloudflare: Workers AI uses hosted inference even during local development](https://developers.cloudflare.com/workers-ai/get-started/workers-wrangler/)
- [Cloudflare: Clef/Clef-flash release, open weights, typed API, and published GPU benchmarks](https://developers.cloudflare.com/changelog/post/2026-10-01-clef-workers-ai/)
- [Clef-flash model card: architecture, license, and reference inference environment](https://huggingface.co/Cloudflare/clef-flash/blob/main/README.md)
- [TypeSafe: Jev and System One decisions](https://typesafe.ai/blog/introducing-system-one-models-and-jev)
- [Microsoft: application process-loopback capture sample and supported builds](https://learn.microsoft.com/en-us/samples/microsoft/windows-classic-samples/applicationloopbackaudio-sample/)
- [WirePlumber: stream linking and runtime target changes](https://pipewire.pages.freedesktop.org/wireplumber/policies/linking.html)
