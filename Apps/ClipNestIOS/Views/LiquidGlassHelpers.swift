import SwiftUI

/// Wraps sibling glass elements in iOS 26+ `GlassEffectContainer` so morphing and
/// shared sampling work seamlessly, with zero-overhead passthrough on iOS 18–25.
struct AdaptiveGlassContainer<Content: View>: View {
    var spacing: CGFloat = 12
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(iOS 26, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

extension View {
    /// Applies native iOS 26+ Liquid Glass capsule chrome (optionally interactive or tinted),
    /// falling back to a smooth animatable system material capsule on iOS 18–25.
    @ViewBuilder
    func adaptiveGlassCapsule(interactive: Bool = false, tint: Color? = nil) -> some View {
        if #available(iOS 26, *) {
            switch (interactive, tint) {
            case (true, let color?):
                self.glassEffect(.regular.tint(color).interactive(), in: .capsule)
            case (true, nil):
                self.glassEffect(.regular.interactive(), in: .capsule)
            case (false, let color?):
                self.glassEffect(.regular.tint(color), in: .capsule)
            case (false, nil):
                self.glassEffect(.regular, in: .capsule)
            }
        } else {
            self
                .background((tint ?? .clear).opacity(tint == nil ? 0 : 0.18), in: Capsule())
                .background(.ultraThinMaterial, in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
        }
    }

    /// Applies native iOS 26+ Liquid Glass circle chrome with smooth material fallback on iOS 18–25.
    @ViewBuilder
    func adaptiveGlassCircle(interactive: Bool = true, tint: Color? = nil) -> some View {
        if #available(iOS 26, *) {
            switch (interactive, tint) {
            case (true, let color?):
                self.glassEffect(.regular.tint(color).interactive(), in: .circle)
            case (true, nil):
                self.glassEffect(.regular.interactive(), in: .circle)
            case (false, let color?):
                self.glassEffect(.regular.tint(color), in: .circle)
            case (false, nil):
                self.glassEffect(.regular, in: .circle)
            }
        } else {
            self
                .background((tint ?? .clear).opacity(tint == nil ? 0 : 0.18), in: Circle())
                .background(.ultraThinMaterial, in: Circle())
                .overlay {
                    Circle()
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
        }
    }

    /// Applies native iOS 26+ Liquid Glass rounded-rect chrome with smooth material fallback on iOS 18–25.
    @ViewBuilder
    func adaptiveGlassSurface(
        cornerRadius: CGFloat = ClipMetrics.controlRadius,
        interactive: Bool = false,
        tint: Color? = nil
    ) -> some View {
        if #available(iOS 26, *) {
            switch (interactive, tint) {
            case (true, let color?):
                self.glassEffect(.regular.tint(color).interactive(), in: .rect(cornerRadius: cornerRadius))
            case (true, nil):
                self.glassEffect(.regular.interactive(), in: .rect(cornerRadius: cornerRadius))
            case (false, let color?):
                self.glassEffect(.regular.tint(color), in: .rect(cornerRadius: cornerRadius))
            case (false, nil):
                self.glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
            }
        } else {
            let shape = RoundedRectangle(cornerRadius: cornerRadius)
            self
                .background((tint ?? .clear).opacity(tint == nil ? 0 : 0.16), in: shape)
                .background(.ultraThinMaterial, in: shape)
                .overlay {
                    shape
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
        }
    }

    /// Applies native iOS 26+ `.buttonStyle(.glass)` with a clean `.bordered` fallback on earlier OS versions.
    @ViewBuilder
    func adaptiveGlassButtonStyle(prominent: Bool = false) -> some View {
        if #available(iOS 26, *) {
            if prominent {
                self.buttonStyle(.glassProminent)
            } else {
                self.buttonStyle(.glass)
            }
        } else {
            if prominent {
                self.buttonStyle(.borderedProminent)
            } else {
                self.buttonStyle(.bordered)
            }
        }
    }

    /// Places fixed top chrome using iOS 26+ `.safeAreaBar(edge: .top)` with `.safeAreaInset(edge: .top)` fallback.
    @ViewBuilder
    func adaptiveTopGlassBar<BarContent: View>(@ViewBuilder content: () -> BarContent) -> some View {
        if #available(iOS 26, *) {
            self.safeAreaBar(edge: .top) {
                content()
            }
        } else {
            self.safeAreaInset(edge: .top) {
                content()
                    .background(.ultraThinMaterial)
            }
        }
    }

    /// Places fixed bottom chrome using iOS 26+ `.safeAreaBar(edge: .bottom)` so content scrolls cleanly
    /// beneath the system Liquid Glass bar, with `.safeAreaInset(edge: .bottom)` fallback on iOS 18–25.
    @ViewBuilder
    func adaptiveBottomGlassBar<BarContent: View>(@ViewBuilder content: () -> BarContent) -> some View {
        if #available(iOS 26, *) {
            self.safeAreaBar(edge: .bottom) {
                content()
            }
        } else {
            self.safeAreaInset(edge: .bottom) {
                content()
                    .background(.ultraThinMaterial)
            }
        }
    }
}
