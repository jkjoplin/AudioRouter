# Listening Assistant

The native **Listening Assistant** pane turns a profile's intent into inspectable output choices. It starts disabled. Existing Routes, route snapshots, hotkeys, DSP, recording, and call integrations remain available.

## Set it up

1. Open **Listening Assistant → Devices**. Give outputs a friendly name and purpose. A name is saved on Return. Use **Test sound** to audition a specific output without changing the system output or its volume. The test is a short 440 Hz tone with a fade and a low software amplitude; physical loudness still depends on the device's volume.
2. Approve the outputs you want used automatically. Unknown USB/dock ports, display outputs, and new headphones are not automatically approved. A built-in output is the initial call fallback. Priority 1 wins over Priority 2; the currently selected device breaks ties. Devices are matched by Core Audio UID, not by display name or temporary object ID. A different UID is treated as a new device, even if the name matches.
3. In **Preferences**, configure a profile's music, spoken-media, call, and fallback roles. Each Mac maps those roles to its own devices. Profiles do not promise silent blocking when an output disappears; an unavailable media target keeps the current route and explains why.
4. Set your call apps' speaker setting to **System Default**. Call routing manages the system output, so other unrouted audio follows it too. It never changes the system microphone selection. A call app pinned to its own device may ignore the managed system output and must be configured or changed in that app.
5. Enable the assistant. System-audio capture permission is required for audio classification and app routing. Reading input-activity metadata does not capture microphone samples. Existing permission and relaunch flows live in **Permissions**.

Test-tone startup runs on its own queue. A busy or unavailable device may reject the test even when it is listed by macOS; the error names that device. A failed test does not change existing routes or try a different output. The tone uses the selected output's live sample rate and supports mono or stereo. Pending startup is canceled when the assistant stops.

## How it decides

- The app-purpose catalog recognizes Music, Spotify, Spotifast, Safari YouTube/YT Music web apps, and common call apps. Browsers and agent apps default to mixed use; opening one does not establish a call. App purposes are editable, including **Leave alone**.
- Audio classification uses Apple's local Sound Analysis classifier on up to three active non-call sources. The real-time callback copies raw, pre-gain samples into a separate bounded SPSC ring. The main control loop drains copied samples into a serial analysis worker. Recording uses its own independent ring/consumer. No audio samples are uploaded or saved by the assistant.
- Classification buckets are music, spoken audio, mixed, and unknown. Both music and speech above 0.4 produce a mixed result. Mixed/unknown, stale (>5 seconds), low-score, and changing results do not move an output. Model scores are evidence, not calibrated probabilities of the user's preference.
- First-time matches ask. A remembered **app + audio type + profile → device** choice can move automatically only when that mode is enabled and the classification is stable and above the automatic threshold. The original default is suggestion mode, a 60/100 suggestion threshold, a 90/100 automatic threshold, and 3 seconds of stability.
- A suggestion has an output picker, a correctable music/speech label, a scoped Remember checkbox, and **Keep current**. Identify an unknown device's purpose before remembering it. The panel does not take focus when it appears. Closing or ignoring it holds the current output for that playback; it settles after 20 seconds. Twenty seconds without observed source activity releases the session hold. **Allow suggestions again** releases it explicitly.
- Successful changes expose **Undo last output change**. Undo does not delete the remembered rule; rules are independently editable in Preferences.

## Calls and ownership

Gather and Discord conversation occupancy, the manual call toggle, and stable input activity from a known call app drive call state. The detector reads *all* Core Audio process objects, including input-only objects. It excludes audio-router itself and attributes helpers to their owning app. It does not read microphone samples. Active input includes virtual inputs; it is a call heuristic, not proof of a physical microphone or a conversation. Gather's persistent input is not itself a trigger; connected Discord uses occupancy rather than an always-open voice input.

An untrusted mixed-use app with active input asks **Is this a call?**. Confirmation applies for that input session. Remembering it trusts that app's input activity on future sessions. Voice recording, dictation, and microphone tests can resemble a call, so only trust an app when that fits your usage. A likely call needs two seconds of consistent input; the call state retains a twelve-second release grace. One ending signal cannot release another active signal.

If the enabled Gather integration is disconnected, **Now** shows its status and a link to **Settings → Calls**. Use **I'm on a call** until it reconnects; Gather's always-open input is not a substitute for conversation occupancy. Credential refresh updates the existing Keychain item without deleting it. A failed Keychain write stops background reconnect attempts until an explicit reconnect, preserving the previous credential.

With call management enabled, competing routed audio is silenced through an assistant-owned gain layer, separate from manual mute. Supported players are paused when their playing state can be confirmed; failures fall back to route silencing. Unsupported known-media apps, and confidently classified music, can receive a temporary silent route. The router resumes only players it observed playing and successfully paused, and drops restoration ownership when a manual control change is observed in Audio Router. External player controls cannot always reveal whether an already-paused player was manually paused again; verify restoration against the actual apps you use.

Call sources are protected. If a routed browser becomes the call source, its persisted media route is temporarily bypassed so it can use its native output. The route intent is restored after the call. Whole-browser capture cannot separately silence a music tab and preserve a meeting tab. A Safari standalone web app can use its distinct live helper; Chromium PWAs share the browser's audio service. Per-tab routing and site identity need a separately authorized browser companion and are not part of this version.

Approved call headphones are preferred, with approved built-in speakers as the default fallback. New outputs settle for two seconds before selection. Manual system-output changes take ownership; the assistant restores an earlier default only when it still owns the last write and the original device remains available. It skips output changes while that source is recording. Device and tap failures surface in the assistant; they are not reported as successful moves. A device disconnect or app crash is not a privacy-silence guarantee.

## Persistence and development

Settings live in `listening.json`, beside `routes.json`, with an independent versioned, atomic format. Failed or future-version decoding shows an error and refuses to overwrite the unreadable file. Unknown-device approvals, purposes, profiles, thresholds, trusted call sources, and remembered output choices are persisted. Resolved media outputs use the existing transactional route-retarget path, preserving gain, manual mute, balance, EQ, and secondary intent. Automatic output decisions do not masquerade as manual-control revisions.

`AUDIO_ROUTER_SUPPORT_DIR` redirects the support directory for isolated development. `audio-router assistant-preview` opens the actual native panes with a separate temporary configuration, no bootstrap/control socket, and automation forcibly disabled. It is a UI preview, not proof of routed audio. `audio-router assistant-diagnose` prints active app input/output metadata; `devices --json` includes device-purpose hints, readiness, and system-output eligibility.

## Verification

Audio and decision providers are independently configurable. Apple + built-in rules remain the defaults; local decision providers run in shadow mode. See [Local providers](local-providers.md) for exact pinned runtimes, loopback contracts, preparation, and offline commands, plus the [completed silent benchmark comparison](benchmarks/2026-10-30/README.md). These development-fixture results do not establish real call detection or hardware routing behavior.

The policy suite covers first-choice suggestions, saved-rule opt-in, confidence/stability/staleness, mixed tabs, manual holds, call priority, unavailable/excluded outputs, profile/app/type specificity, UID-based selection, overlapping call holds, release grace, schema protection, app identities, and system-output ownership/restoration. The independent analysis ring follows the engine's existing leak-on-failed-IOProc-destruction lifetime contract and never exposes raw ring pointers to model workers.

Real-device acceptance still requires playing Music/Spotify and the Safari web apps, starting/ending real calls, checking call apps' System Default setting, connecting/disconnecting approved headphones, muting a call, testing screen sharing for echo, and using manual mute/pause/output changes during a call. Synthetic/model tests do not establish classification accuracy, physical output selection, Bluetooth quality, or inaudible first-frame transitions.
