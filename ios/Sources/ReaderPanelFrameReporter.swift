import SwiftUI
import UIKit

/// Observe UIKit's presented sheet, including its top grabber. The SwiftUI
/// content height excludes sheet chrome and is not its overlap with the reader.
@MainActor struct ReaderPanelFrameReporter: UIViewRepresentable {
    let bridge: ReaderBridge

    func makeUIView(context: Context) -> PanelFrameView {
        let view = PanelFrameView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.connect(bridge)
        return view
    }

    func updateUIView(_ view: PanelFrameView, context: Context) {
        view.connect(bridge)
        view.setNeedsLayout()
    }

    static func dismantleUIView(_ view: PanelFrameView, coordinator: Void) {
        view.disconnect()
    }

    @MainActor final class PanelFrameView: UIView {
        private weak var bridge: ReaderBridge?
        private let observation = UUID()

        func connect(_ next: ReaderBridge) {
            guard bridge !== next else { return }
            disconnect()
            bridge = next
            next.beginPanelObservation(observation)
        }

        func disconnect() {
            bridge?.endPanelObservation(observation)
            bridge = nil
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            reportFrame()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            reportFrame()
        }

        private func reportFrame() {
            guard window != nil, let bridge else { return }
            var responder: UIResponder? = self
            while let current = responder {
                if let controller = current as? UIViewController {
                    var parent: UIViewController? = controller
                    while let candidate = parent {
                        if let presentation = candidate.presentationController,
                           presentation.presentedViewController === candidate,
                           let container = presentation.containerView,
                           let window = container.window {
                            let frame = container.convert(
                                presentation.frameOfPresentedViewInContainerView, to: window)
                            bridge.observePanel(frame: frame, in: window, observation: observation)
                            return
                        }
                        parent = candidate.parent
                    }
                }
                responder = current.next
            }
        }
    }
}
