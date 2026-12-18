import SwiftUI
import UIKit

/// Keep this host in the phone hierarchy in both orientations. Disable only its
/// inspector column in portrait; the document hosting controller stays alive.
@available(iOS 26.0, *)
@MainActor struct ReaderInspectorHost: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    var inspectorEnabled: Bool
    var inspectorWidth: CGFloat
    var minimumContentWidth: CGFloat
    private var content: AnyView
    private var inspector: AnyView

    init<Content: View, Inspector: View>(
        isPresented: Binding<Bool>,
        inspectorEnabled: Bool,
        inspectorWidth: CGFloat,
        minimumContentWidth: CGFloat = 320,
        @ViewBuilder content: () -> Content,
        @ViewBuilder inspector: () -> Inspector
    ) {
        _isPresented = isPresented
        self.inspectorEnabled = inspectorEnabled
        self.inspectorWidth = inspectorWidth
        self.minimumContentWidth = minimumContentWidth
        self.content = AnyView(content())
        self.inspector = AnyView(inspector())
    }

    func makeCoordinator() -> Coordinator { Coordinator(isPresented: $isPresented) }

    func makeUIViewController(context: Context) -> ReaderInspectorController {
        let controller = ReaderInspectorController(
            content: forwarded(content, context: context),
            inspector: forwarded(inspector, context: context)
        )
        context.coordinator.controller = controller
        configure(controller, context: context)
        return controller
    }

    func updateUIViewController(_ controller: ReaderInspectorController, context: Context) {
        // Assigning the same root-view type updates its inputs. It does not
        // replace either UIHostingController or the hosted document hierarchy.
        controller.documentHost.rootView = forwarded(content, context: context)
        controller.inspectorHost.rootView = forwarded(inspector, context: context)
        configure(controller, context: context)
    }

    private func forwarded(_ view: AnyView, context: Context) -> AnyView {
        AnyView(view.environment(\.self, context.environment))
    }

    private func configure(_ controller: ReaderInspectorController, context: Context) {
        context.coordinator.update(isPresented: $isPresented, enabled: inspectorEnabled)
        controller.onUserDismiss = { [weak coordinator = context.coordinator] in coordinator?.userDismissed() }
        controller.configure(enabled: inspectorEnabled, presented: isPresented,
                             inspectorWidth: inspectorWidth, minimumContentWidth: minimumContentWidth)
    }

    static func dismantleUIViewController(_ controller: ReaderInspectorController, coordinator: Coordinator) {
        coordinator.invalidate()
        controller.detach()
    }

    @MainActor final class Coordinator {
        weak var controller: ReaderInspectorController?
        private var binding: Binding<Bool>
        private var enabled = false
        private var lastPresented: Bool
        private var revision = 0
        private var attached = true

        init(isPresented: Binding<Bool>) {
            binding = isPresented
            lastPresented = isPresented.wrappedValue
        }

        func update(isPresented: Binding<Bool>, enabled: Bool) {
            if self.enabled != enabled || lastPresented != isPresented.wrappedValue { revision += 1 }
            binding = isPresented
            self.enabled = enabled
            lastPresented = isPresented.wrappedValue
        }

        func userDismissed() {
            let expectedRevision = revision
            Task { @MainActor [weak self] in
                // UIKit can finish a transition during a representable update.
                // Write SwiftUI state only after that update has returned.
                await Task.yield()
                guard let self, attached, enabled, revision == expectedRevision,
                      let controller, controller.inspectorEnabled,
                      !controller.isShowing(.inspector), binding.wrappedValue else { return }
                binding.wrappedValue = false
            }
        }

        func invalidate() { attached = false; revision += 1; controller = nil }
    }
}

@available(iOS 26.0, *)
@MainActor final class ReaderInspectorController: UISplitViewController, UISplitViewControllerDelegate {
    let documentHost: UIHostingController<AnyView>
    let inspectorHost: UIHostingController<AnyView>
    private let documentNavigation: UINavigationController
    private let inspectorNavigation: UINavigationController
    private let primaryNavigation: UINavigationController
    private(set) var inspectorEnabled = false
    private var requestedPresented = false
    private var targetWidth: CGFloat = 240
    private var minimumWidth: CGFloat = 320
    private var regularOverride = false
    private var transitionTarget: Bool?
    private var transitionRevision = 0
    private var appeared = false
    private var attached = true
    var onUserDismiss: (() -> Void)?

    init(content: AnyView, inspector: AnyView) {
        documentHost = UIHostingController(rootView: content)
        inspectorHost = UIHostingController(rootView: inspector)
        documentNavigation = UINavigationController(rootViewController: documentHost)
        inspectorNavigation = UINavigationController(rootViewController: inspectorHost)
        primaryNavigation = UINavigationController(rootViewController: UIViewController())
        super.init(style: .doubleColumn)
    }

    required init?(coder: NSCoder) { fatalError("ReaderInspectorController is created programmatically") }

    override func viewDidLoad() {
        super.viewDidLoad()
        delegate = self
        preferredSplitBehavior = .tile
        preferredDisplayMode = .secondaryOnly
        presentsWithGesture = false
        displayModeButtonVisibility = .never
        setViewController(primaryNavigation, for: .primary)
        setViewController(documentNavigation, for: .secondary)
        setViewController(inspectorNavigation, for: .inspector)
        hideOwnedNavigationBars()
        applyConfiguration()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        appeared = true
        applyConfiguration()
    }

    override func viewWillDisappear(_ animated: Bool) {
        appeared = false
        super.viewWillDisappear(animated)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        applyConfiguration()
    }

    func configure(enabled: Bool, presented: Bool, inspectorWidth: CGFloat, minimumContentWidth: CGFloat) {
        inspectorEnabled = enabled
        requestedPresented = presented
        targetWidth = inspectorWidth
        minimumWidth = minimumContentWidth
        if isViewLoaded { applyConfiguration() }
    }

    private func hideOwnedNavigationBars() {
        // These are our three known containers, not controllers discovered in
        // SwiftUI's implementation. The reading page keeps its outer toolbar.
        for navigation in [primaryNavigation, documentNavigation, inspectorNavigation] {
            if !navigation.isNavigationBarHidden { navigation.setNavigationBarHidden(true, animated: false) }
            if !navigation.isToolbarHidden { navigation.setToolbarHidden(true, animated: false) }
            // A collapsed split can stack its columns. These containers have
            // no reader navigation to pop; edge dismissal belongs to the outer
            // system zoom presentation, never to the hidden primary column.
            if let gesture = navigation.interactivePopGestureRecognizer, gesture.isEnabled { gesture.isEnabled = false }
            if let gesture = navigation.interactiveContentPopGestureRecognizer, gesture.isEnabled { gesture.isEnabled = false }
        }
    }

    private func applyConfiguration() {
        guard attached, isViewLoaded else { return }
        hideOwnedNavigationBars()
        if minimumSecondaryColumnWidth != minimumWidth { minimumSecondaryColumnWidth = minimumWidth }
        // Keep the interval valid while changing a fixed width: expand the
        // maximum before increasing the minimum; lower the minimum before
        // shrinking the maximum. The initial automatic bound stays untouched
        // until the other side is ready.
        if minimumInspectorColumnWidth > targetWidth { minimumInspectorColumnWidth = targetWidth }
        if maximumInspectorColumnWidth < targetWidth { maximumInspectorColumnWidth = targetWidth }
        if preferredInspectorColumnWidth != targetWidth { preferredInspectorColumnWidth = targetWidth }
        if minimumInspectorColumnWidth != targetWidth { minimumInspectorColumnWidth = targetWidth }
        if maximumInspectorColumnWidth != targetWidth { maximumInspectorColumnWidth = targetWidth }

        // A portrait sheet may legitimately leave isPresented=true. Finish
        // hiding the native inspector before removing its regular-size trait,
        // and never propagate this orientation change as a user dismissal.
        if inspectorEnabled, !regularOverride {
            regularOverride = true
            traitOverrides.horizontalSizeClass = .regular
        } else if !inspectorEnabled, !isShowing(.inspector), transitionTarget == nil, regularOverride {
            regularOverride = false
            traitOverrides.remove(UITraitHorizontalSizeClass.self)
        }
        guard appeared, view.window != nil, transitionTarget == nil else { return }
        let showInspector = inspectorEnabled && requestedPresented
        guard isShowing(.inspector) != showInspector else { return }
        if showInspector, isCollapsed { return } // didExpand / layout will retry.
        transitionTarget = showInspector
        transitionRevision += 1
        let ticket = transitionRevision
        if showInspector { show(.inspector) } else { hide(.inspector) }
        // UIKit does not call didShow/didHide delegate methods for programmatic
        // show/hide. Complete our own request using its system transition.
        if let coordinator = transitionCoordinator,
           coordinator.animate(alongsideTransition: nil, completion: { [weak self] _ in
               self?.finishTransition(ticket, target: showInspector)
           }) { return }
        // With no animation there may be no coordinator. A coordinator that
        // returns false may still call completion; the ticket makes this safe.
        Task { @MainActor [weak self] in
            await Task.yield()
            self?.finishTransition(ticket, target: showInspector)
        }
    }

    private func finishTransition(_ ticket: Int, target: Bool) {
        guard attached, transitionRevision == ticket, transitionTarget == target else { return }
        transitionTarget = nil
        applyConfiguration()
    }

    func splitViewController(_ svc: UISplitViewController,
                             topColumnForCollapsingToProposedTopColumn proposedTopColumn: UISplitViewController.Column) -> UISplitViewController.Column {
        .secondary
    }

    func splitViewController(_ svc: UISplitViewController,
                             displayModeForExpandingToProposedDisplayMode proposedDisplayMode: UISplitViewController.DisplayMode) -> UISplitViewController.DisplayMode {
        .secondaryOnly
    }

    func splitViewControllerDidExpand(_ svc: UISplitViewController) { applyConfiguration() }

    func splitViewController(_ svc: UISplitViewController, didShow column: UISplitViewController.Column) {
        guard column == .inspector, attached else { return }
        transitionTarget = nil
        applyConfiguration()
    }

    func splitViewController(_ svc: UISplitViewController, didHide column: UISplitViewController.Column) {
        guard column == .inspector, attached else { return }
        let programmatic = transitionTarget != nil || !inspectorEnabled || !appeared
        transitionTarget = nil
        if !programmatic, requestedPresented {
            requestedPresented = false
            onUserDismiss?()
        } else { applyConfiguration() }
    }

    func detach() {
        attached = false
        appeared = false
        transitionRevision += 1
        transitionTarget = nil
        onUserDismiss = nil
        delegate = nil
    }
}
