# Decision model research for Audio Router

Researched October 30, 2026. This section records the public-source research before implementation: documentation, model cards, model metadata, and published benchmark data. Subsequent work that day added the provider integration and completed a [separate local comparison](benchmarks/2026-10-30/README.md). No paid inference was used, and the running audio session was left alone throughout.

The recommendation is to evaluate **Liquid d1-2B** and **Baseten joey-1** as compact local decision advisors, with **Clef-flash** as a comparison. Evaluate **d1-Omni-2B** separately for direct audio classification. Keep the current Apple classifier as the measured baseline and keep immediate call handling independent of model availability. These are recommendations for experiments, not established winners on routing accuracy.

There is no single defensible "best and fastest" across these models. Local warmed inference, cloud API calls, different input lengths, and different benchmark versions produce different rankings. General knowledge and enterprise decision scores also do not measure whether a speaker change will annoy a listener.

| Need | Candidate | Evidence and qualification |
| --- | --- | --- |
| Compact local decisions from app/device context and preferences | **d1-2B**, 1.92B parameters | Vendor reports 18.6 ms for one question on Apple M5 Pro, 26.5 ms for three. Warm compiled bf16 calls; not this Mac or an application-level latency measurement. |
| Local decisions that can hear app-output clips | **d1-Omni-2B**, 2.17B | Vendor reports 21.1 ms for one text question and 33.3 ms with an already available 10-second audio clip on M5 Pro. The clip's observation time is additional. Music/call routing quality remains unmeasured. |
| Small permissively licensed model | **joey-1**, marketed as 2B | MIT weights, released October 29. Baseten reports 20 ms p50 for its hosted average 2,000-token request. No comparable Mac measurement was found; hosted speed does not establish local speed or accuracy. |
| A documented Apple Silicon serving path | **Kev-4B** | Apache-2.0; the project supplies MLX serving and measured Mac behavior. Useful integration reference. Its published long-context measurements have substantial prefill costs; do not assume a tens-of-ms local response. |
| Existing Cloudflare candidate | **Clef-flash**, 9B | Apache-2.0 weights and typed System One output. Reference custom-head inference was tested on H200. Its original 38.8 ms result was a vendor GPU benchmark, not Mac or universal hosted latency. |
| Compact CPU-oriented classification | **GLiNER2.5-Decide** / **Laya** | Approximately 340M / 421M parameters, permissive licenses. Both support schema/label classification locally. Their generalization and calibration need task-specific testing; small size and fast GPU results do not establish correct routing. |
| Cloud quality reference | **d1-ultra** | Highest point estimate on the retrieved Artificial Analysis table; close alternatives include SubQ Snap 1.1 and Elephant 9B. This is a general benchmark, not an audio-routing evaluation. |
| Higher-capacity open models | **KnowLine-31B-Gen1**, **GLiDE v1.2**, **mammoth-1**, **elephant-1** | Relevant quality references. The larger 27B/31B models are expensive background defaults for a desktop utility; quantized local support and task accuracy would need separate proof. |

The Liquid timings come from its [d1-2B](https://huggingface.co/LiquidAI/d1-2B) and [d1-Omni-2B](https://huggingface.co/LiquidAI/d1-Omni-2B) cards: warmed after compilation, median of 20 calls, best of three runs on M5 Pro/H100. Compilation itself takes about a minute. At 5,000 state tokens, the reported M5 Pro time rises to 753 ms for d1-2B and 694 ms for Omni. Keep routing context compact. The [LFM3 release](https://www.liquid.ai/blog/lfm3) dates these models to October 27.

Sources for the other local candidates: [joey-1 release](https://www.baseten.co/blog/decisions-for-a-penny-introducing-joey-1/), [joey-1 model card](https://huggingface.co/baselabs/joey-1), [Kev code and serving](https://github.com/jaredpalmer/kev), [Kev-4B measurements](https://github.com/jaredpalmer/kev/blob/main/docs/model-cards/kev-4b.md), [Clef-flash card](https://huggingface.co/Cloudflare/clef-flash/blob/main/README.md), [GLiNER2.5-Decide card](https://huggingface.co/fastino/GLiNER2.5-Decide), and [Laya card](https://huggingface.co/convaiinnovations/laya).

The live [Artificial Analysis Decision Index](https://artificialanalysis.ai/evaluations/artificial-analysis-decision-index) data retrieved October 30 includes these published point estimates:

| Model | Index score | Median time per task |
| --- | ---: | ---: |
| d1-ultra | 65.25 | 93 ms |
| SubQ Snap 1.1 | 65.00 | 190 ms |
| Elephant 9B | 64.69 | 165 ms |
| Jev 1.14 | 57.07 | 78 ms |
| Celeris-1 Decision | 52.29 | 63 ms |
| Clef | 48.61 | 309 ms |
| Clef-flash | 45.81 | 298 ms |

The index covers knowledge, reasoning, tool calling, and safety. Celeris is the fastest listed median in this snapshot; newer joey-1's vendor claim is outside that comparison. These are not latency guarantees, p95 figures, or local measurements. Model revisions and service routing can change.

The [Hugging Face community Decision Index](https://huggingface.co/spaces/multimodalart/jev-decision-index) snapshot generated October 29 contains 247 entries. Its top full-score point estimates are KnowLine-31B-Gen1 at 71.86 and GLiDE v1.2 at 71.52, in the same leading tie group. The board uses different hardware/serving paths and a different scoring method from Artificial Analysis. Its tiny fastest entries have much weaker broad decision scores. Do not merge the boards or equate a 0.34-point gap with a proven quality advantage.

Fastino's [GLiDE v1.2 report](https://fastino.ai/blog/training-glide-sota-decision-model) supplies a high-quality larger-model reference, including calibration and a 27B-class implementation using 52 GB on its tested GPU. Its model license is Fastino Community, not the Apache license of GLiNER. [Baseten's technical report](https://labs.baseten.co/articles/mammoth-1-and-elephant-1-frontier-decision-models) describes its larger models and distinguishes its internal Artificial Analysis replication from the independent table. Neither report proves a ranking on this app's task.

The market scan also covered current benchmark entries for Drex Max/2.0, Perplexity Decider v1.2/Flash, Microsoft-Decision-1, Mercury Decide, and GPT-6 Luna Decisions. They are reasonable external quality references. None displaced the compact local shortlist based on the evidence inspected. API availability is not permission to run inference with an account; no such calls were made.

Cloudflare now also offers **Clef-omni**, which accepts audio. The earlier distinction that Clef/Clef-flash need separate acoustic evidence does not apply to the entire current Clef family. Omni uses a 30B mixture-of-experts backbone with 3B active; active parameter count is not resident memory. The [reference card](https://huggingface.co/Cloudflare/clef-omni/blob/main/README.md) reports approximately 64 GB of GPU memory in bf16. That is not a practical unquantized default on this 48 GB Mac. The [October 9 update](https://developers.cloudflare.com/changelog/post/2026-10-09-clef-omni-workers-ai/) also changes hosted Flash pricing/context and improves Clef serving speed, illustrating why October 1 figures alone are insufficient.

Licenses matter for a provider users can install or bundle. Joey is MIT; Kev, Clef, Laya, and GLiNER publish Apache-2.0 model licenses. Liquid uses **LFM Open License v1.0**, whose commercial-use section includes an annual-revenue condition. It is open-weight, not Apache-equivalent. The exact [Liquid license](https://huggingface.co/LiquidAI/d1-2B/blob/main/LICENSE), checkpoint licenses, and redistribution terms belong in the packaging decision. The research does not establish that every upstream runtime, quantization, or derived package has the same license.

There are two distinct experiments:

1. **Decision quality:** give every advisor identical compact app/device state, profile intent, classifier evidence, and explicit user choices. Compare rules alone, d1-2B, joey-1, and Clef-flash. Kev-4B is a useful fallback/reference for local serving; a hosted quality reference is optional. Fix the permitted output choices so an unavailable device cannot be selected. Measure calibration and abstention on the actual task rather than trusting a model's probability label.
2. **Acoustic quality:** give Apple and d1-Omni-2B the same user-selected audio fixtures and window lengths. Include vocals, instrumental music, podcasts, videos with background music, mixed sources, notifications, and silence. Compare speech/music/mixed detection independently of call inference. A silent or muted meeting still needs context signals.

Record cold load/compilation, warmed p50/p95, memory, sustained CPU/GPU/energy use, provider failures, model observation-window length, and time to a stable allowed routing action. Include model versions and quantization in every result. Neither full-history prompts nor inference on every render callback belongs in this utility. Context changes should trigger bounded work; explicit choices and reliable call signals keep their immediate deterministic path.

For audio models, "33 ms to process a ten-second clip" does not mean recognizing its content 33 ms after playback starts. A rolling short window, sample transfer, inference, and action stability each contribute. Keep audio playback independent of all of them.

The primary pass criterion should be **unwanted output changes and missed call suppression**, followed by latency and resource use. Use replayable scenarios covering Gather/Discord health failures, unknown browser input, overlapping calls, manual overrides, unplug/replug, and active recording. A provider can first run in shadow mode and propose decisions without applying them. No meeting recording is required for those contextual traces.

Reproducibility artifacts are saved with this chat: dated Artificial Analysis HTML/data, the community board snapshot, normalized model cards, and checkpoint metadata. Checkpoints inspected for the first local comparisons:

| Model | Inspected revision |
| --- | --- |
| LiquidAI/d1-2B | `10e7671d44e4b37700020b1eed3f594c5f2af0b4` |
| LiquidAI/d1-Omni-2B | `431f1d667de5afcc9b0c58b2d9c170a7b38b358b` |
| baselabs/joey-1 | `9efbe485efbed9598dfca5294cbbe8da00e21908` |
| Cloudflare/clef-flash | `fb4417d31c1d0f9e7e77f1141b40aaede7491e00` |

Read and pin each model's custom inference implementation before executing it. Open weights do not imply a generic chat runtime reproduces a decision head. The prototype runtime should sit behind the provider contract so it can later be packaged or replaced without changing routing policy or platform backends.

Implementation follow-up: provider contracts, pinned serving adapters, shadow comparison, and offline benchmark tools are implemented. All four releases loaded on MPS and completed their requested runs. See [Local providers](local-providers.md) and the [measured results](benchmarks/2026-10-30/README.md). The initial app fixtures support retaining Apple + rules as defaults; this is not a general ranking of the models.
