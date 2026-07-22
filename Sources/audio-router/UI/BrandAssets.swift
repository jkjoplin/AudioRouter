import SwiftUI
import AppKit

/// Rasterizes the SwiftUI brand views into the bitmap forms macOS needs:
/// the template menu-bar glyph, the Dock/Finder `.icns`, and developer preview
/// PNGs (so the visual design can be reviewed without launching the GUI).
///
/// Everything renders from the same SwiftUI sources as the live UI, so the icon,
/// menu-bar glyph, and in-app mark can never drift apart.
@MainActor
enum BrandAssets {

    // MARK: Menu-bar glyph

    /// A monochrome, template `NSImage` of the routing mark for `MenuBarExtra`.
    /// `isTemplate` lets macOS tint it for the active menu-bar appearance. If the
    /// render ever fails, fall back to a visible SF Symbol (never an empty image —
    /// that would leave an invisible, undiscoverable menu-bar item).
    static let menuBarIcon: NSImage = {
        let pt: CGFloat = 16
        let view = RouterMark(tint: .black, accent: .black, weight: 0.09)
            .padding(pt * 0.06)
        let image = render(view, pixels: pt, scale: 3)
            ?? NSImage(systemSymbolName: "point.3.connected.trianglepath.dotted",
                       accessibilityDescription: "Audio Router")
            ?? NSImage(size: NSSize(width: pt, height: pt))
        image.isTemplate = true
        image.size = NSSize(width: pt, height: pt)
        return image
    }()

    // MARK: App icon

    /// The app icon as an `NSImage` at a point size (for in-app hero use).
    static func appIcon(points: CGFloat) -> NSImage {
        render(AppIconView(), pixels: points, scale: 2) ?? NSImage(size: NSSize(width: points, height: points))
    }

    /// Renders `AppIconView` at every iconset resolution and runs `iconutil` to
    /// produce a real `.icns`. Returns the output path on success.
    @discardableResult
    static func generateICNS(to outURL: URL) throws -> URL {
        let fm = FileManager.default
        let iconset = fm.temporaryDirectory.appendingPathComponent("AudioRouter-\(UUID().uuidString).iconset")
        try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: iconset) }

        let entries: [(name: String, px: CGFloat)] = [
            ("icon_16x16",      16), ("icon_16x16@2x",    32),
            ("icon_32x32",      32), ("icon_32x32@2x",    64),
            ("icon_128x128",   128), ("icon_128x128@2x", 256),
            ("icon_256x256",   256), ("icon_256x256@2x", 512),
            ("icon_512x512",   512), ("icon_512x512@2x", 1024),
        ]
        for entry in entries {
            guard let cg = renderCG(AppIconView(), pixels: entry.px) else {
                throw AssetError.renderFailed("icon at \(Int(entry.px))px")
            }
            try writePNG(cg, to: iconset.appendingPathComponent("\(entry.name).png"))
        }

        try fm.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
        proc.arguments = ["-c", "icns", iconset.path, "-o", outURL.path]
        let errPipe = Pipe()
        proc.standardError = errPipe
        try proc.run(); proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            let stderr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw AssetError.iconutilFailed(proc.terminationStatus, stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return outURL
    }

    // MARK: Developer previews

    /// Writes a gallery of brand views to PNGs so the design can be inspected
    /// (and iterated on) without a running GUI. Returns the directory.
    @discardableResult
    static func writePreviews(to dir: URL) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        func dump(_ name: String, _ cg: CGImage?) throws {
            guard let cg else { throw AssetError.renderFailed(name) }
            try writePNG(cg, to: dir.appendingPathComponent("\(name).png"))
        }

        try dump("icon-512", renderCG(AppIconView(), pixels: 512))
        try dump("icon-128", renderCG(AppIconView(), pixels: 128))
        try dump("mark-dark", renderCG(
            RouterMark(tint: .black, accent: Brand.accent).padding(40),
            pixels: 256, background: .white))
        try dump("badge", renderCG(BrandBadge(size: 120).padding(20), pixels: 160, background: .white))
        try dump("menubar", renderCG(
            RouterMark(tint: .black, accent: .black, weight: 0.085).padding(6),
            pixels: 64, background: .white))

        // The full design board, in both appearances.
        try dump("gallery-light", renderSized(
            BrandGallery().environment(\.colorScheme, .light), size: CGSize(width: 870, height: 720)))
        try dump("gallery-dark", renderSized(
            BrandGallery().environment(\.colorScheme, .dark), size: CGSize(width: 870, height: 720)))
        return dir
    }

    // MARK: - Rendering core

    private static func render<V: View>(_ view: V, pixels: CGFloat, scale: CGFloat) -> NSImage? {
        let renderer = ImageRenderer(content: view.frame(width: pixels, height: pixels))
        renderer.scale = scale
        return renderer.nsImage
    }

    /// A crisp CGImage at an exact pixel size (scale baked in via a 1× render of a
    /// `pixels`-sized frame — vector content stays sharp at any resolution).
    private static func renderCG<V: View>(_ view: V, pixels: CGFloat, background: Color? = nil) -> CGImage? {
        let content = view.frame(width: pixels, height: pixels)
        let renderer: ImageRenderer<AnyView>
        if let background {
            renderer = ImageRenderer(content: AnyView(
                ZStack { background; content }.frame(width: pixels, height: pixels)
            ))
        } else {
            renderer = ImageRenderer(content: AnyView(content))
        }
        renderer.scale = 1
        renderer.isOpaque = background != nil
        return renderer.cgImage
    }

    /// Renders a view at an explicit (non-square) size with an opaque window-ish
    /// background — for full-surface design-board previews.
    private static func renderSized<V: View>(_ view: V, size: CGSize) -> CGImage? {
        let renderer = ImageRenderer(content:
            view.frame(width: size.width, height: size.height))
        renderer.scale = 2
        renderer.isOpaque = true
        return renderer.cgImage
    }

    private static func writePNG(_ cg: CGImage, to url: URL) throws {
        let rep = NSBitmapImageRep(cgImage: cg)
        rep.size = NSSize(width: cg.width, height: cg.height)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw AssetError.encodeFailed
        }
        try data.write(to: url)
    }

    enum AssetError: Error, CustomStringConvertible {
        case renderFailed(String), encodeFailed, iconutilFailed(Int32, String)
        var description: String {
            switch self {
            case .renderFailed(let what):     return "Failed to render \(what)"
            case .encodeFailed:               return "Failed to encode PNG"
            case .iconutilFailed(let s, let m):
                return "iconutil failed (status \(s))" + (m.isEmpty ? "" : ": \(m)")
            }
        }
    }
}
