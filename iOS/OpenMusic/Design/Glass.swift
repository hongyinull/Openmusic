import SwiftUI

// Liquid Glass needs iOS 26. On iOS 18 the same call sites get the system material and bordered buttons,
// so views never check the OS version themselves.
extension View {
    @ViewBuilder func adaptiveGlass(tint: Color? = nil, interactive: Bool = false, in shape: some Shape) -> some View {
        if #available(iOS 26, *) {
            glassEffect(.regular.tint(tint).interactive(interactive), in: shape)
        } else {
            background(tint ?? .clear, in: shape).background(.regularMaterial, in: shape)
        }
    }

    @ViewBuilder func glassButton(prominent: Bool = false) -> some View {
        if #available(iOS 26, *) {
            if prominent { buttonStyle(.glassProminent) } else { buttonStyle(.glass) }
        } else {
            if prominent { buttonStyle(.borderedProminent) } else { buttonStyle(.bordered) }
        }
    }

    /// The soft, progressive blur under the bars. Before iOS 26 the bars draw their own material.
    @ViewBuilder func softScrollEdges() -> some View {
        if #available(iOS 26, *) { scrollEdgeEffectStyle(.soft, for: .all) } else { self }
    }

    @ViewBuilder func topScrollEdgeHidden(_ hidden: Bool) -> some View {
        if #available(iOS 26, *) { scrollEdgeEffectHidden(hidden, for: .top) } else { self }
    }

    /// A bar over scrolling content: blurred by the scroll edge effect on iOS 26, on the bar material before.
    @ViewBuilder func adaptiveSafeAreaBar(edge: VerticalEdge, @ViewBuilder content: () -> some View) -> some View {
        if #available(iOS 26, *) {
            safeAreaBar(edge: edge, content: content)
        } else {
            safeAreaInset(edge: edge, spacing: 0) { content().background(.bar) }
        }
    }
}
