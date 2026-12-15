import SwiftUI

extension View {
    /// Applies native iOS 26+ Liquid Glass capsule chrome (optionally interactive or tinted),
    /// falling back to a clean system material capsule on iOS 18–25.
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
            if let tint {
                self.background(tint.opacity(0.18), in: Capsule())
                    .background(.ultraThinMaterial, in: Capsule())
            } else {
                self.background(.ultraThinMaterial, in: Capsule())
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
