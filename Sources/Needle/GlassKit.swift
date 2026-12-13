import AppKit
import SwiftUI

// GlassKit: the reusable surfaces and controls behind the liquid-glass-menubar style, lifted from
// ShotShelf. In Needle the accent is only a fallback: colour comes from the album art (Palette).
//
// Use the wrappers below (`.glass(in:)`, `.glassButtonStyle()`, `.glassProminentButtonStyle()`,
// `GlassScroll`) instead of raw `.glassEffect`, `.buttonStyle(.glass)` and `ScrollView`. In the app
// they're exactly the real thing. In a `--render` preview (`GlassPreview.render`) they draw stand-ins
// instead, because ImageRenderer can't draw glass, blur or scroll views; the preview then shows the
// panel in light and dark, over a wallpaper, close to how it looks on screen.

enum GlassKit {
    /// The one brand accent. Primary actions, selection rings, badges. Everything else is neutral glass.
    static let accent = NSColor(srgbRed: 0.55, green: 0.40, blue: 0.93, alpha: 1)  // #8C66ED
    static var accentColor: Color { Color(nsColor: accent) }

    /// Hover lifts, toasts and other small state changes.
    static let spring = Animation.spring(duration: 0.28, bounce: 0.25)

    /// A floating surface: rounded AppKit glass, inside a glass container like every other surface
    /// (glass renders its edge differently in and out of one, so never mix), with `content` on top.
    static func surface(_ content: NSView, cornerRadius: CGFloat = 24) -> NSView {
        let glass = NSGlassEffectView()
        glass.cornerRadius = cornerRadius
        glass.contentView = content
        glass.autoresizingMask = [.width, .height]
        let container = NSGlassEffectContainerView()
        container.contentView = glass
        catchClicks(on: container, cornerRadius: cornerRadius)
        return container
    }

    /// The glass is drawn by the window server, not into the window's pixels, and macOS 26 lets clicks
    /// fall through a transparent window wherever its pixels are see-through. A practically invisible
    /// backing shaped like the glass gives every click something to land on.
    static func catchClicks(on view: NSView, cornerRadius: CGFloat) {
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.01).cgColor
        view.layer?.cornerRadius = cornerRadius
    }
}

/// A borderless glass window that takes key presses without stealing focus from the app in front.
/// Use one per floating surface (main panel, side panel, bar), created with `GlassKit.surface(...)`.
final class GlassPanel: NSPanel {
    init(contentView: NSView, size: NSSize) {
        super.init(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        self.contentView = contentView
        isOpaque = false
        backgroundColor = .clear
        // No window shadow: macOS computes it from the rectangle (and before the glass draws, on first
        // open), leaving hard square corners around rounded glass. The glass supplies the edge.
        hasShadow = false
        // Set explicitly: by default a transparent window passes clicks through see-through pixels,
        // which on macOS 26 included the glass.
        ignoresMouseEvents = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
    }

    override var canBecomeKey: Bool { true }
}

// MARK: - Glass that previews

private struct GlassStandInsKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// True inside `GlassPreview.render`: glass wrappers draw stand-ins instead of real glass.
    var glassStandIns: Bool {
        get { self[GlassStandInsKey.self] }
        set { self[GlassStandInsKey.self] = newValue }
    }
}

extension View {
    /// Liquid Glass behind this view, in `shape`. Optionally tinted and interactive (for controls).
    func glass(in shape: some Shape = Capsule(), tint: Color? = nil, interactive: Bool = false) -> some View {
        modifier(GlassOrStandIn(shape: AnyShape(shape), tint: tint, interactive: interactive))
    }

    /// `.buttonStyle(.glass)`; pass `circle: true` for round icon buttons.
    func glassButtonStyle(circle: Bool = false) -> some View {
        modifier(GlassButtonOrStandIn(prominent: false, circle: circle, tint: nil))
    }

    /// `.buttonStyle(.glassProminent)` tinted with the accent: the primary call to action.
    func glassProminentButtonStyle(tint: Color = GlassKit.accentColor) -> some View {
        modifier(GlassButtonOrStandIn(prominent: true, circle: false, tint: tint))
    }
}

private struct GlassOrStandIn: ViewModifier {
    let shape: AnyShape
    let tint: Color?
    let interactive: Bool
    @Environment(\.glassStandIns) private var standIns

    @ViewBuilder
    func body(content: Content) -> some View {
        if standIns {
            content.background { StandInGlass(shape: shape, tint: tint) }
        } else {
            content.glassEffect(glass, in: shape)
        }
    }

    private var glass: Glass {
        var glass = Glass.regular
        if let tint { glass = glass.tint(tint) }
        if interactive { glass = glass.interactive() }
        return glass
    }
}

private struct GlassButtonOrStandIn: ViewModifier {
    let prominent: Bool
    let circle: Bool
    let tint: Color?
    @Environment(\.glassStandIns) private var standIns

    @ViewBuilder
    func body(content: Content) -> some View {
        if standIns {
            content.buttonStyle(StandInButtonStyle(prominent: prominent, circle: circle, tint: tint))
        } else if prominent {
            content.buttonStyle(.glassProminent).tint(tint)
        } else if circle {
            content.buttonStyle(.glass).buttonBorderShape(.circle)
        } else {
            content.buttonStyle(.glass)
        }
    }
}

/// A `ScrollView` in the app; in previews, the content itself (clipped), since ImageRenderer leaves
/// scroll views blank. (For small inline icon buttons, use `.buttonStyle(.plain)`: native styles
/// like `.borderless` render as placeholders, `.plain` looks the same in the app and previews.)
struct GlassScroll<Content: View>: View {
    var axes: Axis.Set = .vertical
    @ViewBuilder let content: Content
    @Environment(\.glassStandIns) private var standIns

    var body: some View {
        if standIns {
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).clipped()
        } else {
            ScrollView(axes, showsIndicators: false) { content }
        }
    }
}

// MARK: - Stand-ins (previews only)

/// Frosted fill, a hairline rim and a soft shadow: close enough to glass to judge a layout's look.
private struct StandInGlass: View {
    let shape: AnyShape
    var tint: Color?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let light = scheme == .light
        shape
            // Real glass blurs what's behind it, so text on it stays readable; a stand-in can't blur,
            // so it's more opaque to read the same.
            .fill(tint.map { $0.opacity(0.85) } ?? (light ? Color.white.opacity(0.86) : Color(white: 0.24).opacity(0.92)))
            .overlay { shape.stroke(light ? Color.white.opacity(0.95) : Color.white.opacity(0.18), lineWidth: 1) }
            .shadow(color: .black.opacity(light ? 0.10 : 0.30), radius: 6, y: 2)
    }
}

private struct StandInButtonStyle: ButtonStyle {
    let prominent: Bool
    let circle: Bool
    let tint: Color?

    func makeBody(configuration: Configuration) -> some View {
        StandInButton(configuration: configuration, prominent: prominent, circle: circle, tint: tint)
    }
}

private struct StandInButton: View {
    let configuration: ButtonStyleConfiguration
    let prominent: Bool
    let circle: Bool
    let tint: Color?
    @Environment(\.controlSize) private var controlSize

    var body: some View {
        let small = controlSize == .small || controlSize == .mini
        configuration.label
            .foregroundStyle(prominent ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .padding(.horizontal, circle ? (small ? 6 : 8) : (small ? 10 : 14))
            .padding(.vertical, circle ? (small ? 6 : 8) : (small ? 4 : 7))
            .background {
                StandInGlass(shape: circle ? AnyShape(Circle()) : AnyShape(Capsule()), tint: prominent ? tint : nil)
            }
    }
}

/// The panel's own glass in previews (in the app it's the AppKit `NSGlassEffectView`).
private struct StandInSurface: View {
    let cornerRadius: CGFloat
    var tint: Color? = nil
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let light = scheme == .light
        let shape = RoundedRectangle(cornerRadius: cornerRadius)
        shape
            .fill(light ? Color.white.opacity(0.55) : Color(white: 0.12).opacity(0.78))
            .overlay { if let tint { shape.fill(tint) } }
            .overlay { shape.stroke(light ? Color.white.opacity(0.9) : Color.white.opacity(0.14), lineWidth: 1) }
            .shadow(color: .black.opacity(light ? 0.16 : 0.45), radius: 24, y: 10)
    }
}

/// Renders a panel's SwiftUI content for `--render`: on a stand-in glass surface, over a wallpaper,
/// light and dark side by side. Glass wrappers inside draw stand-ins; native controls (Toggle,
/// Picker, default-style Buttons) still come out as placeholders, so keep previews to custom views.
enum GlassPreview {
    @MainActor
    static func render(_ content: some View, width: CGFloat, cornerRadius: CGFloat = 24, tint: Color? = nil, to path: String) {
        let pair = HStack(spacing: 0) {
            ForEach([ColorScheme.light, ColorScheme.dark], id: \.self) { scheme in
                content
                    .frame(width: width)
                    .background { StandInSurface(cornerRadius: cornerRadius, tint: tint) }
                    .padding(48)
                    .background { wallpaper(scheme) }
                    .environment(\.colorScheme, scheme)
                    .environment(\.glassStandIns, true)
            }
        }
        let renderer = ImageRenderer(content: pair)
        renderer.scale = 2
        guard let tiff = renderer.nsImage?.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: URL(fileURLWithPath: path))
    }

    /// A soft desktop-like gradient, so the stand-in glass has something to sit on.
    private static func wallpaper(_ scheme: ColorScheme) -> LinearGradient {
        let colors: [Color] = scheme == .light
            ? [Color(red: 0.55, green: 0.70, blue: 1.00), Color(red: 0.78, green: 0.72, blue: 0.96), Color(red: 0.98, green: 0.78, blue: 0.88)]
            : [Color(red: 0.07, green: 0.09, blue: 0.24), Color(red: 0.22, green: 0.11, blue: 0.33), Color(red: 0.33, green: 0.11, blue: 0.28)]
        return LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

// MARK: - Components

/// Round glass header button. Group several in a `GlassEffectContainer(spacing: 8)` so they blend.
struct GlassIconButton: View {
    let systemName: String
    let help: String
    var tint: Color? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName).font(.system(size: 12, weight: .medium)).frame(width: 16, height: 16)
                .foregroundStyle(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.primary))
        }
        .glassButtonStyle(circle: true)
        .help(help)
    }
}

/// A soft band of light that sweeps across a pill every few seconds, for one call to action at a time
/// (an Update pill, say). Skipped with Reduce Motion, and never takes clicks.
struct LightSweep: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceMotion {
            content
        } else {
            content.keyframeAnimator(initialValue: -0.45, repeating: true) { view, position in
                view.overlay { SweepBand(position: position) }
            } keyframes: { _ in
                CubicKeyframe(1.1, duration: 0.9)   // the sweep
                LinearKeyframe(1.1, duration: 2.6)  // then a rest before the next one
            }
        }
    }
}

/// The band at `position` (0 is the left edge, 1 the right). Separate so it can be rendered frozen.
struct SweepBand: View {
    let position: CGFloat

    var body: some View {
        GeometryReader { geo in
            LinearGradient(colors: [.clear, .white.opacity(0.3), .clear], startPoint: .leading, endPoint: .trailing)
                .frame(width: geo.size.width * 0.45, height: geo.size.height * 3)
                .rotationEffect(.degrees(20))
                .offset(x: position * geo.size.width, y: -geo.size.height)
        }
        .clipShape(Capsule())
        .blendMode(.plusLighter)
        .allowsHitTesting(false)
    }
}

/// A short-lived glass capsule message. Show it in an overlay at the top of the panel with
/// `.transition(.move(edge: .top).combined(with: .opacity))` and dismiss it after about 1.8 s.
struct GlassToast: View {
    let text: String
    let systemImage: String

    var body: some View {
        Label(text, systemImage: systemImage)
            .font(.caption.weight(.semibold))
            .lineLimit(1)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .glass(in: Capsule())
            .padding(.top, 10)
    }
}

/// The primary call to action: accent glass, with the light sweep when it needs to be noticed.
struct GlassPill: View {
    let title: String
    let systemImage: String
    var sweep = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage).font(.callout.weight(.semibold))
        }
        .glassProminentButtonStyle()
        .modifier(OptionalSweep(enabled: sweep))
    }
}

private struct OptionalSweep: ViewModifier {
    let enabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled { content.modifier(LightSweep()) } else { content }
    }
}
