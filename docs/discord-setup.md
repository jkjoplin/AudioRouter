# Connecting audio-router to Discord

audio-router can read your **Discord voice-channel occupancy** and automatically
**pause or duck** your other routed audio when someone is actually in a voice channel
with you (**≥ 2 people**), then restore it when you're alone again. It's opt-in and
**read-only** — it never changes anything in Discord.

Discord gates the voice RPC scopes to approved partners, so audio-router isn't a
pre-approved app. Discord's local RPC socket only accepts connections from an
application's **owner or Team members**, which leaves two supported setups:

- **Quick path — shared team app (~2 min):** someone on your team already registered an
  app and invites you to its Discord developer Team. You accept the invite, paste the
  shared credentials, done. Start at [Quick path](#quick-path--shared-team-app).
- **Bring-your-own app (~5 min):** you register your own Discord application and use its
  credentials. No invite needed — you own it. Start at [Step 1](#step-1--register-a-discord-application).

## Prerequisites

- The **native Discord desktop app** (not browser Discord — only the desktop client
  exposes the local socket audio-router reads). Have it running and signed in.
- audio-router installed in `/Applications` and launched normally (Finder/Dock).

## Quick path — shared team app

Skip Step 1 entirely if a teammate shares their app with you.

**The app owner (once):**
1. In **https://discord.com/developers/applications**, open the app → **General
   Information**. If it's still personally owned, create a **Team** (Developer Portal →
   Teams → New Team) and transfer the app to it (General Information → *Transfer App to
   Team*). Transfer is **one-way** — the app can't go back to personal ownership.
2. Invite each teammate to the Team (Teams → your team → Invites) by their Discord
   account email. The "Read-only" team role is enough for RPC.
3. Share the app's **Application ID** and **Client Secret** with the team (password
   manager, not chat scrollback).

**Each teammate:**
1. Enable **two-factor auth** on your Discord account if you haven't (Teams require it),
   then accept the Team invite from your email / Discord.
2. Continue at [Step 2](#step-2--configure-audio-router) below, pasting the **shared**
   Application ID and Client Secret.

> Why the invite is required: Discord's local RPC socket checks that the connecting
> user is the app's owner or a Team member. Credentials alone aren't enough — without
> the invite, sign-in fails even with the right ID and secret.

## Step 1 — Register a Discord application

1. Go to **https://discord.com/developers/applications** and log in.
2. **New Application** → name it (e.g. `audio-router`). This name + icon are what appear in
   Discord → Settings → **Authorized Apps**.
3. *(Optional)* Upload an **App Icon** — any square PNG ≥ 512px. (To use the audio-router
   logo: `swift run audio-router icon` writes `Resources/AppIcon.icns`, then
   `sips -s format png -z 1024 1024 Resources/AppIcon.icns --out icon.png`.)
4. On **General Information**, copy the **Application ID** — this is your **Client ID**.
5. Open the **OAuth2** tab:
   - Copy the **Client Secret** (click *Reset Secret* if it's hidden — Discord shows it
     once, so copy it immediately).
   - Under **Redirects**, add exactly `http://localhost` → **Save Changes**.
     ⚠️ It must match character-for-character. It's validated during sign-in even though
     it's never actually opened.

> You do **not** need to add yourself as a tester — you own the app, so you're authorized
> automatically. (Sharing one registered app across a team is the [Quick path](#quick-path--shared-team-app)
> above, and goes through a Team invite rather than a tester list.)

## Step 2 — Configure audio-router

In audio-router → **Settings** (⌘,) → **Calls** tab:

1. Paste the **Application ID** into the **Client ID** field.
2. Paste the **Client Secret** into the secret field, then click **Save** (stores it in
   your macOS Keychain — wait for *"Secret saved to Keychain ✓"*).
   **Order matters: Save the secret *before* flipping Connect.** If you flip Connect first,
   it silently does nothing; just toggle it off and on again after saving.
3. Flip **Connect Discord** on.
4. Switch to **Discord** — a consent dialog (*"audio-router wants to access your Discord
   account"*) appears. Click **Authorize**.

## Step 3 — Verify it worked

- In **Settings → Calls**, the status reads **Connected → Not in a call** (or *Alone in
  channel* / *In a Discord call (N)*).
- In **Discord → Settings → Authorized Apps**, **audio-router now appears** (with a
  *Deauthorize* button) — just like any other connected app.
- Your tokens are saved, so future launches **reconnect silently** — no re-approving.

## How it behaves

- **Triggers only at ≥ 2 people** in your current voice channel (you + at least one other).
  Sitting alone never triggers it — that's the whole point.
- Someone joins your channel, or you join an occupied channel → your other routed audio
  **pauses/ducks**. Back to alone → it **resumes**.
- **Pause vs Duck** (and the duck level) is your choice in Settings → Calls:
  - **Pause** — hard-pauses Spotify/Music/VLC/QuickTime and mutes everything else.
  - **Duck** — lowers every other route to the set level (still audible).
- **Bots don't count** toward occupancy (a music bot alone with you won't trigger it).
- If Discord isn't connected, audio-router falls back to its heuristic (detecting a
  communications app producing audio) — less precise, but a safety net.

## Troubleshooting

**Status line meanings (Settings → Calls):**

| Status | Meaning / fix |
|---|---|
| `Disconnected` | Not started — ensure Connect is on, Client ID is set, and the secret was **Saved**. |
| `Discord not running` | Start the **native** Discord desktop app and sign in. |
| `Approve audio-router in Discord…` | The consent dialog is waiting — switch to Discord and click **Authorize**. |
| `Connected` / `Not in a call` / `Alone in channel` / `In a Discord call (N)` | Working. |
| `Discord sign-in failed…` / `Couldn't authorize…` | Wrong client secret, or the app's redirect isn't exactly `http://localhost`. Re-check the OAuth2 tab. |

**No consent dialog appears:**
- Confirm the **native** Discord desktop client is running.
- Click into the Discord window — the dialog can wait for focus.
- Requires a build with the DispatchIO read fix (first working build: 2026-06-04 or later).

**Always launch audio-router from Finder/Dock**, not from a terminal with a custom
`$TMPDIR`. The app resolves Discord's socket via the real per-user temp dir, but launching
from an unusual environment can still confuse socket discovery.

**Viewing logs (for debugging):**
```
/usr/bin/log stream --debug --predicate 'subsystem == "audio-router" AND category == "Discord"'
```
A healthy connect shows: `IPC socket connected` → `READY` → `AUTHORIZE` → `authenticated`
→ `seeded channel` → `occupancy=N`.

## For a team

Use the [Quick path](#quick-path--shared-team-app): one registered app, teammates joined
to its Team, shared credentials. There's no server-side component and no bot — audio-router
only ever reads *your own* local Discord client's voice state; the shared app is just the
identity Discord's socket checks. Anyone who prefers not to join the Team can always
bring their own app instead.

## Down the road (a "real app")

To ship audio-router publicly so users *don't* register their own Discord app (the Elgato
Stream Deck experience), audio-router's Discord application would need Discord's **RPC scope
approval** — which is partner-gated and effectively closed to new apps. Until that changes,
the bring-your-own-app model described here is the supported path.
