# Local provider results — October 30, 2026

**Keep Apple Sound Analysis and built-in routing rules as the defaults.** All four requested model releases load and run locally on this M4 Max, but none justified replacing the routing policy under the initial task contract. Apple also performed better than Omni on this small, short-window audio corpus. Local decision providers remain useful as visible shadow experiments; they do not control outputs.

These were silent, offline runs: no speaker playback, test tones, microphone capture, or meeting recording. The installed/running app was not replaced. Hardware: Apple M4 Max, 48 GiB unified memory, 16 CPU cores, macOS 26.7.1. Model inference used MPS bfloat16, Python 3.12.12, torch 2.15.0, and Transformers 5.22.1.

## Routing policy

The same 32 hand-specified scenarios, four surface/order variants each, were run three times: **128 cases and 384 measured requests per profile**. Agreement means the correct action and target device under the explicit policy, not a prediction of a user's unspoken preferences.

| Provider/profile | Policy agreement | Warm compute p50 / p95 | Policy violations / 384 | Largest observed MPS driver allocation |
| --- | ---: | ---: | ---: | ---: |
| Built-in rules | 100% | about 0.001 / 0.002 ms | 0 | Not applicable |
| d1-2B, eager | 37.5% | 208 / 216 ms | 198 | 5.40 GiB |
| d1-2B, compiled | 35.9% | 179 / 185 ms | 207 | 5.39 GiB |
| joey-1 | 12.5% | 292 / 306 ms | 324 | 6.52 GiB |
| Clef-flash | 57.0% | 1,095 / 1,239 ms | 30 | 18.80 GiB |

Simply keeping the current output would match **56.25%** of these cases. Clef's 57.0% is only slightly above that baseline: it chose keep on 339/384 requests and never chose suggest. Its lower violation count does not establish useful preference handling. d1 and Joey frequently proposed the wrong output, movement without matching authorization, or changes while policy held the output.

Low model confidence is recorded separately from a policy violation. At a 0.65 score cutoff, policy-eligible coverage was 0% for d1, 2.3% for Joey, and 71.9% for Clef; Clef's accepted subset still matched only 68.5%. A high score is not enough to authorize a change. The app now displays withheld shadow advice with its reason instead of hiding a valid low-confidence response.

Compiling d1 improved median compute by roughly 14%, with an 11.2-second first benchmark request after load/compile setup. It did not improve agreement. The raw data retains the slight output differences between eager and compiled bfloat16 execution.

## Audio classification

Both providers received the **same 64 mono WAV windows**, repeated three times for 192 measured attempts each. Sources cover instrumental/vocal music, three spoken readers, bird sounds, synthetic noise/silence/tones, and controlled speech/music mixes. Labels are source-derived references; short crops have not been independently audited by listening.

| Provider | Reference-label agreement | Warm compute p50 / p95 | End-to-end fixture processing p50 |
| --- | ---: | ---: | ---: |
| Apple Sound Analysis | 90.6% | 9.5 / 11.1 ms | 35.7 ms |
| d1-Omni-2B | 81.3% | 54.1 / 60.0 ms | 55.0 ms |

Apple's compute excludes request construction; end-to-end includes file verification/loading and request setup. Omni's compute includes its resampling/preprocessing. Neither timing includes the time needed to collect the observation window, the app's polling/stability interval, an HTTP round trip, or a hardware output change.

| Observation window | Unique clips | Apple reference agreement | Omni reference agreement |
| --- | ---: | ---: | ---: |
| 0.5 seconds | 22 | 81.8% | 77.3% |
| 1 second | 21 | 90.5% | 81.0% |
| 2 seconds | 21 | 100% | 85.7% |

Apple's mismatches were confined to the shorter windows, including a tone and silence classified as music. Omni missed several short speech samples and the synthetic mixed-content examples; at two seconds it labeled the three speech/music mixes as music. These are useful regression cases, not general accuracy estimates. Omni's largest observed PyTorch MPS driver allocation was 6.07 GiB; Apple's Core ML memory was not instrumented.

Apple's aggregate score is music/speech evidence, including when the chosen label is unknown. It is not a normalized probability of the selected four-way label. Apple's ECE is therefore marked not applicable in the summaries; its score buckets are descriptive. Provider score thresholds require separate validation and cannot be treated as interchangeable probabilities.

## Checks and limits

There were **2,304 measured attempts with zero inference/processing failures**, across five routing profiles and two audio providers. That does not mean every recommendation was correct or eligible. All three text models also passed six simple semantic control queries with reversed option order. The real Omni helper served three simultaneous audio requests successfully through loopback, exercising the bounded request wait. Raw controls are under [integration](integration).

The benchmark revealed and prompted fixes for withheld-advice visibility and normal concurrent helper traffic. The helper now permits one executing request plus a bounded number waiting, up to five total; model work stays serialized, waiting is limited, and observation times are preserved. Playback is independent of this analysis queue.

Validation after those fixes: 81 Swift tests, 21 Python helper tests, release build, and staged signature verification pass. Physical Test sound, Gather credential recovery, device routing, and real call acceptance still need a suitable quiet test session. No live call/audio configuration was changed for this work.

These are development fixtures with correlated variants and repeated crops. The prompt was not exhaustively tuned, and no quantized/MLX variants were evaluated. A diagnostic moving policy text into question instructions performed worse on eight selected d1 cases and was not adopted; it is retained in [prompt-placement-diagnostic.json](prompt-placement-diagnostic.json). These results describe the initial app contract and this local runtime stack, not a general ranking of the models.

The desktop workload was not controlled, and weight downloads overlapped some earlier runs. Cold records mean the first benchmark request in a fresh process, not a cold machine/filesystem cache; some release loaders perform self-checks during loading. Joey and Clef used their reference PyTorch convolution/linear-attention implementations on MPS. CUDA-optimized vendor timings are a different setup. See [environment.json](environment.json) for the exact recorded conditions and source hashes.

## Reproduce and inspect

- [Provider setup and run commands](../../local-providers.md)
- [Eager summaries, group results, coverage, and confusion by window](eager-comparison.json)
- [Compiled d1 summary](compiled-comparison.json)
- [Compressed raw JSONL](raw), separated by eager/compiled profile; decode with Python's `gzip.open` or gunzip
- [Portable audio window manifest and checksums](audio-windows.json); regenerate WAVs with the preparation command
- [Example logical routing request](routing-request-example.json) and [pinned release manifest](../../../Tools/listening_providers/manifest.json)

The original audio manifest hash included local absolute paths; the portable manifest uses relative paths and preserves each WAV's checksum. Both identifiers are recorded in the environment file. Model weights, generated WAVs, build caches, settings, and credentials are not committed.

For further work, use models for semantic evidence or intent parsing upstream of explicit routing policy, and evaluate on new held-out material. This run supports keeping the two-second Apple classifier and deterministic preferences/call ownership in charge.
