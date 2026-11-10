import SwiftUI

/// The Mixer's map: every routed app on the left, the outputs they reach on the right, and
/// the actual patch between them. Paths carry travelling signal beads while audio flows,
/// fade while idle, and dash while muted; a second output draws as a dashed branch. The
/// last left node, "Everything else", ties unrouted audio to the system output so the
/// default path is visible too.
struct SignalFlowView: View {
    @Environment(AppStore.self) private var store
    let routes: [AudioRouter.ActiveRoute]
    var onSelect: (String) -> Void = { _ in }

    private let rowHeight: CGFloat = 36
    private let otherAppsID = "__everything_else__"

    /// Outputs in play: every primary/secondary target, plus the system output.
    private var outputs: [AudioDeviceInfo] {
        var seen = Set<String>()
        var list: [AudioDeviceInfo] = []
        func add(_ device: AudioDeviceInfo?) {
            guard let device, seen.insert(device.uid).inserted else { return }
            list.append(store.devices.first { $0.uid == device.uid } ?? device)
        }
        for route in routes.sorted(by: { $0.targetDevice.name < $1.targetDevice.name }) {
            add(route.targetDevice)
        }
        for route in routes { add(route.secondaryDevice) }
        add(store.devices.first { $0.uid == store.systemOutputUID })
        return list
    }

    /// Apps ordered by their output's row, so paths cross as little as possible.
    private var apps: [AudioRouter.ActiveRoute] {
        let order = Dictionary(uniqueKeysWithValues: outputs.enumerated().map { ($1.uid, $0) })
        return routes.sorted {
            let a = order[$0.targetDevice.uid] ?? 0, b = order[$1.targetDevice.uid] ?? 0
            return a != b ? a < b : $0.displayName.lowercased() < $1.displayName.lowercased()
        }
    }

    var body: some View {
        let outputs = self.outputs
        let apps = self.apps
        let leftCount = apps.count + 1
        let rows = max(leftCount, outputs.count)
        let height = CGFloat(rows) * rowHeight

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                SectionLabel("Signal flow")
                Spacer()
                legend
            }
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    ForEach(apps) { route in appNode(route) }
                    otherAppsNode
                }
                .frame(width: 196, height: height)

                LiveLevel(engines: routes.map(\.engine)) { _ in
                    Canvas { context, size in
                        draw(in: &context, size: size, apps: apps, outputs: outputs, height: height)
                    }
                }
                .frame(minWidth: 70, maxWidth: .infinity)
                .frame(height: height)
                .accessibilityHidden(true)

                VStack(spacing: 0) {
                    ForEach(outputs, id: \.uid) { device in outputNode(device) }
                }
                .frame(width: 214, height: height)
            }
        }
        .padding(16)
        .brandCard(padding: 0)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Signal flow")
    }

    // MARK: Nodes

    private func appNode(_ route: AudioRouter.ActiveRoute) -> some View {
        let running = store.isAppRunning(route)
        return Button { onSelect(route.id) } label: {
            HStack(spacing: 8) {
                AppIcon(bundleID: route.bundleID, name: route.displayName, size: 20)
                    .saturation(running ? 1 : 0.15)
                    .opacity(running ? 1 : 0.6)
                Text(route.displayName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(running ? Color.primary : Color.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if route.isMuted {
                    Image(systemName: "speaker.slash.fill").font(.system(size: 9)).foregroundStyle(.orange)
                }
                connector(active: running && !route.isMuted)
            }
            .padding(.leading, 8)
            .frame(height: rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(FlowNodeButtonStyle())
        .help("Show \(route.displayName) in the mixer")
        .contextMenu { sendToMenu(route) }
    }

    private var otherAppsNode: some View {
        HStack(spacing: 8) {
            Image(systemName: "square.grid.2x2")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.tertiary)
                .frame(width: 20, height: 20)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.primary.opacity(0.06)))
            Text("Everything else")
                .font(.system(size: 12))
                .foregroundStyle(.tertiary)
            Spacer(minLength: 4)
            connector(active: false)
        }
        .padding(.leading, 8)
        .frame(height: rowHeight)
        .help("Apps you haven't routed play on the system output.")
    }

    private func outputNode(_ device: AudioDeviceInfo) -> some View {
        let isSystem = device.uid == store.systemOutputUID
        let count = routes.filter { $0.targetDevice.uid == device.uid || $0.secondaryDevice?.uid == device.uid }.count
        return HStack(spacing: 8) {
            connector(active: count > 0)
            Image(systemName: deviceSymbol(for: device.transportType))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(count > 0 ? Brand.accent : Color.secondary)
                .frame(width: 22, height: 22)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill((count > 0 ? Brand.accent : Color.primary).opacity(0.12)))
            VStack(alignment: .leading, spacing: 0) {
                Text(device.name)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if isSystem {
                    Text("System output")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.trailing, 6)
        .frame(height: rowHeight)
    }

    private func connector(active: Bool) -> some View {
        Circle()
            .fill(active ? AnyShapeStyle(Brand.controlFill) : AnyShapeStyle(Color.primary.opacity(0.18)))
            .frame(width: 8, height: 8)
            .overlay(Circle().strokeBorder(.white.opacity(active ? 0.5 : 0), lineWidth: 1))
    }

    @ViewBuilder
    private func sendToMenu(_ route: AudioRouter.ActiveRoute) -> some View {
        Menu("Send \(route.displayName) To") {
            ForEach(store.devices, id: \.uid) { device in
                Button {
                    retarget(route, to: device.uid)
                } label: {
                    if device.uid == route.targetDevice.uid && !route.followsSystemDefault {
                        Label(device.name, systemImage: "checkmark")
                    } else {
                        Text(device.name)
                    }
                }
            }
        }
    }

    private func retarget(_ route: AudioRouter.ActiveRoute, to uid: String) {
        guard uid != route.targetDevice.uid || route.followsSystemDefault else { return }
        do {
            _ = try store.router.addRoute(appIdentifier: route.appIdentifier, deviceUIDOrName: uid,
                                          secondaryDeviceUIDOrName: route.secondaryIntentUID,
                                          volume: route.volume, allowBoost: route.allowBoost,
                                          muted: route.isMuted)
        } catch {
            store.reportRouteError(AppStore.routeErrorMessage(error))
        }
    }

    // MARK: Legend

    private var legend: some View {
        HStack(spacing: 12) {
            legendItem("Playing") {
                Capsule().fill(LinearGradient(colors: [Brand.accent, Brand.signal], startPoint: .leading, endPoint: .trailing))
                    .frame(width: 16, height: 3)
            }
            legendItem("Idle") {
                Capsule().fill(Color.primary.opacity(0.25)).frame(width: 16, height: 2)
            }
            legendItem("Muted / 2nd output") {
                Path { p in p.move(to: CGPoint(x: 0, y: 1.5)); p.addLine(to: CGPoint(x: 16, y: 1.5)) }
                    .stroke(Color.primary.opacity(0.35), style: StrokeStyle(lineWidth: 1.5, dash: [3, 2.5]))
                    .frame(width: 16, height: 3)
            }
        }
    }

    private func legendItem<S: View>(_ title: String, @ViewBuilder swatch: () -> S) -> some View {
        HStack(spacing: 5) {
            swatch()
            Text(title).font(.system(size: 10)).foregroundStyle(.secondary)
        }
    }

    // MARK: Drawing

    private func y(_ index: Int, of count: Int, height: CGFloat) -> CGFloat {
        let top = (height - CGFloat(count) * rowHeight) / 2
        return top + (CGFloat(index) + 0.5) * rowHeight
    }

    private func curve(from a: CGPoint, to b: CGPoint) -> Path {
        var p = Path()
        p.move(to: a)
        let mid = (a.x + b.x) / 2
        p.addCurve(to: b, control1: CGPoint(x: mid, y: a.y), control2: CGPoint(x: mid, y: b.y))
        return p
    }

    private func point(on a: CGPoint, _ b: CGPoint, t: CGFloat) -> CGPoint {
        let mid = (a.x + b.x) / 2
        let c1 = CGPoint(x: mid, y: a.y), c2 = CGPoint(x: mid, y: b.y)
        let u = 1 - t
        let w0 = u * u * u, w1 = 3 * u * u * t, w2 = 3 * u * t * t, w3 = t * t * t
        return CGPoint(x: w0 * a.x + w1 * c1.x + w2 * c2.x + w3 * b.x,
                       y: w0 * a.y + w1 * c1.y + w2 * c2.y + w3 * b.y)
    }

    private func draw(in context: inout GraphicsContext, size: CGSize, apps: [AudioRouter.ActiveRoute],
                      outputs: [AudioDeviceInfo], height: CGFloat) {
        let leftCount = apps.count + 1
        let index = Dictionary(uniqueKeysWithValues: outputs.enumerated().map { ($1.uid, $0) })
        let now = Date().timeIntervalSinceReferenceDate
        let x0: CGFloat = 0, x1 = size.width

        // Everything else → system output: the quiet default path.
        if let sys = store.systemOutputUID, let j = index[sys] {
            let a = CGPoint(x: x0, y: y(apps.count, of: leftCount, height: height))
            let b = CGPoint(x: x1, y: y(j, of: outputs.count, height: height))
            context.stroke(curve(from: a, to: b), with: .color(.primary.opacity(0.13)),
                           style: StrokeStyle(lineWidth: 1.2, lineCap: .round, dash: [2, 3]))
        }

        for (i, route) in apps.enumerated() {
            let a = CGPoint(x: x0, y: y(i, of: leftCount, height: height))
            let running = store.isAppRunning(route)
            let level = min(1, CGFloat(route.engine.currentLevel) * 3)
            let live = running && !route.isMuted && level > 0.005

            if let j = index[route.targetDevice.uid] {
                let b = CGPoint(x: x1, y: y(j, of: outputs.count, height: height))
                let path = curve(from: a, to: b)
                if live {
                    context.stroke(path, with: .linearGradient(Gradient(colors: [Brand.accent, Brand.signal]),
                                                               startPoint: a, endPoint: b),
                                   style: StrokeStyle(lineWidth: 2 + level * 1.5, lineCap: .round))
                    var glow = context
                    glow.addFilter(.blur(radius: 4))
                    glow.stroke(path, with: .color(Brand.signal.opacity(0.35 * Double(level))),
                                style: StrokeStyle(lineWidth: 5, lineCap: .round))
                    let phase = CGFloat(now.truncatingRemainder(dividingBy: 1.4) / 1.4)
                    for offset in [0.0, 0.5] as [CGFloat] {
                        let t = (phase + offset).truncatingRemainder(dividingBy: 1)
                        let p = point(on: a, b, t: t)
                        // A teal bead with a white core reads on both light and dark.
                        let r: CGFloat = 3.4, core: CGFloat = 1.5
                        context.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)),
                                     with: .color(Brand.signal))
                        context.fill(Path(ellipseIn: CGRect(x: p.x - core, y: p.y - core, width: core * 2, height: core * 2)),
                                     with: .color(.white))
                    }
                } else if route.isMuted {
                    context.stroke(path, with: .color(.orange.opacity(0.45)),
                                   style: StrokeStyle(lineWidth: 1.4, lineCap: .round, dash: [4, 3]))
                } else {
                    context.stroke(path, with: .color(.primary.opacity(running ? 0.26 : 0.12)),
                                   style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                }
            }
            if let secondary = route.secondaryDevice, let k = index[secondary.uid] {
                let b = CGPoint(x: x1, y: y(k, of: outputs.count, height: height))
                context.stroke(curve(from: a, to: b),
                               with: .color((live ? Brand.signal : Color.primary).opacity(live ? 0.7 : 0.22)),
                               style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [5, 4]))
            }
        }
    }
}

/// Hover wash for the clickable app nodes.
private struct FlowNodeButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        HoverWash(pressed: configuration.isPressed) { configuration.label }
    }
}

private struct HoverWash<Content: View>: View {
    let pressed: Bool
    @ViewBuilder var content: Content
    @State private var hovering = false

    var body: some View {
        content
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.primary.opacity(pressed ? 0.1 : hovering ? 0.055 : 0)))
            .onHover { hovering = $0 }
    }
}
