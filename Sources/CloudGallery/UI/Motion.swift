import AppKit
import SwiftUI

/// Motion follows Apple's guidance: critically damped springs by default, a little bounce only when
/// a gesture carried momentum, always interruptible, and a quick cross-fade when Reduce Motion is on.
enum MotionPrefs {
    static var reduced: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            || UserDefaults.standard.bool(forKey: "reduceAnimations")
    }
}

extension Animation {
    /// Default spring: no overshoot.
    static var fluid: Animation {
        MotionPrefs.reduced ? .easeInOut(duration: 0.12) : .spring(response: 0.38, dampingFraction: 1)
    }
    /// For releases that carried velocity.
    static var fluidBounce: Animation {
        MotionPrefs.reduced ? .easeInOut(duration: 0.12) : .spring(response: 0.42, dampingFraction: 0.8)
    }
    /// Tiny feedback on press-down.
    static var press: Animation {
        MotionPrefs.reduced ? .easeInOut(duration: 0.08) : .spring(response: 0.22, dampingFraction: 0.8)
    }
}

/// Progressive resistance past an edge, like iOS scroll views: moves less the further you pull.
func rubberBand(_ offset: CGFloat, limit: CGFloat = 140) -> CGFloat {
    let x = abs(offset)
    let eased = limit * (1 - 1 / (x / limit * 0.55 + 1))
    return offset < 0 ? -eased : eased
}

/// Minimal loader: one thin arc that sweeps and spins. Driven by a timeline, so it costs nothing when hidden.
struct MinimalLoader: View {
    var size: CGFloat = 22
    var lineWidth: CGFloat = 2
    var color: Color? = nil
    @State private var accent = SystemAccent.shared

    var body: some View {
        let activeColor = color ?? accent.color
        TimelineView(.animation) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let sweep = 0.12 + 0.55 * (0.5 + 0.5 * sin(t * 2.6))      // arc grows and shrinks
            Circle()
                .trim(from: 0, to: sweep)
                .stroke(activeColor.opacity(0.85), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(t * 280))
                .frame(width: size, height: size)
        }
        .accessibilityLabel("Loading")
    }
}

/// Loader with a quiet caption that fades in after a moment.
struct LoadingState: View {
    let caption: String
    @State private var shown = false

    var body: some View {
        VStack(spacing: 14) {
            MinimalLoader(size: 26)
            Text(caption).font(.callout).foregroundStyle(.secondary)
                .opacity(shown ? 1 : 0)
                .offset(y: shown ? 0 : 4)
        }
        .onAppear { withAnimation(.easeOut(duration: 0.4).delay(0.25)) { shown = true } }
    }
}

/// Buttons shrink slightly while pressed and brighten on hover.
struct PressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        HoverWrapper(configuration: configuration)
    }

    private struct HoverWrapper: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false
        var body: some View {
            configuration.label
                .scaleEffect(configuration.isPressed ? 0.88 : (hovering ? 1.06 : 1))
                .opacity(configuration.isPressed ? 0.8 : 1)
                .animation(.press, value: configuration.isPressed)
                .animation(.easeOut(duration: 0.15), value: hovering)
                .onHover { hovering = $0 }
        }
    }
}

extension ButtonStyle where Self == PressableStyle {
    static var pressable: PressableStyle { PressableStyle() }
}

extension View {
    /// Fades and rises into place once, with an optional stagger delay.
    func appearRise(delay: Double = 0) -> some View { modifier(AppearRise(delay: delay)) }
}

private struct AppearRise: ViewModifier {
    let delay: Double
    @State private var on = false
    func body(content: Content) -> some View {
        content
            .opacity(on ? 1 : 0)
            .offset(y: on ? 0 : 8)
            .onAppear { withAnimation(.fluid.delay(delay)) { on = true } }
    }
}
