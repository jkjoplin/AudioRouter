import SwiftUI

/// The main window: a sidebar with live status on every destination (what's playing, what
/// the assistant is doing, what still needs a permission) and the chosen pane beside it.
struct MainWindowView: View {
    @Environment(AppStore.self) private var store

    enum Pane: String, CaseIterable, Identifiable {
        case routes = "Routes"
        case listening = "Listening Assistant"
        case hotkeys = "Volume Hotkeys"
        case permissions = "Permissions"
        var id: String { rawValue }
        var title: String {
            switch self {
            case .routes: return "Mixer"
            case .listening: return "Assistant"
            case .hotkeys: return "Volume Hotkeys"
            case .permissions: return "Permissions"
            }
        }
        var icon: String {
            switch self {
            case .routes: return "slider.vertical.3"
            case .listening: return "sparkles"
            case .hotkeys: return "keyboard"
            case .permissions: return "lock.shield"
            }
        }
    }

    var body: some View {
        @Bindable var store = store
        NavigationSplitView {
            List(selection: $store.selectedMainPane) {
                Section {
                    sidebarRow(.routes)
                    sidebarRow(.listening)
                }
                Section("Setup") {
                    sidebarRow(.hotkeys)
                    sidebarRow(.permissions)
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 260)
            .safeAreaInset(edge: .top) { sidebarBrand }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 6) {
                    PermissionsBadge()
                    // Settings is otherwise reachable only via ⌘, or the menu bar.
                    SettingsLink {
                        Label("Settings", systemImage: "gearshape")
                            .font(.system(size: 12.5, weight: .medium))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .help("Open Settings (⌘,)")
                }
                .padding(10)
            }
        } detail: {
            Group {
                switch store.selectedMainPane ?? .routes {
                case .routes: RoutesView()
                case .listening: ListeningAssistantView(assistant: store.listening)
                case .hotkeys: HotkeyBindingsView()
                case .permissions: PermissionsView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onAppear {
            store.refreshDevices()
            store.refreshPermissions()
            store.setProcessMonitorFast(true, reason: "window")
        }
        .onDisappear { store.setProcessMonitorFast(false, reason: "window") }
    }

    private func sidebarRow(_ pane: Pane) -> some View {
        HStack(spacing: 9) {
            Image(systemName: pane.icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Brand.accent)
                .frame(width: 24, height: 24)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Brand.accent.opacity(0.14)))
            Text(pane.title)
                .font(.system(size: 13, weight: .medium))
            Spacer(minLength: 4)
            status(for: pane)
        }
        .padding(.vertical, 2)
        .tag(pane)
    }

    @ViewBuilder
    private func status(for pane: Pane) -> some View {
        switch pane {
        case .routes:
            let playing = store.router.routes.filter { store.isAppProducingAudio($0) }.count
            if playing > 0 {
                HStack(spacing: 4) {
                    Circle().fill(Brand.signal).frame(width: 6, height: 6)
                    Text("\(playing)").font(.system(size: 11, weight: .semibold).monospacedDigit())
                }
                .foregroundStyle(Brand.signal)
                .help("\(playing) app\(playing == 1 ? "" : "s") playing")
            } else if !store.router.routes.isEmpty {
                count(store.router.routes.count)
            }
        case .listening:
            let assistant = store.listening
            if !assistant.configuration.enabled {
                Text("Off").font(.system(size: 11, weight: .medium)).foregroundStyle(.tertiary)
            } else if assistant.onCall {
                Image(systemName: "phone.fill").font(.system(size: 10, weight: .bold)).foregroundStyle(Brand.call)
                    .help("Call priority")
            } else if assistant.pending != nil {
                Circle().fill(Brand.accent).frame(width: 7, height: 7).help("A suggestion is waiting")
            } else {
                Image(systemName: "waveform").font(.system(size: 10, weight: .bold)).foregroundStyle(Brand.accent)
                    .help("Listening")
            }
        case .hotkeys:
            if !store.hotkeyBindings.isEmpty { count(store.hotkeyBindings.count) }
        case .permissions:
            if !store.permissions.audioCapture || !store.permissions.accessibility {
                Image(systemName: "exclamationmark.circle.fill").font(.system(size: 12)).foregroundStyle(.orange)
            } else {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 12)).foregroundStyle(Brand.call)
            }
        }
    }

    private func count(_ n: Int) -> some View {
        Text("\(n)")
            .font(.system(size: 11, weight: .semibold).monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Capsule().fill(Color.primary.opacity(0.08)))
    }

    private var sidebarBrand: some View {
        HStack(spacing: 10) {
            BrandBadge(size: 30)
            VStack(alignment: .leading, spacing: 0) {
                Text("Audio Router")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                Text(sidebarCaption)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 8)
    }

    private var sidebarCaption: String {
        let routes = store.router.routes.count
        guard routes > 0 else { return "No routes yet" }
        return "\(routes) app\(routes == 1 ? "" : "s") routed"
    }
}

/// Compact warning chip in the sidebar when a permission is missing.
private struct PermissionsBadge: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        let missing = !store.permissions.audioCapture || !store.permissions.accessibility
        if missing {
            Button {
                store.selectedMainPane = .permissions
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "lock.trianglebadge.exclamationmark.fill").foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(!store.permissions.audioCapture ? "Audio access needed" : "Volume keys need access")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("Open Permissions").font(.system(size: 10.5)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.orange.opacity(0.12)))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.orange.opacity(0.25), lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
        }
    }
}
