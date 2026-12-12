import SwiftUI
import UIKit

/// SwiftUI wrapper around `LiquidGlassView` for iOS 16+ SwiftUI hierarchies.
/// Renders foreground SwiftUI content inside `glassView.contentView` so it stays crisp
/// above the refracted glass surface and moves with interactive spring animations.
public struct LiquidGlassSwiftUIView<Content: View>: UIViewRepresentable {
    public var style: LiquidGlassStyle
    public var shape: LiquidGlassShape
    public var isInteractive: Bool
    public var updateMode: LiquidGlassBackdropUpdateMode
    public var captureMethod: LiquidGlassCaptureMethod
    public var backdropSourceView: UIView?
    public var prefersNativeGlassOnSupportedOS: Bool
    public var content: () -> Content

    public init(
        style: LiquidGlassStyle = .regular,
        shape: LiquidGlassShape = .roundedRect(cornerRadius: 20, continuous: true),
        isInteractive: Bool = false,
        updateMode: LiquidGlassBackdropUpdateMode = .automatic,
        captureMethod: LiquidGlassCaptureMethod = .layerRender,
        backdropSourceView: UIView? = nil,
        prefersNativeGlassOnSupportedOS: Bool = false,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.style = style
        self.shape = shape
        self.isInteractive = isInteractive
        self.updateMode = updateMode
        self.captureMethod = captureMethod
        self.backdropSourceView = backdropSourceView
        self.prefersNativeGlassOnSupportedOS = prefersNativeGlassOnSupportedOS
        self.content = content
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(rootView: content())
    }

    public func makeUIView(context: Context) -> LiquidGlassView {
        let glassView = LiquidGlassView(style: style, shape: shape, isInteractive: isInteractive)
        glassView.updateMode = updateMode
        glassView.captureMethod = captureMethod
        glassView.backdropSourceView = backdropSourceView
        glassView.prefersNativeGlassOnSupportedOS = prefersNativeGlassOnSupportedOS

        let hostingView = context.coordinator.hostingController.view!
        hostingView.backgroundColor = .clear
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        glassView.contentView.addSubview(hostingView)

        NSLayoutConstraint.activate([
            hostingView.topAnchor.constraint(equalTo: glassView.contentView.topAnchor),
            hostingView.leadingAnchor.constraint(equalTo: glassView.contentView.leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: glassView.contentView.trailingAnchor),
            hostingView.bottomAnchor.constraint(equalTo: glassView.contentView.bottomAnchor),
        ])
        return glassView
    }

    public func updateUIView(_ uiView: LiquidGlassView, context: Context) {
        uiView.style = style
        uiView.shape = shape
        uiView.isInteractive = isInteractive
        uiView.updateMode = updateMode
        uiView.captureMethod = captureMethod
        uiView.backdropSourceView = backdropSourceView
        uiView.prefersNativeGlassOnSupportedOS = prefersNativeGlassOnSupportedOS
        context.coordinator.hostingController.rootView = content()
    }

    public func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: LiquidGlassView,
        context: Context
    ) -> CGSize? {
        let proposed = proposal.replacingUnspecifiedDimensions(by: CGSize(width: 10000, height: 10000))
        var fitted = context.coordinator.hostingController.sizeThatFits(in: proposed)
        if let w = proposal.width, w.isFinite {
            fitted.width = w
        }
        if let h = proposal.height, h.isFinite {
            fitted.height = h
        }
        return fitted
    }

    @MainActor
    public final class Coordinator {
        let hostingController: UIHostingController<Content>

        init(rootView: Content) {
            let hc = UIHostingController(rootView: rootView)
            hc.sizingOptions = [.intrinsicContentSize]
            self.hostingController = hc
        }
    }
}

public extension View {
    /// Wraps this SwiftUI view inside a real-time refractive iOS 26-style Liquid Glass surface.
    func liquidGlass(
        _ style: LiquidGlassStyle = .regular,
        shape: LiquidGlassShape = .roundedRect(cornerRadius: 20, continuous: true),
        isInteractive: Bool = false,
        updateMode: LiquidGlassBackdropUpdateMode = .automatic,
        captureMethod: LiquidGlassCaptureMethod = .layerRender,
        backdropSourceView: UIView? = nil
    ) -> some View {
        LiquidGlassSwiftUIView(
            style: style,
            shape: shape,
            isInteractive: isInteractive,
            updateMode: updateMode,
            captureMethod: captureMethod,
            backdropSourceView: backdropSourceView
        ) {
            self
        }
    }
}
