import SwiftUI

// Liquid Glass (macOS 26+). The SDK-26 calls are compiled only with Swift 6.2+ (Xcode 26) and used
// only at runtime on macOS 26; everywhere else the same views fall back to system materials.
// The sidebar, toolbar and window chrome pick up Liquid Glass automatically when built with Xcode 26.

struct GlassSurface<S: Shape>: ViewModifier {
    let shape: S
    let interactive: Bool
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
            let styled = tintOpacity > 0 ? base.tint(Color.accentColor.opacity(tintOpacity)) : base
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
            .background(shape.fill(Color.accentColor.opacity(tintOpacity * 0.6)))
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
