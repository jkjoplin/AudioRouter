import SwiftUI

/// The main setup window: a sidebar selecting Routes, Volume Hotkeys, or
/// Permissions, with the chosen pane in the detail area.
struct MainWindowView: View {
    @Environment(AppStore.self) private var store

    enum Pane: String, CaseIterable, Identifiable {
        case routes = "Routes"
        case hotkeys = "Volume Hotkeys"
        case permissions = "Permissions"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .routes: return "arrow.triangle.branch"
            case .hotkeys: return "keyboard"
            case .permissions: return "lock.shield"
            }
        }
    }

    var body: some View {
        @Bindable var store = store
        NavigationSplitView {
            List(Pane.allCases, selection: $store.selectedMainPane) { pane in
                Label(pane.rawValue, systemImage: pane.icon)
                    .font(.system(size: 13, weight: .medium))
                    .tag(pane)
            }
            .navigationSplitViewColumnWidth(min: 198, ideal: 214, max: 250)
            .safeAreaInset(edge: .top) { sidebarBrand }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 4) {
                    PermissionsBadge()
                    // Settings is otherwise reachable only via ⌘, or the menu-bar
                    // dropdown — give the main window its own way in.
                    SettingsLink {
                        Label("Settings", systemImage: "gearshape")
                            .font(.system(size: 13, weight: .medium))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
                    .help("Open Settings (⌘,)")
                }
                .padding(10)
            }
        } detail: {
            Group {
                switch store.selectedMainPane ?? .routes {
                case .routes: RoutesView()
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

    private var sidebarBrand: some View {
        HStack(spacing: 9) {
            BrandBadge(size: 28)
            Text("Audio Router")
                .font(.system(size: 15, weight: .semibold))
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 6)
    }
}

/// Compact warning chip in the sidebar when a permission is missing.
private struct PermissionsBadge: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        let missing = !store.permissions.audioCapture || !store.permissions.accessibility
        if missing {
            HStack(spacing: 7) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(!store.permissions.audioCapture ? "Audio permission needed" : "Hotkeys need Accessibility")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(9)
            .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: Brand.radiusControl, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Brand.radiusControl, style: .continuous)
                    .strokeBorder(.orange.opacity(0.25), lineWidth: 1)
            )
        }
    }
}
