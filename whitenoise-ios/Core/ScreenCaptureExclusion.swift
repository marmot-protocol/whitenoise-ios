import SwiftUI
import UIKit

extension View {
    /// Keeps this content out of screenshots and screen recordings, whatever
    /// the app-wide "Block Screenshots" setting says. Content that UIKit cannot
    /// place in the protected canvas stays hidden rather than being exposed.
    func screenCaptureExcluded() -> some View {
        CaptureExcludedContent(content: self)
    }
}

/// UIKit draws a secure text field's canvas blank in captures, so the content
/// is hosted inside it.
struct CaptureExcludedContent<Content: View>: UIViewRepresentable {
    let content: Content

    func makeUIView(context: Context) -> CaptureExcludedView {
        CaptureExcludedView()
    }

    func updateUIView(_ view: CaptureExcludedView, context: Context) {
        view.setContent(AnyView(content))
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: CaptureExcludedView, context: Context) -> CGSize? {
        uiView.size(fitting: proposal)
    }
}

final class CaptureExcludedView: UIView {
    private let secureField = UITextField()
    private let host = UIHostingController(rootView: AnyView(EmptyView()))

    init() {
        super.init(frame: .zero)
        secureField.isSecureTextEntry = true
        secureField.isUserInteractionEnabled = false
        host.view.backgroundColor = .clear
        addSubview(secureField)
    }

    required init?(coder: NSCoder) { nil }

    func setContent(_ content: AnyView) {
        host.rootView = content
    }

    func size(fitting proposal: ProposedViewSize) -> CGSize {
        host.sizeThatFits(in: CGSize(
            width: proposal.width ?? .greatestFiniteMagnitude,
            height: proposal.height ?? .greatestFiniteMagnitude
        ))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        secureField.frame = bounds
        // The canvas is the field's private subview that UIKit keeps out of captures.
        guard let canvas = secureField.subviews.first else {
            host.view.removeFromSuperview()
            return
        }
        if host.view.superview !== canvas {
            canvas.addSubview(host.view)
        }
        canvas.frame = secureField.bounds
        host.view.frame = canvas.bounds
    }
}
