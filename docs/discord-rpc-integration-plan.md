# Discord Voice-State Integration — Plan

> **Status:** **Phase 1 implemented 2026-06-03, VERIFIED ON HARDWARE 2026-06-04.** The full
> path — socket connect → handshake → READY → AUTHORIZE consent → token exchange →
> AUTHENTICATE → seed → live occupancy (incl. `occupancy=0` on leave) — was confirmed end to
> end against the real Discord desktop client with the owner's own registered application.
> **Setup is owner-of-own-app:** each user registers their *own* Discord app and is its owner,
> so **no tester list is needed**. User-facing setup guide: `docs/discord-setup.md`.
>
> This doc is self-contained so it can be picked up cold in a future session without
> re-running the research that produced it.
>
> **Amendment (2026-06-03):** The trigger is **occupancy-based, not presence-based** — see
> *Occupancy-based trigger* below. The owner runs Discord as drop-in "office hours" (people
> sit alone in their own voice channels), so "I'm connected to a voice channel" must **not**
> pause music. Pause only when there are **≥ 2 people in my current channel** (someone joined
> me, or I joined an occupied channel). This is why no Core Audio signal can drive it: mic-open
> (`IsRunningInput`) is true the whole time you sit alone, and output-energy only tracks talking
> — neither can *count humans in a channel*. Only the RPC `voice_states` roster can.

## TL;DR

Replace the fragile "is a comms app emitting audio?" call-detection in **auto-pause**
with a **real, event-driven Discord voice-state signal** read from Discord's **local
RPC/IPC socket**. Build it as an **opt-in, read-only** enhancement layered *on top of*
the existing heuristic (which stays as the universal fallback). It's buildable for our
team today with **no Discord approval**, but — because the RPC voice scopes are
permanently allowlist-gated — it can never be a public, zero-setup feature.

## Implemented (2026-06-03) — Phase 1, builds, untested on hardware

New self-contained `Sources/audio-router/Discord/` subsystem (mirrors `MediaControl.swift`):
- **`DiscordIPCSocket.swift`** — raw `AF_UNIX` client probing `$TMPDIR/discord-ipc-0…9`, the
  8-byte LE frame codec with partial-read buffering, a `DispatchIO` read loop yielding
  `Sendable` `DiscordFrame`s. `@unchecked Sendable` (queue-confined `fd`/`io`/`inbox`).
  Note: POSIX `connect` must be qualified `Darwin.connect` inside the type (the static
  `connect()` probe shadows it).
- **`DiscordRPCClient.swift`** — `@MainActor @Observable`. Handshake → auth (stored token →
  refresh → AUTHORIZE consent, each gated by per-connection `didRefresh`/`didAuthorize` so a
  tester-list-gated app can't loop) → seed `GET_SELECTED_VOICE_CHANNEL` → subscribe
  `VOICE_CHANNEL_SELECT`/`VOICE_CONNECTION_STATUS` + channel-scoped `VOICE_STATE_*` → publish
  `occupancy`/`isConnected`/`statusText`. **Occupancy = raw human headcount incl. self, bots
  excluded; engages at `>= 2`** (me + ≥1 other). Drops to 0 on every disconnect/leave so the
  pause releases. Reconnects with a 3 s backoff, re-probing from slot 0.
- **`DiscordOAuth.swift`** — the one HTTPS hop (authorization-code + refresh grants; HTTP Basic
  with `client_secret`). `redirect_uri` constant is **`http://localhost`** — must be registered
  on the Discord app (never navigated; only validated at token exchange).
- **`DiscordSecretStore.swift`** — Keychain (`SecItem`, `kSecAttrAccessibleAfterFirstUnlock`)
  for `client_secret` + `access_token`/`refresh_token`. `client_id` (non-secret) is in
  `UserDefaults`. Linked `Security` in `Package.swift`.

Integration (`AppStore`): `connectDiscord`/`discordClientID` UserDefaults prefs; `let discord
= DiscordRPCClient()`; `discordOccupancyChanged(_:)` mirrors the `callOngoing`/`focusAutoInitiated`
machinery with a parallel `discordOccupied` flag; `evaluateAutoPause()` early-returns when
`discord.isConnected` (Discord owns the trigger, heuristic is the fallback);
`setDiscordConnected(_:)` connects/disconnects and releases a Discord-initiated pause.

**Enforcement is user-selectable (Pause *or* Duck), default Duck.** `FocusAction` (`.pause`/`.duck`)
+ `duckLevel` (UserDefaults). Duck adds `ActiveRoute.isDucked` → a `duckLevel` multiplier in
`AudioRouter.effectiveGain` (after mute), `setDucked(for:to:)` (transient, never persisted), and
`focusDuckedKeys` tracking in `pauseAllRoutes`/`resumeAllRoutes`/`pruneFocusState`/`isFocusPaused`.
The setting governs **both** the manual "Pause/Duck all routes" menu action and the auto trigger;
the menu label adapts. UI: a **Calls** tab in `SettingsView` (Pause/Duck picker, duck-level slider,
auto-pause toggle, Discord connect + client ID/secret + live status) and a "Connect Discord"
`MenuToggleRow` in the menu bar.

### Bring-up gotchas (found & fixed during 2026-06-04 hardware verification)

Two real bugs blocked the first connection; both are runtime/`DispatchIO` semantics that the
build and the static review couldn't catch. **Do not reintroduce:**

1. **`DispatchIO` read REQUIRES `channel.setLimit(lowWater: 1)`** (`DiscordIPCSocket.frames()`).
   Without it, `DispatchIO` buffers incoming bytes against its large default low-water mark and
   never invokes the read handler for a *small* frame — so Discord's `READY` reply sat
   undelivered, `AUTHORIZE` was never sent, and **no consent dialog appeared** (handshake →
   silence). This was THE blocker.
2. **Socket lookup must probe `confstr(_CS_DARWIN_USER_TEMP_DIR)` first**, not just `$TMPDIR`
   (`DiscordIPCSocket.connect()`). Discord puts `discord-ipc-0` in the real per-user Darwin temp
   dir; trusting the `$TMPDIR` env var alone fails when the app inherits a stray/overridden
   `TMPDIR` (launched from a tool, or as a login item) → `noSocketFound` forever.

Also: the success path is silent by design, so `info`-level logging was added across the auth +
occupancy flow (`IPC socket connected` → `READY` → `AUTHORIZE` → `authenticated` → `seeded` →
`occupancy=N`). Stream it with
`/usr/bin/log stream --debug --predicate 'subsystem == "audio-router" AND category == "Discord"'`.

**Still open (not blocking):** long-run reconnect on Discord restart over a long session; Keychain
stability across *ad-hoc* rebuilds (use Developer ID — which `BundleBuilder` auto-selects);
count refinements (exclude self-deafened / AFK lurkers — currently only bots are excluded).

## Why (the problem this fixes)

`AppStore.evaluateAutoPause()` currently infers "on a call" from
`router.currentAudioProcesses` (Core Audio `kAudioProcessPropertyIsRunningOutput`) +
`ProcessDetector.isCommunicationsApp`. That heuristic is the weakest link in the
feature:

- **False triggers** — a Discord notification *blip* counts as "a comms app is making sound."
- **Flapping / premature resume** — it's a single-tick edge with no true call state, so a
  brief silence (nobody talking, you mute the call, a missed 1.5 s snapshot) reads as
  "call ended," resumes your audio mid-call, then re-pauses on the next tick.
- **~3 s latency** — it's polled on the periodic tick, not pushed.
- **No real concept of "joined / left a call"** — only "a sound is/!isn't playing."

A real Discord signal removes all four at once for the team's primary comms tool.

## Decision & sequencing

1. **Stabilize first.** Do not start this until the app's stability/hardening work is
   done. This is additive feature surface and a new subsystem; it waits.
2. **Then build the read-only RPC client** (Phase 1 below) — the headline reliability win.
3. **Keep the audio heuristic** as the fallback forever (non-Discord comms apps, browser
   Discord, non-allowlisted users). The Discord path is an *upgrade*, not a replacement.

## Chosen approach: local RPC / IPC socket (read-only)

The Discord **desktop** client opens a Unix-domain socket at `$TMPDIR/discord-ipc-0`
… `discord-ipc-9` on macOS. A separate local app connects and subscribes to voice
events **for the local logged-in user**:

- **`VOICE_CHANNEL_SELECT`** — fires on join/leave; `channel_id` (and `guild_id`) go
  `null` on leave. This is the true **call-start / call-end edge**.
- **`VOICE_CONNECTION_STATUS`** — `CONNECTING` / `ICE_CHECKING` / `CONNECTED` /
  `VOICE_CONNECTED` / `DISCONNECTED`. Use to pause only once *fully connected* (skip
  setup/teardown churn).
- **`GET_SELECTED_VOICE_CHANNEL`** (command) — seeds current state at connect (are you
  already in a channel?). Its response is a Channel object that **includes the
  `voice_states` array — the live roster of who is in the channel**, which is what the
  occupancy trigger below counts. (Confirmed against the official RPC docs, 2026-06.)
- **`VOICE_STATE_CREATE` / `VOICE_STATE_UPDATE` / `VOICE_STATE_DELETE`** — subscribed
  **with a `channel_id` argument** for your current channel; they push each member's
  join / update / leave so you keep a live participant count without re-polling.

Because it reflects *your own client*, it covers **DM and group-DM calls too**, not
just server voice channels. The app being **non-sandboxed** is what makes the `$TMPDIR`
socket reachable (a sandboxed app could not).

### Why not a Discord bot (Gateway `VOICE_STATE_UPDATE`)

Rejected. A bot needs no approval and is reliable for *server* voice channels, but for
this app it's the wrong tool:

- **Misses DM / group-DM calls entirely** (bots can't be in DMs) — a common case.
- Requires a **secret bot token** embedded in a Developer-ID desktop app (extraction
  risk) **+ a persistent network connection** — abandons the app's clean local,
  network-free design.
- Needs a server **admin to invite the bot** and per-user account linking.

The RPC socket is *local IPC*, not a network call — far better fit.

## The gating constraint (read this first)

**Every RPC voice scope is gated behind Discord's "approved partners only" allowlist,
and public approval is effectively closed (no self-serve flow as of 2026).** The carve-out
we rely on:

> An **unapproved** app can use restricted RPC scopes for the **app owner + up to ~50
> allowlisted tester user IDs**.

That exactly fits "our team uses Discord." Consequences:

- ✅ Buildable for the team **today**, no approval needed.
- ❌ **Never** a public / zero-setup feature.
- ⚠️ The allowlist carve-out is *documented behavior Discord could change* — the access
  policy has historically been the volatile part. Don't design assuming approval is
  attainable; do design so the feature degrades to the heuristic if the socket/scope
  ever stops working.

## Technical design

### New subsystem
Add `Sources/audio-router/Discord/` (mirrors the capability-gated, self-contained style of
`Audio/MediaControl.swift`). A `DiscordRPCClient` owns the socket + auth + event stream;
`AppStore` consumes a published voice-channel **occupancy count** (auto-pause engages at
≥ 2 — see *Occupancy-based trigger*), not a bare "in a voice call" bool.

### Connection & protocol
- Probe `$TMPDIR/discord-ipc-0` … `-9`; keep the first that connects (stable / PTB /
  Canary installs can each hold one).
- Frame: **8-byte little-endian header** (`opcode: u32`, `length: u32`) + JSON body.
- Handshake: opcode `0` with `{"v": 1, "client_id": "<CLIENT_ID>"}`.
- Use the **Unix-domain socket** transport, not the `ws://127.0.0.1:6463-6472` WebSocket
  form (reported disabled / less reliable).
- Pure Foundation / `Network` framework — **no third-party dependency** (the only Swift
  wrapper, `aeddi/DiscordRPC`, is dormant since 2021).

### Auth & scopes
- OAuth2 `AUTHORIZE` (one-time consent modal in Discord) → exchange code → `AUTHENTICATE`
  → `SUBSCRIBE` to the voice events.
- Request **`identify` + `rpc.voice.read` only**. Stay **read-only**: do *not* request
  `rpc.voice.write` / call `SET_VOICE_SETTINGS` — those **lock** voice settings (Discord
  "supports a single modifier at a time") and **revert on disconnect**. Invasive; avoid.
- Cache the token next to `routes.json` (`~/Library/Application Support/audio-router/`)
  so users aren't re-prompted.

### Occupancy-based trigger (the real requirement)
The trigger is **how many people are in my current voice channel**, not "am I connected."
Office-hours usage means sitting alone in a channel for long stretches, which must **not**
pause music. Rule: **pause/duck when occupancy ≥ 2, resume when it drops to ≤ 1 or I leave.**

State machine (all `@MainActor`):
- On `VOICE_CHANNEL_SELECT` → a channel (`channel_id != null`), gated on
  `VOICE_CONNECTION_STATUS == CONNECTED/VOICE_CONNECTED`: `SUBSCRIBE`
  `VOICE_STATE_CREATE`/`VOICE_STATE_UPDATE`/`VOICE_STATE_DELETE` for that `channel_id`, and
  seed the roster from `GET_SELECTED_VOICE_CHANNEL`'s `voice_states` → `occupancy`.
- Maintain `occupancy` from `VOICE_STATE_CREATE` (joined) / `VOICE_STATE_DELETE` (left).
- On `VOICE_CHANNEL_SELECT` → `null` (left): `UNSUBSCRIBE` that channel, `occupancy = 0`.
- Edge-trigger: `occupancy` crossing **2** engages auto-pause; falling to **1** releases it.
  Maps to every case: join my empty channel = 1 (no pause); someone joins = 2 (pause); they
  leave = 1 (resume); I hop into an occupied channel = seed ≥ 2 (pause); into an empty one = 1.
- Consider excluding **bots** (a music bot is a `voice_states` member) and optionally
  **self-deafened / AFK** lurkers from the count.

### Integration with auto-pause
- Reuse the existing focus machinery unchanged: `pauseAllRoutes()` / `resumeAllRoutes()`
  already remember exactly what they touched and skip routed comms apps — only the
  *trigger* changes from "comms app emitting audio" to "Discord channel occupancy ≥ 2."
- The occupancy edge replaces the audio energy in `evaluateAutoPause()` whenever the Discord
  client is connected; otherwise the heuristic fallback still runs.

### Threading & placement (per CLAUDE.md)
- Keep client state mutations on **`@MainActor`** (like `HotkeyEngine` / `AppStore`).
- **Never** touch the RT render thread (`RouteEngine.render`).
- The socket reader runs off-main; hop to `@MainActor` to publish state.

### Fallback (keep the app useful out of the box)
If Discord isn't connected / not allowlisted / browser-only / a non-Discord comms app is
in use → fall back to today's `evaluateAutoPause()` heuristic. The Discord layer only
*overrides* the trigger when it's actively connected.

*Heuristic upgrade (optional, no RPC):* the fallback can detect "in a meeting" more
reliably by checking `kAudioProcessPropertyIsRunningInput` (mic capture, held for the whole
call) on a comms process instead of output energy — a clear win for Zoom/Teams. **It does
NOT satisfy the office-hours requirement** (the mic is open the entire time you sit alone in
a channel), so it's a fallback-only improvement for non-Discord apps, never the Discord path.

## Enhanced features (later phases, all read-only unless noted)

- **Self-mute aware:** auto-**resume** your music the instant you self-mute on the call
  (you're not talking), pause when you unmute — via `VOICE_SETTINGS_UPDATE`.
- **Duck while speaking:** `SPEAKING_START` / `SPEAKING_STOP` → transiently lower other
  routes' `volume` (soft duck) instead of a hard pause; fits the per-route gain model.
- **Truthful UI:** show "In a Discord call" in the menu bar / HUD as the real source of
  truth, with a manual "pause anyway" override the signal won't fight.
- **(Write-scope, advanced, probably skip):** coordinate Discord's output device/volume
  with a route via `SET_VOICE_SETTINGS` — gated hard behind its own toggle, with a clear
  warning about the single-modifier lock + revert-on-disconnect.

## Prerequisites (owner setup, before any build is testable)

1. Register a Discord application at the Developer Portal → get a **`client_id`**.
   **Register it as an INDIVIDUALLY-owned app, not team-owned** (a known bug — see Risks).
2. Add each teammate's Discord **user ID** to the app's **tester allowlist** (~50 cap).
3. Each user must run the **native Discord desktop client** (browser Discord has no socket).

## Must-verify on real hardware (can't be tested in CI / this env)

- That a **non-owner teammate** can actually `AUTHORIZE` the allowlisted app and get
  voice scopes (the team-owned-app bug below makes this worth confirming empirically).
- Long-lived socket **reconnect** behavior when Discord restarts; token refresh.
- Exact **scope→command** mapping against the *live* OAuth2 scope table (it gets
  reorganized; `VOICE_CONNECTION_STATUS` may need only the broad `rpc` scope per
  community reports). The official RPC page does **not** state the scope for the voice
  commands/events — confirm whether `GET_SELECTED_VOICE_CHANNEL` + the `VOICE_STATE_*`
  subscriptions need `rpc.voice.read` or just `rpc`.
- That `GET_SELECTED_VOICE_CHANNEL` returns a populated `voice_states` roster over RPC
  (confirmed in docs; verify the live shape) and that `VOICE_STATE_CREATE`/`DELETE` fire
  per-member on join/leave of the subscribed `channel_id` — the occupancy count depends on
  it. Decide whether to exclude **bots** (music bots are `voice_states` members) and
  **self-deafened / AFK** lurkers from the count.

## Implementation checklist (phased)

**Phase 0 — prerequisites:** owner registers the app, allowlists testers (above).

**Phase 1 — read-only call detection (the headline win): DONE (builds; untested on hardware).**
- [x] `Discord/DiscordIPCSocket.swift`: socket probe + frame codec + handshake.
- [x] OAuth2 `AUTHORIZE`/`AUTHENTICATE`, token cache — in the **Keychain** (`DiscordSecretStore`),
      not a sidecar file next to `routes.json`.
- [x] `SUBSCRIBE` to `VOICE_CHANNEL_SELECT` + `VOICE_CONNECTION_STATUS`; on entering a
      channel seed the roster with `GET_SELECTED_VOICE_CHANNEL` (`voice_states`) and
      `SUBSCRIBE` `VOICE_STATE_CREATE`/`VOICE_STATE_UPDATE`/`VOICE_STATE_DELETE` for that
      `channel_id` (`UNSUBSCRIBE` on leave). Publishes a `@MainActor` occupancy `Int` —
      auto-pause engages at **≥ 2**, not a bare `isInVoiceCall` bool.
- [x] `AppStore`: when the Discord client is connected, drives auto-pause off its edges
      (`discordOccupancyChanged`); else falls back to the `evaluateAutoPause()` heuristic.
- [x] UI: a "Connect Discord (team)" opt-in toggle + connection status (Settings → Calls
      tab + a menu-bar toggle); stores `client_id` (UserDefaults) + secret (Keychain).
- [x] Graceful degrade: not connected → heuristic; auth/connection errors surfaced in `statusText`.
- [x] **Bonus (this build):** user-selectable Pause **or** Duck enforcement (`FocusAction`/`duckLevel`).

**Phase 2 — refinements:** `VOICE_CONNECTION_STATUS` gating, self-mute-aware resume,
"In a Discord call" UI source-of-truth + manual override.

**Phase 3 — optional:** speaking-based ducking. (Write-scope device coordination: only if
a real need appears; document the lock/revert caveat loudly.)

## Risks / things that could change

- **Access policy (biggest):** the owner+~50-tester allowlist is the only no-approval path
  and is the historically volatile part. Budget for it to shift; keep the heuristic fallback.
- **Team-owned app allowlist bug:** `discord/discord-api-docs` issue **#2884** reports
  regressions adding testers to RPC allowlists for *team-owned* apps → use an
  **individually-owned** app.
- **Transport nits:** socket is `discord-ipc-N` (not `discord-rpc-N`); probe 0–9. Prefer the
  Unix socket over the localhost WebSocket transport (reported disabled).
- **Requires the native desktop client running.** Browser Discord has no IPC socket.
- **Durability:** protocol is current as of the June 2026 docs and underpins Discord's
  Embedded App SDK, so the wire format is unlikely to vanish soon — but re-verify on pickup.

## Sources (re-verify on pickup — Discord docs paths move)

- Discord Developer Docs — **RPC** topic: `https://discord.com/developers/docs/topics/rpc`
- Discord Developer Docs — **OAuth2 scopes** (the `rpc`, `rpc.voice.read`, `rpc.voice.write`
  table): `https://discord.com/developers/docs/topics/oauth2`
- Discord Developer Docs — **Gateway `Voice State Update`** event (for the rejected bot path).
- `discord/discord-api-docs` issue **#2884** — team-owned app RPC allowlist regression.
- **Userdoccers** community docs (`docs.discord.food`) — fills gaps the official RPC page
  omits (treat as community-maintained, cross-check against official).

## Related code (current state)

- `Sources/audio-router/UI/AppStore.swift` — `evaluateAutoPause()`, `pauseAllRoutes()` /
  `resumeAllRoutes()`, `autoPauseDuringCalls`, focus-state machine. **The integration point.**
- `Sources/audio-router/Audio/ProcessDetector.swift` — `isCommunicationsApp` + the audio
  heuristic that stays as fallback.
- `Sources/audio-router/Audio/MediaControl.swift` — the capability-gated, self-contained
  subsystem pattern to mirror for `Discord/`.
- `CLAUDE.md` → "Per-app audio controls" — current auto-pause design + threading rules.
