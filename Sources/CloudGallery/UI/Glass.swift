import AppKit
import SwiftUI

/// Tracks macOS System Settings → Appearance → Accent color and updates immediately when it changes.
@MainActor
@Observable
final class SystemAccent {
    static let shared = SystemAccent()

    private(set) var color: Color
    private(set) var isMulticolor: Bool
    private(set) var label: String
    private(set) var revision = 0
    @ObservationIgnored private var lastSignature: String
    @ObservationIgnored private var appearanceObs: NSKeyValueObservation?

    private init() {
        let state = Self.readCurrent()
        self.lastSignature = state.signature
        self.color = state.color
        self.isMulticolor = state.isMulticolor
        self.label = state.label

        let nc = NotificationCenter.default
        nc.addObserver(forName: NSColor.systemColorsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }

        let dnc = DistributedNotificationCenter.default()
        for name in ["AppleColorPreferencesChangedNotification", "AppleAquaColorVariantChanged"] {
            dnc.addObserver(
                self,
                selector: #selector(handleColorNotification),
                name: Notification.Name(name),
                object: nil,
                suspensionBehavior: .deliverImmediately
            )
        }

        appearanceObs = NSApplication.shared.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    @objc private func handleColorNotification() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 50_000_000)
            self?.refresh(force: true)
        }
    }

    func refresh(force: Bool = false) {
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
        CFPreferencesSynchronize(kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        let state = Self.readCurrent()
        guard force || state.signature != lastSignature else { return }
        lastSignature = state.signature
        label = state.label
        isMulticolor = state.isMulticolor
        color = state.color
        revision &+= 1
    }

    private struct ResolvedState {
        let color: Color
        let isMulticolor: Bool
        let label: String
        let signature: String
    }

    private static func readCurrent() -> ResolvedState {
        let isDark = (NSApp?.effectiveAppearance ?? NSAppearance.currentDrawing())
            .bestMatch(from: [.darkAqua, .aqua]) == .darkAqua

        let rawCode = (CFPreferencesCopyAppValue("AppleAccentColor" as CFString, kCFPreferencesAnyApplication)
            ?? CFPreferencesCopyValue("AppleAccentColor" as CFString, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)) as? NSNumber
        let code = rawCode?.intValue

        if let code, let pair = srgbPair(forAppleAccent: code) {
            let rgb = isDark ? pair.dark : pair.light
            let c = Color(.sRGB, red: rgb.0, green: rgb.1, blue: rgb.2, opacity: 1)
            return ResolvedState(
                color: c,
                isMulticolor: false,
                label: pair.name,
                signature: "code:\(code)|dark:\(isDark)"
            )
        }

        // Multicolor / unset: never read AppKit's cached controlAccentColor (which retains a prior
        // solid color in-process); resolve SwiftUI's native multicolor accent explicitly so .tint()
        // doesn't fall back to AppKit's cached solid color either.
        var env = EnvironmentValues()
        env.colorScheme = isDark ? .dark : .light
        let resolved = Color.accentColor.resolve(in: env)
        return ResolvedState(
            color: Color(
                .sRGB,
                red: Double(resolved.red),
                green: Double(resolved.green),
                blue: Double(resolved.blue),
                opacity: Double(resolved.opacity)
            ),
            isMulticolor: true,
            label: "Multicolor",
            signature: "multicolor|dark:\(isDark)"
        )
    }

    private static func srgbPair(forAppleAccent code: Int) -> (name: String, light: (Double, Double, Double), dark: (Double, Double, Double))? {
        switch code {
        case -1: return ("Graphite", (0.596, 0.596, 0.596), (0.549, 0.549, 0.549))
        case 0:  return ("Red",      (0.878, 0.220, 0.243), (1.000, 0.322, 0.341))
        case 1:  return ("Orange",   (0.969, 0.510, 0.106), (0.969, 0.510, 0.106))
        case 2:  return ("Yellow",   (1.000, 0.780, 0.149), (1.000, 0.776, 0.000))
        case 3:  return ("Green",    (0.384, 0.729, 0.275), (0.384, 0.729, 0.275))
        case 4:  return ("Blue",     (0.000, 0.478, 1.000), (0.000, 0.478, 1.000))
        case 5:  return ("Purple",   (0.584, 0.239, 0.588), (0.647, 0.314, 0.655))
        case 6:  return ("Pink",     (0.969, 0.310, 0.620), (0.969, 0.310, 0.620))
        default: return nil
        }
    }
}

// Liquid Glass (macOS 26+). The SDK-26 calls are compiled only with Swift 6.2+ (Xcode 26) and used
// only at runtime on macOS 26; everywhere else the same views fall back to system materials.
// The sidebar, toolbar and window chrome pick up Liquid Glass automatically when built with Xcode 26.

struct GlassSurface<S: Shape>: ViewModifier {
    let shape: S
    let interactive: Bool
    @State private var accent = SystemAccent.shared
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    /// 0 = clear and light, 1 = frosted with a strong accent tint (Settings → Appearance).
    @AppStorage("glassIntensity") private var intensity = 0.5
    @AppStorage("glassTint") private var tinted = true

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceTransparency {
            // Solid, high-contrast surface instead of translucency.
            content
                .background(Color(nsColor: .windowBackgroundColor).opacity(0.97), in: shape)
                .overlay(shape.stroke(Color.primary.opacity(0.18), lineWidth: 1))
        } else {
            glass(content)
        }
    }

    private var tintOpacity: Double { tinted ? 0.04 + 0.34 * intensity : 0 }

    private var material: Material {
        switch intensity {
        case ..<0.25: .ultraThin
        case ..<0.5: .thin
        case ..<0.75: .regular
        default: .thick
        }
    }

    @ViewBuilder
    private func glass(_ content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let base: Glass = intensity < 0.2 ? .clear : .regular
            let styled = tintOpacity > 0 ? base.tint(accent.color.opacity(tintOpacity)) : base
            content.glassEffect(interactive ? styled.interactive() : styled, in: shape)
        } else {
            fallback(content)
        }
        #else
        fallback(content)
        #endif
    }

    private func fallback(_ content: Content) -> some View {
        content
            .background(material, in: shape)
            .background(shape.fill(accent.color.opacity(tintOpacity * 0.6)))
            .overlay(shape.stroke(Color.white.opacity(0.12 + 0.1 * intensity), lineWidth: 0.5))
    }
}

extension View {
    /// Puts the view on a glass surface of the given shape (solid when Reduce Transparency is on).
    func glassSurface<S: Shape>(in shape: S, interactive: Bool = false) -> some View {
        modifier(GlassSurface(shape: shape, interactive: interactive))
    }

    @ViewBuilder
    func prominentGlassButton() -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            self.buttonStyle(.glassProminent)
        } else {
            self.buttonStyle(.borderedProminent)
        }
        #else
        self.buttonStyle(.borderedProminent)
        #endif
    }

    @ViewBuilder
    func seamlessWindowToolbar() -> some View {
        if #available(macOS 15.0, *) {
            self.toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        } else {
            self
        }
    }

    @ViewBuilder
    func windowToolbarVisible(_ visible: Bool) -> some View {
        if #available(macOS 15.0, *) {
            self.toolbarVisibility(visible ? .visible : .hidden, for: .windowToolbar)
        } else {
            self
        }
    }

    @ViewBuilder
    func softTopScrollEdge() -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            self.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self
        }
        #else
        self
        #endif
    }
}

/// Removes AppKit's titlebar/toolbar hairline separators and split-view vertical divider lines
/// so macOS 26 Liquid Glass and dark-mode windows blend seamlessly with the top edge and sidebar.
@MainActor
enum WindowChrome {
    static func configure(_ window: NSWindow) {
        if window is NSPanel { return }
        guard window.styleMask.contains(.titled) else { return }
        let className = NSStringFromClass(type(of: window))
        if className.contains("StatusBar")
            || className.contains("MenuBar")
            || className.contains("Popover") {
            return
        }
        if window.titlebarSeparatorStyle != .none {
            window.titlebarSeparatorStyle = .none
        }
        if let rootVC = window.contentViewController {
            removeSplitSeparators(in: rootVC)
        }
        if let contentView = window.contentView {
            hideSplitDividers(in: contentView)
        }
    }

    static func configure(_ splitView: NSSplitView) {
        if let splitController = splitView.delegate as? NSSplitViewController {
            for item in splitController.splitViewItems where item.titlebarSeparatorStyle != .none {
                item.titlebarSeparatorStyle = .none
            }
        }
        for subview in splitView.subviews {
            let className = String(describing: type(of: subview))
            if className.contains("SplitDivider") && subview.alphaValue != 0 {
                subview.alphaValue = 0
            }
        }
    }

    static func configureAllWindows() {
        for window in NSApp.windows {
            configure(window)
        }
    }

    private static func removeSplitSeparators(in controller: NSViewController) {
        if let split = controller as? NSSplitViewController {
            for item in split.splitViewItems where item.titlebarSeparatorStyle != .none {
                item.titlebarSeparatorStyle = .none
            }
        }
        for child in controller.children {
            removeSplitSeparators(in: child)
        }
    }

    private static func hideSplitDividers(in view: NSView) {
        if let splitView = view as? NSSplitView {
            configure(splitView)
        }
        for subview in view.subviews {
            hideSplitDividers(in: subview)
        }
    }
}

/// Lets nearby glass shapes blend and morph together on macOS 26; a plain container elsewhere.
struct GlassGroup<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) { content() }
        } else {
            content()
        }
        #else
        content()
        #endif
    }
}
