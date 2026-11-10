import SwiftUI

/// Editor for the "hold a key + press the keyboard volume keys → control this
/// device" bindings. Each binding maps a held modifier to an output device.
struct HotkeyBindingsView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PaneHeader(
                title: "Volume Hotkeys",
                subtitle: "Hold a key (Right Option by default), then press the keyboard volume keys to control that device instead of the system default."
            ) {
                Button(action: addBinding) {
                    Label("Add Hotkey", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(store.devices.isEmpty)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !store.hasSeenHotkeyCoachMark {
                        coachMark
                    }

                    if !store.permissions.accessibility {
                        accessibilityWarning
                    }

                    if store.hotkeyBindings.isEmpty {
                        emptyState
                    } else {
                        ForEach(store.hotkeyBindings) { binding in
                            HotkeyBindingRow(binding: binding)
                        }
                    }

                    hint
                }
                .padding(.horizontal, 24)
                .padding(.top, 4)
                .padding(.bottom, 24)
            }
        }
    }

    private var hint: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle").foregroundStyle(.tertiary)
            Text("Works anywhere in macOS while the app is running. Release the held key and the volume keys behave normally again.")
                .font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(.top, 4)
    }

    /// One-time callout that teaches the signature "hold a key + volume keys" gesture,
    /// keyed off the seeded/first binding so the copy names the actual modifier + device.
    /// Dismissed permanently via the `hasSeenHotkeyCoachMark` UserDefaults flag.
    private var coachMark: some View {
        let binding = store.hotkeyBindings.first
        let modifier = binding?.modifier.label ?? "Right Option (⌥)"
        let device = binding?.deviceName ?? store.devices.first?.name ?? "a device"
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: "sparkles")
                .font(.title2)
                .foregroundStyle(Brand.gradient)
            VStack(alignment: .leading, spacing: 4) {
                Text("Your volume-key superpower")
                    .font(.headline)
                Text("Hold **\(modifier)** and tap the keyboard volume keys to control **\(device)** — without changing your Mac's default output. Let go and the keys work normally again.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button("Got it") { store.hasSeenHotkeyCoachMark = true }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
        .padding(14)
        .background(Brand.wash(Brand.accent, 0.10), in: RoundedRectangle(cornerRadius: Brand.radiusCard, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Brand.radiusCard, style: .continuous)
                .strokeBorder(Brand.accent.opacity(0.25), lineWidth: 1)
        )
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "keyboard")
                .font(.system(size: 34)).foregroundStyle(Brand.accent.opacity(0.8))
            Text("No hotkeys yet").font(.title3.weight(.medium))
            Text("Add one to nudge a specific device's volume from the keyboard.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    private var accessibilityWarning: some View {
        HStack(spacing: 12) {
            Image(systemName: "lock.shield").font(.title2).foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Accessibility permission required").font(.headline)
                Text("The volume keys can only be redirected once Accessibility is granted.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Grant…") { store.requestAccessibility() }
                .buttonStyle(.borderedProminent)
        }
        .padding(14)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: Brand.radiusCard, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Brand.radiusCard, style: .continuous)
                .strokeBorder(.orange.opacity(0.25), lineWidth: 1)
        )
    }

    private func addBinding() {
        let used = Set(store.hotkeyBindings.map(\.modifier))
        let modifier = HotkeyModifier.selectable.first { !used.contains($0) } ?? .rightOption
        let device = store.devices.first(where: { !$0.isBuiltIn }) ?? store.devices.first
        guard let device else { return }
        store.addOrUpdateBinding(HotkeyBinding(modifier: modifier, deviceUID: device.uid, deviceName: device.name))
    }
}

private struct HotkeyBindingRow: View {
    @Environment(AppStore.self) private var store
    let binding: HotkeyBinding

    @State private var modifier: HotkeyModifier = .rightOption
    @State private var deviceUID: String = ""
    @State private var hovering = false
    /// True briefly after this binding fires, to flash a "triggered" confirmation.
    @State private var flashing = false

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(flashing ? Brand.signal.opacity(0.22) : Brand.wash())
                Image(systemName: flashing ? "bolt.fill" : "keyboard")
                    .font(.system(size: 15))
                    .foregroundStyle(flashing ? Brand.signal : Brand.accent)
            }
            .frame(width: 38, height: 38)
            .animation(.easeOut(duration: 0.2), value: flashing)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text("HOLD").font(.system(size: 9, weight: .bold)).foregroundStyle(.tertiary)
                    Picker("", selection: $modifier) {
                        ForEach(HotkeyModifier.selectable) { Text($0.label).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 168)
                }
                if modifier.conflictProne {
                    conflictCaution
                }
            }

            Image(systemName: "arrow.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Brand.accent.opacity(0.7))

            HStack(spacing: 6) {
                Image(systemName: deviceSymbol(for: deviceTransport))
                    .font(.caption).foregroundStyle(Brand.accent)
                Picker("", selection: $deviceUID) {
                    ForEach(store.devices, id: \.uid) { Text($0.name).tag($0.uid) }
                    // The bound device is unplugged: keep the selection meaningful with a
                    // placeholder (its saved name) instead of a blank picker. Selecting a
                    // real device below replaces it; leaving it as-is doesn't overwrite the
                    // binding (commit() guards on an actual change).
                    if !deviceUID.isEmpty, !store.devices.contains(where: { $0.uid == deviceUID }) {
                        Text("\(binding.deviceName ?? "Unknown device") (disconnected)")
                            .tag(deviceUID)
                    }
                }
                .labelsHidden()
                // Flexible (not a fixed width) so the row compresses to fit the pane
                // instead of overflowing the right margin at narrower window widths —
                // this is the row's one shrinkable element, mirroring RouteRow's name
                // column. layoutPriority lets it claim space ahead of the trailing
                // Spacer (so it grows to ~190 on wide windows) yet truncate when tight.
                .frame(maxWidth: 190)
                .layoutPriority(1)
            }

            Spacer(minLength: 0)

            Button(role: .destructive) {
                store.removeBinding(binding.id)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
        }
        .brandCard(padding: 14, hovering: hovering)
        .onHover { hovering = $0 }
        .onAppear {
            modifier = binding.modifier
            deviceUID = binding.deviceUID
        }
        .onChange(of: modifier) { _, _ in commit() }
        .onChange(of: deviceUID) { _, _ in commit() }
        // Flash this row when its binding fires. `.task(id:)` re-runs (cancelling any
        // in-flight flash) whenever the published trigger changes — keyed on the whole
        // value (timestamp included) so a rapid second press re-flashes. MainActor-run,
        // so mutating the `flashing` @State around the sleep is concurrency-clean.
        .task(id: store.lastHotkeyTrigger) {
            guard store.lastHotkeyTrigger?.bindingID == binding.id else { return }
            flashing = true
            try? await Task.sleep(for: .milliseconds(650))
            flashing = false
        }
    }

    /// Non-blocking caution shown under the modifier picker when the chosen key commonly
    /// clashes with system-wide shortcuts (⌘/⌃ chords, Fn). The binding still works.
    private var conflictCaution: some View {
        HStack(spacing: 5) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
            Text("This key can clash with system shortcuts. Option keys are the safest choice.")
                .font(.caption2)
        }
        .foregroundStyle(.orange)
    }

    private var deviceTransport: String {
        store.devices.first { $0.uid == deviceUID }?.transportType ?? ""
    }

    private func commit() {
        guard !deviceUID.isEmpty else { return }
        // Skip the redundant write when onAppear just seeded @State to match the
        // existing binding; only persist genuine picker changes.
        guard modifier != binding.modifier || deviceUID != binding.deviceUID else { return }
        // Capture the newly-chosen device's name so a later disconnect still shows it;
        // fall back to the prior name if the UID somehow isn't in the list.
        let name = store.devices.first { $0.uid == deviceUID }?.name ?? binding.deviceName
        store.addOrUpdateBinding(HotkeyBinding(id: binding.id, modifier: modifier, deviceUID: deviceUID, deviceName: name))
    }
}
