import SwiftUI

/// The Assistant pane's sections. Store-held (`AppStore.assistantTab`) for deep links.
enum AssistantTab: String, CaseIterable, Identifiable {
    case now, outputs, profiles, apps, advanced
    var id: String { rawValue }
    var title: String {
        switch self {
        case .now: return "Now"
        case .outputs: return "Outputs"
        case .profiles: return "Profiles"
        case .apps: return "Apps & Memory"
        case .advanced: return "Advanced"
        }
    }
    var symbol: String {
        switch self {
        case .now: return "waveform"
        case .outputs: return "hifispeaker.2"
        case .profiles: return "person.crop.rectangle.stack"
        case .apps: return "square.grid.2x2"
        case .advanced: return "slider.horizontal.3"
        }
    }
}

/// The Listening Assistant: a hero that says what it is doing and why, live source cards
/// that show evidence against your thresholds, and plain-language setup for outputs,
/// profiles, app purposes, and remembered choices.
struct ListeningAssistantView: View {
    @Bindable var assistant: ListeningAssistant
    @Environment(AppStore.self) private var store
    @Environment(\.openSettings) private var openSettings
    @State private var search = ""
    @State private var installed: [InstalledAppInfo] = []
    @State private var providerAddress = ""

    private var isPreview: Bool { ProcessInfo.processInfo.environment["AUDIO_ROUTER_PREVIEW"] == "1" }
    private var isSnapshot: Bool { ProcessInfo.processInfo.environment["AUDIO_ROUTER_SNAPSHOT"] == "1" }
    private var config: ListeningConfiguration { assistant.configuration }

    private func setting<T>(_ keyPath: WritableKeyPath<ListeningConfiguration, T>) -> Binding<T> {
        Binding(get: { assistant.configuration[keyPath: keyPath] },
                set: { value in assistant.update { $0[keyPath: keyPath] = value } })
    }

    private var headerSubtitle: String {
        guard config.enabled else { return "Off. Your routes keep working exactly as set." }
        if assistant.onCall { return "On a call · \(assistant.callDetail)" }
        let count = assistant.sources.count
        return "Listening with the \(config.profile.name) profile · \(count) source\(count == 1 ? "" : "s") active"
    }

    var body: some View {
        @Bindable var store = store
        VStack(alignment: .leading, spacing: 0) {
            PaneHeader(title: "Assistant", subtitle: headerSubtitle) {
                Toggle("Assistant", isOn: setting(\.enabled))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.large)
                    .disabled(isPreview && !isSnapshot)
                    .help(isPreview ? "This window is a preview. Open Audio Router to enable the assistant." : "Turn adaptive routing on or off")
            }
            HStack {
                PillTabs(selection: $store.assistantTab,
                         tabs: AssistantTab.allCases.map { PillTab(value: $0, title: $0.title, symbol: $0.symbol) })
                Spacer()
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 12)

            if isPreview && !isSnapshot {
                Toast(symbol: "eye", text: "Preview mode. Settings here are separate from the running app, and nothing moves audio.",
                      tint: .secondary)
                    .padding(.horizontal, 24).padding(.bottom, 10)
            }
            if let error = assistant.error {
                Toast(symbol: "exclamationmark.triangle.fill", text: error, tint: .orange,
                      onDismiss: { assistant.clearError() }) {
                    Button("Show File") { assistant.showConfig() }
                }
                .padding(.horizontal, 24).padding(.bottom, 10)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch store.assistantTab {
                    case .now: now
                    case .outputs: outputs
                    case .profiles: profiles
                    case .apps: apps
                    case .advanced: advanced
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.bottom, 28)
            }
        }
        .onAppear {
            if !isSnapshot { assistant.refresh() }
            providerAddress = config.providers.endpoint
        }
        .task { installed = await Task.detached { InstalledAppEnumerator.list() }.value }
    }

    // MARK: - Now

    private var orbMode: StatusOrb.Mode {
        !config.enabled ? .off : assistant.onCall ? .call : .listening
    }

    /// The active profile in one sentence, e.g. "Music → Desk Speakers · Spoken → MacBook".
    private var intentSummary: String {
        let p = config.profile
        func target(_ role: OutputRole) -> String {
            resolved(role)?.name ?? role.shortTitle
        }
        return "Music → \(target(p.musicOutput)) · Spoken → \(target(p.speechOutput)) · Calls → \(target(p.callOutput))"
    }

    private func resolved(_ role: OutputRole) -> OutputPreference? {
        let available = Set(store.devices.filter(\.isAlive).map(\.uid))
        return ListeningPolicy.preferred(role: role, devices: assistant.outputs, available: available,
                                         current: DeviceManager.defaultOutputDeviceUID())
    }

    @ViewBuilder private var now: some View {
        hero
        if store.connectGather && !store.gather.isConnected {
            NoticeCard(symbol: "person.2.slash", tint: .orange,
                       title: "Gather can't see your conversations",
                       detail: "\(store.gather.statusText). Use “I'm on a call” in meetings until it reconnects.") {
                Button("Gather Settings…") { store.selectedSettingsTab = .calls; openSettings() }
            }
        }
        if !store.permissions.audioCapture {
            NoticeCard(symbol: "lock.shield", tint: .orange,
                       title: "Audio classification needs a permission",
                       detail: "Screen & System Audio Recording lets the assistant hear app output. Microphone audio is never captured.") {
                Button("Open Permissions") { store.selectedMainPane = .permissions }
            }
        }

        SectionLabel("Live sources") {
            if !assistant.sources.isEmpty {
                Text("\(assistant.sources.count)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
        }
        if assistant.sources.isEmpty {
            HStack(spacing: 14) {
                IconTile(symbol: "music.note.list", tint: Brand.accent, size: 40)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Play something to see a decision").font(.system(size: 14, weight: .semibold))
                    Text("Apps appear here while they play or use audio input. The assistant stays quiet when it is unsure and respects your choice for the rest of that playback.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(18)
            .brandCard(padding: 0)
        } else {
            VStack(spacing: 12) {
                ForEach(assistant.sources) { source in
                    SourceCard(assistant: assistant, source: source)
                }
            }
        }

        if !assistant.history.isEmpty {
            SectionLabel("Recent activity")
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(assistant.history.prefix(8).enumerated()), id: \.offset) { index, text in
                    HStack(alignment: .top, spacing: 12) {
                        VStack(spacing: 0) {
                            Circle()
                                .fill(index == 0 ? AnyShapeStyle(Brand.controlFill) : AnyShapeStyle(Color.primary.opacity(0.2)))
                                .frame(width: 8, height: 8)
                                .padding(.top, 4)
                            if index < min(assistant.history.count, 8) - 1 {
                                Rectangle().fill(Color.primary.opacity(0.1)).frame(width: 1.5).frame(maxHeight: .infinity)
                            }
                        }
                        .frame(width: 8)
                        Text(text)
                            .font(.callout)
                            .foregroundStyle(index == 0 ? Color.primary : Color.secondary)
                            .padding(.bottom, 10)
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(16)
            .brandCard(padding: 0)
        }
    }

    private var hero: some View {
        HStack(alignment: .center, spacing: 20) {
            StatusOrb(mode: orbMode, size: 84)
            VStack(alignment: .leading, spacing: 7) {
                Text(config.enabled ? "\(config.profile.name.uppercased()) PROFILE" : "ADAPTIVE ROUTING")
                    .font(.system(size: 10.5, weight: .bold))
                    .tracking(1)
                    .foregroundStyle(.white.opacity(0.55))
                Text(!config.enabled ? "The assistant is off" : assistant.onCall ? "Calls come first" : "Listening")
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                Text(!config.enabled
                     ? "Identify your outputs, then turn it on. It suggests before it acts, and every choice comes with a reason."
                     : assistant.onCall ? "\(assistant.callDetail). Other media is paused or quiet until the call ends."
                     : intentSummary)
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.75))
                    .fixedSize(horizontal: false, vertical: true)
                    .lineLimit(3)
                HStack(spacing: 8) {
                    if config.enabled {
                        HeroButton(title: assistant.manualCall ? "End Call Mode" : "I'm on a Call",
                                   symbol: "phone.fill", prominent: assistant.manualCall, tint: Brand.call) {
                            assistant.manualCall.toggle()
                            assistant.tick()
                        }
                        if assistant.canUndo {
                            HeroButton(title: "Undo Last Move", symbol: "arrow.uturn.backward") { assistant.undoMove() }
                        }
                        HeroButton(title: "Ask Again", symbol: "arrow.clockwise") { assistant.allowSuggestionsAgain() }
                            .help("Release the holds that keep suggestions quiet for the rest of a playback.")
                    } else {
                        HeroButton(title: "Turn On", symbol: "power", prominent: true, tint: Brand.accent) {
                            assistant.update { $0.enabled = true }
                        }
                        .disabled(isPreview && !isSnapshot)
                        HeroButton(title: "Identify Outputs", symbol: "hifispeaker.2") {
                            withAnimation(.snappy) { store.assistantTab = .outputs }
                        }
                    }
                    HeroButton(title: "Preview", symbol: "rectangle.on.rectangle") { assistant.previewSuggestion() }
                        .help("Show what a suggestion looks like. Nothing moves.")
                }
                .padding(.top, 4)
            }
            Spacer(minLength: 0)
            if config.profiles.count > 1 {
                Menu {
                    Picker("Profile", selection: setting(\.activeProfileID)) {
                        ForEach(config.profiles) { Text($0.name).tag($0.id) }
                    }
                    .pickerStyle(.inline)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "person.crop.rectangle.stack").font(.system(size: 11, weight: .semibold))
                        Text(config.profile.name).font(.system(size: 12, weight: .semibold))
                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Capsule().fill(.white.opacity(0.14)))
                }
                .chromelessMenu()
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Switch profile")
            }
        }
        .padding(22)
        .background(HeroBackground(tint: assistant.onCall ? Brand.call : Brand.accent))
        .environment(\.colorScheme, .dark)
    }

    // MARK: - Outputs

    @ViewBuilder private var outputs: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Give each output a job").font(.system(size: 15, weight: .semibold))
                Text("USB and Bluetooth say how a device connects, not what it is for. Unidentified outputs never receive audio automatically. Test plays a short, quiet tone on that output only.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button {
                assistant.refresh()
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
        }
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 290), spacing: 14, alignment: .top)], spacing: 14) {
            ForEach(assistant.outputs) { output in
                OutputTile(assistant: assistant, preference: output,
                           device: store.devices.first { $0.uid == output.id },
                           isSystemOutput: store.systemOutputUID == output.id)
            }
        }
        Text("A lower priority number wins between outputs with the same job; the current output breaks ties. Outputs are matched by their Core Audio ID, so a renamed device keeps its settings.")
            .font(.caption).foregroundStyle(.tertiary)
    }

    // MARK: - Profiles

    @ViewBuilder private var profiles: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Where each kind of audio belongs").font(.system(size: 15, weight: .semibold))
                Text("A profile maps music, spoken audio, and calls to output jobs. Each Mac fills those jobs with its own devices. If a preferred output is missing, media stays where it is; calls use the fallback.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button {
                assistant.update { c in
                    let p = ListeningProfile(); c.profiles.append(p); c.activeProfileID = p.id
                }
            } label: {
                Label("New Profile", systemImage: "plus")
            }
        }
        ForEach(config.profiles) { profile in
            ProfileCard(assistant: assistant, profile: profile, resolve: resolved)
        }
    }

    // MARK: - Apps & memory

    private var knownApps: [InstalledAppInfo] {
        // Chromium PWAs share the browser's policy, just as they share its audio tap.
        let canonical = installed.map { app -> InstalledAppInfo in
            if let browser = ProcessDetector.chromiumBrowserBundleID(forWebApp: app.bundleID) {
                return InstalledAppInfo(bundleID: browser,
                    name: ProcessDetector.chromiumBrowserName(forWebApp: app.bundleID) ?? "Browser")
            }
            return app
        }
        var byID = Dictionary(canonical.map { ($0.bundleID.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        for source in assistant.sources { byID[source.id] = InstalledAppInfo(bundleID: source.id, name: source.name) }
        return byID.values.filter { app in
            if !search.isEmpty { return app.name.localizedCaseInsensitiveContains(search) || app.bundleID.localizedCaseInsensitiveContains(search) }
            return assistant.sources.contains { $0.id == app.bundleID.lowercased() }
                || config.purposes[app.bundleID.lowercased()] != nil
                || ListeningAppCatalog.purpose(id: app.bundleID, name: app.name) != .mixed
                || ["chrome", "chatgpt", "codex", "claude", "grok"].contains { app.name.lowercased().contains($0) }
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    @ViewBuilder private var apps: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("What each app is for").font(.system(size: 15, weight: .semibold))
                    Text("Browsers and AI apps do many things, so they decide from activity. When one uses the microphone, the assistant asks whether it is a call.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).font(.system(size: 12))
                    TextField("Find an app", text: $search).textFieldStyle(.plain).frame(width: 150)
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
            }
            VStack(spacing: 0) {
                ForEach(Array(knownApps.prefix(40).enumerated()), id: \.element.bundleID) { index, app in
                    if index > 0 { Divider().opacity(0.5).padding(.leading, 48) }
                    HStack(spacing: 12) {
                        AppIcon(bundleID: app.bundleID, name: app.name, size: 26)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(app.name).font(.system(size: 13, weight: .medium))
                            if app.bundleID.lowercased().hasPrefix("com.apple.safari.webapp.") {
                                Text("Safari web app").font(.caption2).foregroundStyle(.secondary)
                            } else if ProcessDetector.isChromiumBrowser(app.bundleID) {
                                Text("All tabs and web apps share one stream").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        let purpose = config.purposes[app.bundleID.lowercased()]
                            ?? ListeningAppCatalog.purpose(id: app.bundleID, name: app.name)
                        Menu {
                            Picker("Purpose for \(app.name)", selection: Binding(
                                get: { purpose },
                                set: { value in assistant.update { $0.purposes[app.bundleID.lowercased()] = value } })) {
                                ForEach(SourcePurpose.allCases) { Label($0.title, systemImage: $0.symbol).tag($0) }
                            }
                            .pickerStyle(.inline)
                        } label: {
                            ChipLabel(text: purpose.title, symbol: purpose.symbol,
                                      tint: purpose == .ignore ? .secondary : purpose == .calls ? Brand.call : Brand.accent)
                        }
                        .chromelessMenu()
                        .menuIndicator(.hidden)
                        .fixedSize()
                    }
                    .padding(.horizontal, 14).padding(.vertical, 9)
                }
                if knownApps.isEmpty {
                    Text(search.isEmpty ? "No recognized apps yet." : "No app matches “\(search)”.")
                        .font(.callout).foregroundStyle(.secondary).padding(16)
                }
            }
            .brandCard(padding: 0)
        }

        if !config.trustedVoiceSources.isEmpty {
            SectionLabel("Trusted as calls")
            VStack(spacing: 0) {
                ForEach(Array(config.trustedVoiceSources.sorted().enumerated()), id: \.element) { index, id in
                    if index > 0 { Divider().opacity(0.5).padding(.leading, 48) }
                    HStack(spacing: 12) {
                        AppIcon(bundleID: id, name: id, size: 26)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(appName(id)).font(.system(size: 13, weight: .medium))
                            Text("Microphone use counts as a call").font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Forget") { assistant.update { $0.trustedVoiceSources.remove(id) } }
                            .buttonStyle(.borderless)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 9)
                }
            }
            .brandCard(padding: 0)
        }

        SectionLabel("Remembered choices")
        VStack(spacing: 0) {
            if config.rules.isEmpty {
                HStack(spacing: 12) {
                    IconTile(symbol: "brain", tint: Brand.accent, size: 30)
                    Text("Nothing remembered yet. Pick an output in a suggestion and tick Remember.")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(14)
            }
            ForEach(Array(config.rules.enumerated()), id: \.element.id) { index, rule in
                if index > 0 { Divider().opacity(0.5).padding(.leading, 48) }
                HStack(spacing: 10) {
                    AppIcon(bundleID: rule.sourceID, name: rule.sourceName, size: 26)
                    Text(rule.sourceName).font(.system(size: 13, weight: .medium))
                    Tag(text: rule.kind.title, symbol: rule.kind.symbol, tint: rule.kind.tint)
                    Image(systemName: "arrow.right").font(.caption).foregroundStyle(.tertiary)
                    Text(rule.deviceName).font(.system(size: 13)).lineLimit(1)
                    Spacer(minLength: 8)
                    Tag(text: config.profiles.first { $0.id == rule.profileID }?.name ?? "Missing profile",
                        symbol: "person.crop.rectangle.stack")
                    Button("Forget") { assistant.update { $0.rules.removeAll { $0.id == rule.id } } }
                        .buttonStyle(.borderless)
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
            }
        }
        .brandCard(padding: 0)
    }

    private func appName(_ id: String) -> String {
        installed.first { $0.bundleID.lowercased() == id }?.name
            ?? assistant.sources.first { $0.id == id }?.name ?? id
    }

    // MARK: - Advanced

    @ViewBuilder private var advanced: some View {
        SectionLabel("Initiative")
        VStack(spacing: 0) {
            SettingRow(title: "Classify app audio on this Mac",
                       detail: "Up to three active apps are analyzed locally. Samples are never saved or uploaded, and the microphone is never captured.") {
                Toggle("", isOn: setting(\.analyzeAudio)).toggleStyle(.switch).labelsHidden()
            }
            Divider().opacity(0.5)
            SettingRow(title: "Follow remembered choices automatically",
                       detail: "First-time matches always ask. Later matches move by themselves only when the signal is stable and above the automatic threshold.") {
                Toggle("", isOn: setting(\.automaticSavedChoices)).toggleStyle(.switch).labelsHidden()
            }
            Divider().opacity(0.5)
            VStack(alignment: .leading, spacing: 10) {
                Text("Thresholds").font(.system(size: 13, weight: .semibold))
                ThresholdScale(ask: config.suggestionScore, auto: config.automaticScore)
                thresholdRow("Ask from", binding: setting(\.suggestionScore), range: 0.4...0.9)
                thresholdRow("Act from", binding: setting(\.automaticScore), range: 0.7...0.99)
                HStack {
                    Text("Hold steady for").font(.callout).frame(width: 110, alignment: .leading)
                    Slider(value: setting(\.stableSeconds).quantized(1), in: 3...15)
                    Text("\(Int(config.stableSeconds)) s").font(.callout.monospacedDigit()).frame(width: 52, alignment: .trailing)
                }
                Text("Model scores are evidence, not a promise about your preference.")
                    .font(.caption).foregroundStyle(.tertiary)
            }
            .padding(16)
        }
        .brandCard(padding: 0)

        SectionLabel("Calls")
        VStack(spacing: 0) {
            SettingRow(title: "Give calls priority and manage the call output",
                       detail: "Set your call apps' speaker to System Default. Other unrouted audio follows it too; the microphone choice is left alone. Call mode pauses supported players, quiets other media, and releases only its own changes after the last call.") {
                Toggle("", isOn: setting(\.manageCalls)).toggleStyle(.switch).labelsHidden()
            }
        }
        .brandCard(padding: 0)

        SectionLabel("Providers")
        VStack(alignment: .leading, spacing: 0) {
            SettingRow(title: "Audio classification", detail: "What recognizes music and speech.") {
                Picker("", selection: setting(\.providers.audio)) {
                    ForEach(ListeningAudioProviderID.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden().fixedSize()
            }
            Divider().opacity(0.5)
            SettingRow(title: "Decision comparison",
                       detail: "Local decision models run in shadow mode: their advice shows in Now while your rules stay in control.") {
                Picker("", selection: setting(\.providers.decision)) {
                    ForEach(ListeningDecisionProviderID.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden().fixedSize()
            }
            Divider().opacity(0.5)
            SettingRow(title: "Local helper address",
                       detail: "Loopback HTTP only, saved on Return. App audio stays on this Mac.") {
                TextField("http://127.0.0.1:8766", text: $providerAddress)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 210)
                    .onSubmit { assistant.update { $0.providers.endpoint = providerAddress } }
            }
            Divider().opacity(0.5)
            SettingRow(title: "Audio window", detail: "How much audio each classification hears.") {
                HStack {
                    Slider(value: setting(\.providers.windowSeconds).quantized(0.5), in: 0.5...4).frame(width: 150)
                    Text(String(format: "%.1f s", config.providers.windowSeconds))
                        .font(.callout.monospacedDigit()).frame(width: 44, alignment: .trailing)
                }
            }
            if !assistant.providerStatus.isEmpty {
                Divider().opacity(0.5)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(assistant.providerStatus.keys.sorted(), id: \.self) { key in
                        HStack(spacing: 6) {
                            Circle().fill(Color.secondary).frame(width: 6, height: 6)
                            Text("\(key.capitalized): \(assistant.providerStatus[key] ?? "")")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(16)
            }
        }
        .brandCard(padding: 0)
    }

    private func thresholdRow(_ title: String, binding: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack {
            Text(title).font(.callout).frame(width: 110, alignment: .leading)
            Slider(value: binding.quantized(0.01), in: range)
            Text("\(Int(binding.wrappedValue * 100))/100")
                .font(.callout.monospacedDigit()).frame(width: 52, alignment: .trailing)
        }
    }
}

// MARK: - Building blocks

/// The 0–100 score line split into what each range does: stay quiet, ask, act on its own.
private struct ThresholdScale: View {
    let ask: Double
    let auto: Double

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            HStack(spacing: 2) {
                zone("Stay quiet", fill: Color.primary.opacity(0.08), text: .secondary)
                    .frame(width: max(0, w * ask - 2))
                zone("Ask", fill: Brand.accent.opacity(0.2), text: Brand.accent)
                    .frame(width: max(0, w * (auto - ask) - 2))
                zone("Auto", fill: Brand.signal.opacity(0.22), text: Brand.signal)
            }
            .clipShape(Capsule())
        }
        .frame(height: 24)
        .animation(.snappy, value: ask)
        .animation(.snappy, value: auto)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Below \(Int(ask * 100)) stays quiet, from \(Int(ask * 100)) asks, from \(Int(auto * 100)) acts automatically")
    }

    private func zone(_ title: String, fill: Color, text: Color) -> some View {
        ZStack {
            Rectangle().fill(fill)
            Text(title).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(text).lineLimit(1)
        }
    }
}

/// A capsule label for menus that pick a value (purpose, role).
private struct ChipLabel: View {
    let text: String
    let symbol: String
    var tint: Color = Brand.accent

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold))
            Text(text).font(.system(size: 11.5, weight: .semibold)).lineLimit(1)
            Image(systemName: "chevron.up.chevron.down").font(.system(size: 7.5, weight: .bold)).opacity(0.6)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(Capsule().fill(tint.opacity(0.13)))
    }
}

/// A white-on-ink capsule button for the hero.
private struct HeroButton: View {
    let title: String
    let symbol: String
    var prominent = false
    var tint: Color = Brand.accent
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(Capsule().fill(prominent ? AnyShapeStyle(tint.gradient) : AnyShapeStyle(.white.opacity(hovering ? 0.2 : 0.13))))
                .overlay(Capsule().strokeBorder(.white.opacity(prominent ? 0.25 : 0.1), lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// An inline notice with an icon, two lines, and one action.
private struct NoticeCard<Action: View>: View {
    let symbol: String
    var tint: Color = .orange
    let title: String
    let detail: String
    @ViewBuilder var action: Action

    var body: some View {
        HStack(spacing: 12) {
            IconTile(symbol: symbol, tint: tint, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            action
        }
        .padding(14)
        .background {
            let shape = RoundedRectangle(cornerRadius: Brand.radiusCard, style: .continuous)
            shape.fill(tint.opacity(0.08)).overlay(shape.strokeBorder(tint.opacity(0.25), lineWidth: 1))
        }
    }
}

/// Title + explanation on the left, the control on the right.
private struct SettingRow<Control: View>: View {
    let title: String
    let detail: String
    @ViewBuilder var control: Control

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            control
        }
        .padding(16)
    }
}

/// One live source: identity, what the classifier hears (against your thresholds), what
/// the policy decided and why, shadow-model advice, and the suggestion controls inline.
private struct SourceCard: View {
    let assistant: ListeningAssistant
    let source: ListeningSource
    @Environment(AppStore.self) private var store

    private var evidence: ListeningEvidence? { assistant.evidence[source.id] }
    private var decision: ListeningDecision? { assistant.decisions.first { $0.sourceID == source.id } }

    private var actionStyle: (title: String, symbol: String, tint: Color, neutral: Bool) {
        switch decision?.action {
        case .suggest: return ("Suggestion ready", "sparkles", Brand.accent, false)
        case .automatic: return ("Moving automatically", "arrow.triangle.branch", Brand.signal, false)
        case .callCandidate: return ("Is this a call?", "phone.arrow.up.right", Brand.call, false)
        default: return ("Keeping the current output", "checkmark", Brand.accent, true)
        }
    }

    var body: some View {
        let style = actionStyle
        let kind = evidence?.kind ?? decision?.kind ?? .unknown
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 22) {
                // What it is and what it sounds like.
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 11) {
                        AppIcon(bundleID: source.id, name: source.name, size: 34)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(source.name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                            Label(source.purpose.title, systemImage: source.purpose.symbol)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 6)
                        if source.runningInput {
                            Tag(text: "Mic in use", symbol: "mic.fill", tint: Brand.call)
                                .help("This app has active audio input. Only metadata is read; no microphone audio.")
                        }
                        if evidence == nil {
                            Tag(text: kind.title, symbol: kind.symbol, tint: kind.tint)
                        }
                    }
                    if let evidence {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 6) {
                                Tag(text: evidence.kind.title, symbol: evidence.kind.symbol, tint: evidence.kind.tint, filled: true)
                                Text("heard as \(evidence.label.replacingOccurrences(of: "_", with: " "))")
                                    .font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Text("\(Int(evidence.score * 100))")
                                    .font(.system(size: 14, weight: .bold, design: .rounded).monospacedDigit())
                                    + Text(" /100").font(.caption2).foregroundColor(.secondary)
                            }
                            ConfidenceBar(score: evidence.score, suggest: assistant.configuration.suggestionScore,
                                          automatic: assistant.configuration.automaticScore, tint: evidence.kind.tint)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                // What the policy decided, and why.
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: style.symbol)
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(style.neutral ? Color.primary.opacity(0.55) : Color.white)
                            .frame(width: 26, height: 26)
                            .background(Circle().fill(style.neutral ? AnyShapeStyle(Color.primary.opacity(0.08)) : AnyShapeStyle(style.tint.gradient)))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(style.title).font(.system(size: 13, weight: .semibold))
                            Text(decision?.reason ?? "Waiting for activity. No change is pending.")
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if let uid = decision?.targetUID, let name = assistant.outputs.first(where: { $0.id == uid })?.name {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.right").font(.system(size: 9, weight: .bold))
                                    Text(name).lineLimit(1)
                                }
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Brand.accent)
                                .padding(.horizontal, 9).padding(.vertical, 3)
                                .background(Capsule().fill(Brand.accent.opacity(0.12)))
                                .padding(.top, 4)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    if assistant.providerAudioResults[source.id] != nil || assistant.providerAdvice[source.id] != nil {
                        VStack(alignment: .leading, spacing: 3) {
                            if let result = assistant.providerAudioResults[source.id] {
                                Label("\(result.provider) · \(Int(result.inferenceMilliseconds)) ms · app output only",
                                      systemImage: "cpu")
                            }
                            if let advice = assistant.providerAdvice[source.id] {
                                Label("Shadow \(advice.provider): \(advice.action.rawValue.replacingOccurrences(of: "_", with: " ")) · \(Int(advice.confidence * 100))/100 · \(advice.reason)",
                                      systemImage: "eye")
                                if let rejection = advice.policyRejection {
                                    Label("Withheld: \(rejection)", systemImage: "hand.raised")
                                }
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.04)))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let decision, decision.action == .suggest || decision.action == .callCandidate {
                ListeningSuggestionControls(assistant: assistant, decision: decision)
                    .id("\(decision.sourceID)-\(decision.kind.rawValue)-\(decision.action.rawValue)")
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Brand.accent.opacity(0.07)))
            }
        }
        .padding(18)
        .brandCard(padding: 0)
        .overlay {
            if decision?.action == .suggest || decision?.action == .callCandidate {
                RoundedRectangle(cornerRadius: Brand.radiusCard, style: .continuous)
                    .strokeBorder(style.tint.opacity(0.4), lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
    }
}

/// One output: its job, whether automation may use it, priority, and a test tone.
private struct OutputTile: View {
    let assistant: ListeningAssistant
    let preference: OutputPreference
    let device: AudioDeviceInfo?
    let isSystemOutput: Bool
    @State private var editedName = ""
    @FocusState private var editing: Bool

    private var assignable: Bool { preference.role != .unassigned && preference.role != .excluded }
    private var testing: Bool { assistant.testingOutputUID == preference.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                IconTile(symbol: preference.role.symbol, tint: preference.role.tint, size: 42, filled: preference.approved)
                VStack(alignment: .leading, spacing: 2) {
                    TextField("Friendly name", text: $editedName)
                        .textFieldStyle(.plain)
                        .font(.system(size: 14.5, weight: .semibold))
                        .focused($editing)
                        .onSubmit(saveName)
                        .help("Rename. Saved on Return.")
                    HStack(spacing: 5) {
                        if let device {
                            Text("\(device.transportType) · \(device.channels) ch")
                        } else {
                            Text("Disconnected").foregroundStyle(.orange)
                        }
                        if isSystemOutput { Text("· System output") }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Button {
                    assistant.testOutput(uid: preference.id)
                } label: {
                    Group {
                        if testing {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "play.fill").font(.system(size: 11, weight: .bold))
                        }
                    }
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(Color.primary.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .disabled(device == nil || assistant.testingOutputUID != nil)
                .help("Play a short, quiet 440 Hz tone on this output only")
                .accessibilityLabel("Test sound on \(preference.name)")
            }

            HStack(spacing: 8) {
                Menu {
                    Picker("Job", selection: Binding(get: { preference.role }, set: { value in
                        var p = preference; p.role = value
                        if value == .unassigned || value == .excluded { p.approved = false }
                        assistant.setOutput(p)
                    })) {
                        ForEach(OutputRole.allCases) { Label($0.title, systemImage: $0.symbol).tag($0) }
                    }
                    .pickerStyle(.inline)
                } label: {
                    ChipLabel(text: preference.role.shortTitle, symbol: preference.role.symbol, tint: preference.role.tint)
                }
                .chromelessMenu()
                .menuIndicator(.hidden)
                .fixedSize()
                Spacer(minLength: 4)
                Text("Use automatically").font(.caption).foregroundStyle(assignable ? Color.primary : Color.secondary)
                Toggle("", isOn: Binding(get: { preference.approved }, set: { value in
                    var p = preference; p.approved = value; assistant.setOutput(p)
                }))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .disabled(!assignable)
            }

            HStack(spacing: 8) {
                Text("Priority").font(.caption).foregroundStyle(.secondary)
                Stepper(value: Binding(get: { preference.priority }, set: {
                    var p = preference; p.priority = $0; assistant.setOutput(p)
                }), in: 0...9) {
                    Text("\(preference.priority + 1)")
                        .font(.system(size: 12, weight: .bold, design: .rounded).monospacedDigit())
                }
                .controlSize(.small)
                Spacer()
                if let device, preference.role == .unassigned, device.outputRoleHint != .unassigned {
                    Label("Looks like \(device.outputRoleHint.shortTitle.lowercased())", systemImage: "lightbulb")
                        .font(.caption).foregroundStyle(.orange)
                        .help("A hardware hint, not a guarantee. A dock's audio port may have nothing plugged in.")
                }
            }
        }
        .padding(16)
        .brandCard(padding: 0)
        .overlay {
            if !assignable {
                RoundedRectangle(cornerRadius: Brand.radiusCard, style: .continuous)
                    .strokeBorder(Color.orange.opacity(preference.role == .unassigned ? 0.35 : 0), lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .onAppear { editedName = preference.name }
        .onChange(of: preference.name) { _, value in if !editing { editedName = value } }
        .onChange(of: editing) { _, focused in if !focused, editedName != preference.name { saveName() } }
    }

    private func saveName() {
        var p = preference
        p.name = editedName.trimmingCharacters(in: .whitespaces).isEmpty ? preference.name : editedName
        assistant.setOutput(p)
    }
}

/// One profile: name, active state, and the four role mappings, each showing the device
/// that would receive that audio right now.
private struct ProfileCard: View {
    let assistant: ListeningAssistant
    let profile: ListeningProfile
    let resolve: (OutputRole) -> OutputPreference?
    @State private var name = ""

    @FocusState private var editingName: Bool

    private var isActive: Bool { assistant.configuration.activeProfileID == profile.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                IconTile(symbol: "person.crop.rectangle.stack.fill", tint: isActive ? Brand.accent : Brand.neutral, size: 32, filled: isActive)
                TextField("Profile name", text: $name)
                    .textFieldStyle(.plain)
                    .font(.system(size: 16, weight: .bold, design: .rounded))
                    .focused($editingName)
                    .onSubmit(saveName)
                    .onChange(of: editingName) { _, focused in if !focused { saveName() } }
                    .help("Rename. Saved on Return.")
                if isActive {
                    Tag(text: "Active", tint: Brand.accent, filled: true)
                } else {
                    Button("Use This Profile") { assistant.update { $0.activeProfileID = profile.id } }
                        .controlSize(.small)
                }
                Spacer(minLength: 4)
                if assistant.configuration.profiles.count > 1 {
                    Button(role: .destructive) {
                        assistant.update { c in
                            c.profiles.removeAll { $0.id == profile.id }; c.rules.removeAll { $0.profileID == profile.id }
                            if c.activeProfileID == profile.id { c.activeProfileID = c.profiles[0].id }
                        }
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help("Delete this profile and its remembered choices")
                }
            }
            VStack(spacing: 8) {
                mapping("Music", symbol: "music.note", tint: Brand.accent, key: \.musicOutput)
                mapping("Spoken audio", symbol: "person.wave.2.fill", tint: Brand.speech, key: \.speechOutput)
                mapping("Calls", symbol: "phone.fill", tint: Brand.call, key: \.callOutput)
                mapping("If no call output", symbol: "arrow.uturn.down", tint: Brand.neutral, key: \.callFallback)
            }
        }
        .padding(16)
        .brandCard(padding: 0)
        .overlay {
            RoundedRectangle(cornerRadius: Brand.radiusCard, style: .continuous)
                .strokeBorder(Brand.accent.opacity(isActive ? 0.45 : 0), lineWidth: 1.5)
                .allowsHitTesting(false)
        }
        .onAppear { name = profile.name }
    }

    private func saveName() {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard trimmed != profile.name else { return }
        set(\.name, trimmed.isEmpty ? profile.name : trimmed)
        if trimmed.isEmpty { name = profile.name }
    }

    private func mapping(_ title: String, symbol: String, tint: Color, key: WritableKeyPath<ListeningProfile, OutputRole>) -> some View {
        let role = profile[keyPath: key]
        let target = resolve(role)
        return HStack(spacing: 10) {
            IconTile(symbol: symbol, tint: tint, size: 26)
            Text(title).font(.system(size: 13, weight: .medium)).frame(width: 130, alignment: .leading)
            Image(systemName: "arrow.right").font(.system(size: 10, weight: .bold)).foregroundStyle(.tertiary)
            Menu {
                Picker(title, selection: Binding(get: { role }, set: { set(key, $0) })) {
                    ForEach(OutputRole.allCases.filter { $0 != .unassigned && $0 != .excluded }) {
                        Label($0.title, systemImage: $0.symbol).tag($0)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                ChipLabel(text: role.shortTitle, symbol: role.symbol, tint: role.tint)
            }
            .chromelessMenu()
            .menuIndicator(.hidden)
            .fixedSize()
            Spacer(minLength: 8)
            if let target {
                Text(target.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            } else {
                Label("No approved output", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
                    .help("Approve an output with this job in Outputs.")
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.035)))
    }

    private func set<T>(_ key: WritableKeyPath<ListeningProfile, T>, _ value: T) {
        assistant.update { c in
            if let i = c.profiles.firstIndex(where: { $0.id == profile.id }) { c.profiles[i][keyPath: key] = value }
        }
    }
}
