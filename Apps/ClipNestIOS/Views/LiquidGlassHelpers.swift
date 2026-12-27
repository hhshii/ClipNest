import SwiftUI

struct AdaptiveGlassContainer<Content: View>: View {
    var spacing: CGFloat = 12
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(iOS 26, *) { GlassEffectContainer(spacing: spacing) { content() } } else { content() }
    }
}

extension View {
    @ViewBuilder
    private func adaptiveGlass<S: InsettableShape>(in shape: S, interactive: Bool, tint: Color?, tintOpacity: Double = 0.18) -> some View {
        if #available(iOS 26, *) {
            switch (interactive, tint) {
            case (true, let c?): glassEffect(.regular.tint(c).interactive(), in: shape)
            case (true, nil): glassEffect(.regular.interactive(), in: shape)
            case (false, let c?): glassEffect(.regular.tint(c), in: shape)
            case (false, nil): glassEffect(.regular, in: shape)
            }
        } else {
            background((tint ?? .clear).opacity(tint == nil ? 0 : tintOpacity), in: shape)
                .background(.ultraThinMaterial, in: shape)
                .overlay { shape.strokeBorder(.primary.opacity(0.08), lineWidth: 0.5).allowsHitTesting(false) }
        }
    }

    func adaptiveGlassCapsule(interactive: Bool = false, tint: Color? = nil) -> some View {
        adaptiveGlass(in: Capsule(), interactive: interactive, tint: tint)
    }

    func adaptiveGlassCircle(interactive: Bool = true, tint: Color? = nil) -> some View {
        adaptiveGlass(in: Circle(), interactive: interactive, tint: tint)
    }

    func adaptiveGlassSurface(cornerRadius: CGFloat = ClipMetrics.controlRadius, interactive: Bool = false, tint: Color? = nil) -> some View {
        adaptiveGlass(in: RoundedRectangle(cornerRadius: cornerRadius), interactive: interactive, tint: tint, tintOpacity: 0.16)
    }

    @ViewBuilder
    func adaptiveGlassButtonStyle(prominent: Bool = false) -> some View {
        if #available(iOS 26, *) {
            if prominent { buttonStyle(.glassProminent) } else { buttonStyle(.glass) }
        } else {
            if prominent { buttonStyle(.borderedProminent) } else { buttonStyle(.bordered) }
        }
    }

    @ViewBuilder
    private func adaptiveGlassBar<BarContent: View>(edge: VerticalEdge, @ViewBuilder content: () -> BarContent) -> some View {
        if #available(iOS 26, *) { safeAreaBar(edge: edge) { content() } }
        else { safeAreaInset(edge: edge) { content().background(.ultraThinMaterial) } }
    }

    func adaptiveTopGlassBar<BarContent: View>(@ViewBuilder content: () -> BarContent) -> some View {
        adaptiveGlassBar(edge: .top, content: content)
    }

    func adaptiveBottomGlassBar<BarContent: View>(@ViewBuilder content: () -> BarContent) -> some View {
        adaptiveGlassBar(edge: .bottom, content: content)
    }
}
