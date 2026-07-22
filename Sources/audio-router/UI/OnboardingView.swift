import SwiftUI

/// The first-run setup guide: a short paged wizard presented as a sheet over the main
/// window (attached in `AudioRouterUIApp`, triggered from `AppStore.bootstrap` via the
/// `hasCompletedOnboarding` flag). It walks a new user through what the app does and
/// the two TCC grants — including the relaunch a fresh Screen Recording grant needs.
///
/// Permission state is `store.permissions`, refreshed passively on appear / step change
/// and via the explicit Re-check buttons — never on a timer. TCC *prompts* fire only
/// from the explicit Grant buttons (the hard rule: prompting from retries/timers makes
/// macOS look like "it keeps asking even though it's granted").
struct OnboardingView: View {
    @Environment(AppStore.self) private var store

    /// The wizard pages, in order.
    private enum Step: Int, CaseIterable {
        case welcome, launchContext, audioCapture, accessibility, finish
    }

    /// True when running from a real `.app` bundle (Finder-launchable). A bare
    /// `swift run` binary gets its TCC grants attached to the *terminal*, so taps and
    /// hotkeys silently fail — the `launchContext` step warns about exactly that, and
    /// is skipped entirely for a properly bundled app.
    private static let isBundledApp = Bundle.main.bundlePath.hasSuffix(".app")

    private static let steps: [Step] = Step.allCases.filter {
        $0 != .launchContext || !isBundledApp
    }

    @State private var index = 0

    private var step: Step { Self.steps[min(index, Self.steps.count - 1)] }

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 22)
                .padding(.vertical, 15)
            Divider()
            ScrollView {
                content
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(22)
            }
            Divider()
            footer
                .padding(.horizontal, 22)
                .padding(.vertical, 14)
        }
        .frame(width: 560, height: 600)
        // Passive status reads (no prompt), so a grant made in System Settings shows up
        // when the user moves between steps — without any polling loop.
        .onAppear { store.refreshPermissions() }
        .onChange(of: index) { store.refreshPermissions() }
    }

    // MARK: - Chrome

    private var header: some View {
        HStack(spacing: 10) {
            BrandBadge(size: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text("Set up Audio Router")
                    .font(.system(size: 15, weight: .semibold))
                Text("Step \(index + 1) of \(Self.steps.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            stepDots
        }
    }

    private var stepDots: some View {
        HStack(spacing: 6) {
            ForEach(Self.steps.indices, id: \.self) { i in
                Capsule()
                    .fill(i == index ? Brand.accent : Color(nsColor: .separatorColor))
                    .frame(width: i == index ? 18 : 6, height: 6)
            }
        }
        .animation(.easeOut(duration: 0.15), value: index)
    }

    private var footer: some View {
        HStack {
            if index > 0 {
                Button("Back") { index -= 1 }
            }
            Spacer()
            Button(primaryLabel) { advance() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        }
    }

    private var primaryLabel: String {
        switch step {
        case .finish: return "Start Routing"
        // The accessibility step is optional — say so on the button rather than
        // making the user hunt for a separate skip control.
        case .accessibility where !store.permissions.accessibility: return "Skip for Now"
        default: return "Continue"
        }
    }

    private func advance() {
        if step == .finish {
            store.selectedMainPane = .routes
            store.completeOnboarding()
        } else {
            index += 1
        }
    }

    // MARK: - Steps

    @ViewBuilder
    private var content: some View {
        switch step {
        case .welcome: welcome
        case .launchContext: launchContext
        case .audioCapture: audioCapture
        case .accessibility: accessibility
        case .finish: finish
        }
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Spacer()
                AppIconView().frame(width: 96, height: 96)
                Spacer()
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Welcome to Audio Router")
                    .font(.title2.weight(.semibold))
                Text("Send each app's sound to the output you choose — music to the speakers, your browser to the headphones — each with its own volume. And while you hold a key you pick (like Right Option), the keyboard volume keys control one specific device instead of the system default.")
                    .foregroundStyle(.secondary)
                Text("The next steps cover the macOS permissions the app needs. It takes about a minute.")
                    .foregroundStyle(.secondary)
            }
            .brandCard()
        }
    }

    private var launchContext: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title2)
                    .foregroundStyle(.orange)
                Text("You're running the bare binary")
                    .font(.title3.weight(.semibold))
            }
            Text("This copy was started from a terminal, so macOS will attach its permissions to the terminal — not to Audio Router — and audio capture and the hotkeys will quietly fail. Build the real app first:")
                .foregroundStyle(.secondary)
            Text("swift run audio-router bundle")
                .font(.system(.callout, design: .monospaced))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Brand.wash(.secondary, 0.10),
                            in: RoundedRectangle(cornerRadius: Brand.radiusChip, style: .continuous))
            Text("Then open audio-router.app from Finder — this guide will run again there, and the grants will stick to the right app.")
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .background(Brand.wash(.orange, 0.10),
                    in: RoundedRectangle(cornerRadius: Brand.radiusCard, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Brand.radiusCard, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.30), lineWidth: 1)
        )
    }

    private var audioCapture: some View {
        VStack(alignment: .leading, spacing: 14) {
            stepHeader("waveform.badge.mic", "Let Audio Router capture app audio")
            Text("Moving an app's sound to another device means capturing it first, which macOS gates behind the Screen & System Audio Recording permission. Audio Router only uses it to capture audio.")
                .foregroundStyle(.secondary)
            if store.permissions.audioCapture {
                grantedPill("Granted — you're set.")
            } else {
                HStack(spacing: 10) {
                    // Once the per-launch consent dialog is spent, the primary action
                    // honestly becomes "open Settings" (#69) — same tap target, no dead click.
                    Button(store.captureGrantOpensSettings ? "Open System Settings…" : "Grant…") {
                        store.requestAudioCapture()
                    }
                    .buttonStyle(.borderedProminent)
                    if !store.captureGrantOpensSettings {
                        Button("Open System Settings") { store.openAudioCaptureSettings() }
                    }
                    recheckButton
                }
                relaunchCard
            }
        }
        .brandCard()
    }

    /// The critical bit of teaching: `CGPreflightScreenCaptureAccess()` stays false for
    /// the lifetime of the process that was running when the user flipped the switch —
    /// only a relaunch picks the grant up. Same flow as `PermissionsView.relaunchHint`.
    private var relaunchCard: some View {
        HStack(spacing: 11) {
            Image(systemName: "arrow.clockwise.circle.fill")
                .font(.title2)
                .foregroundStyle(Brand.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("Already turned it on in System Settings?")
                    .font(.subheadline.weight(.medium))
                Text("macOS only applies this permission to a freshly launched app — quit and reopen to finish. This guide comes back automatically after the restart.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Quit & Reopen") { store.relaunch() }
                .buttonStyle(.borderedProminent)
        }
        .padding(13)
        .background(Brand.wash(),
                    in: RoundedRectangle(cornerRadius: Brand.radiusControl, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Brand.radiusControl, style: .continuous)
                .strokeBorder(Brand.accent.opacity(0.22), lineWidth: 1)
        )
    }

    private var accessibility: some View {
        VStack(alignment: .leading, spacing: 14) {
            stepHeader("keyboard", "Volume-key hotkeys (optional)")
            Text("Hold a key you choose — say Right Option — and the keyboard volume keys adjust one specific device instead of the system default. Intercepting those keys needs the Accessibility permission.")
                .foregroundStyle(.secondary)
            if store.permissions.accessibility {
                grantedPill("Granted — hotkeys are ready.")
            } else {
                Text("Skip this if you won't use hotkeys — everything else works without it, and you can grant it later from the Permissions pane.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Button("Grant…") { store.requestAccessibility() }
                        .buttonStyle(.borderedProminent)
                    Button("Open System Settings") { store.openAccessibilitySettings() }
                    recheckButton
                }
            }
        }
        .brandCard()
    }

    private var finish: some View {
        VStack(alignment: .leading, spacing: 14) {
            stepHeader("arrow.triangle.branch", "You're ready")
            Text("Click Add Route in the Routes pane, pick an app, and choose where its sound should go. That's the whole loop — volume, EQ, and recording live on each route's row.")
                .foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 10) {
                BrandBadge(size: 24)
                Text("Audio Router lives in your menu bar — click the routing icon near the clock anytime to adjust volumes or add routes without opening this window.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if !store.permissions.audioCapture {
                Text("Audio capture isn't granted yet, so routes will stay silent until it is. The Permissions pane has the same Grant buttons whenever you're ready.")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
        }
        .brandCard()
    }

    // MARK: - Shared pieces

    private func stepHeader(_ symbol: String, _ title: String) -> some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Brand.wash())
                Image(systemName: symbol)
                    .font(.title3)
                    .foregroundStyle(Brand.accent)
            }
            .frame(width: 38, height: 38)
            Text(title).font(.title3.weight(.semibold))
        }
    }

    private func grantedPill(_ text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            Text(text).font(.subheadline.weight(.medium)).foregroundStyle(.green)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.green.opacity(0.12), in: Capsule())
    }

    /// Explicit, user-initiated status refresh — a passive read, never a TCC prompt.
    private var recheckButton: some View {
        Button("Re-check") { store.refreshPermissions() }
            .buttonStyle(.link)
            .font(.caption)
    }
}
