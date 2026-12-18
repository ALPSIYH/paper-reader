import SwiftUI
import UIKit

/// Restricts the native zoom presentation without replacing SwiftUI's matched
/// source transition. Only pinch recognizers on presentation ancestors are
/// disabled; PDF/image scroll views are descendants and are never traversed.
struct ReaderPresentationGuard:UIViewControllerRepresentable {
    var blocked=false
    var report:((Int)->Void)?=nil
    func makeUIViewController(context:Context)->Controller {
        let controller=Controller();controller.blocked=blocked;controller.report=report;return controller
    }
    func updateUIViewController(_ controller:Controller,context:Context) {
        controller.blocked=blocked;controller.report=report;controller.refresh()
    }
    static func dismantleUIViewController(_ controller:Controller,coordinator:()) {controller.restore()}

    @MainActor final class Controller:UIViewController {
        var blocked=false
        var report:((Int)->Void)?
        private weak var configuredHost:UIViewController?
        private var oldModal=false
        private var pinches:[SavedPinch]=[]
        private var reportedCount = -1
        @MainActor private final class SavedPinch {
            weak var gesture:UIPinchGestureRecognizer?
            let enabled:Bool
            init(_ gesture:UIPinchGestureRecognizer) {self.gesture=gesture;enabled=gesture.isEnabled}
        }
        override func loadView() {
            let marker=UIView();marker.backgroundColor = .clear;marker.isUserInteractionEnabled=false
            marker.isAccessibilityElement=false;view=marker
        }
        override func viewDidAppear(_ animated:Bool) {super.viewDidAppear(animated);refresh()}
        override func viewDidLayoutSubviews() {super.viewDidLayoutSubviews();refresh()}
        func refresh() {
            guard isViewLoaded,view.window != nil else{return}
            var candidate:UIViewController?=self
            var host:UIViewController?
            while let current=candidate {
                if current.presentingViewController != nil {host=current}
                candidate=current.parent
            }
            guard let host else{return}
            if configuredHost !== host {
                restore();configuredHost=host;oldModal=host.isModalInPresentation
            }
            // This blanket modal gate is used only while a panel/menu is open,
            // as required. Normal reading retains the native edge/pull gestures.
            host.isModalInPresentation=blocked
            let boundary=host.presentationController?.containerView
            var ancestor:UIView?=view
            while let current=ancestor {
                for case let pinch as UIPinchGestureRecognizer in current.gestureRecognizers ?? [] {
                    if !pinches.contains(where:{$0.gesture===pinch}) {pinches.append(SavedPinch(pinch))}
                    pinch.isEnabled=false
                }
                if current===boundary {break}
                // Never reach the app window's unrelated presentation gestures.
                if current is UIWindow {break}
                ancestor=current.superview
            }
            let count=pinches.filter {$0.gesture != nil}.count
            if count != reportedCount {
                reportedCount=count
                let report=report
                Task { @MainActor in report?(count) }
            }
        }
        func restore() {
            for saved in pinches {saved.gesture?.isEnabled=saved.enabled}
            pinches=[]
            configuredHost?.isModalInPresentation=oldModal
            configuredHost=nil
        }
    }
}
