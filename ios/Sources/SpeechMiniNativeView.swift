import SwiftUI
import UIKit
import Symbols

/// Native contents only; the existing SwiftUI tab accessory owns glass and zoom.
struct SpeechMiniNativeView: UIViewRepresentable {
    var presentation: SpeechMiniPresentation
    var open: () -> Void
    var toggle: () -> Void
    var stop: () -> Void

    func makeUIView(context: Context) -> SpeechMiniNativeContainer {
        let view = SpeechMiniNativeContainer()
        view.update(presentation, open: open, toggle: toggle, stop: stop)
        return view
    }
    func updateUIView(_ view: SpeechMiniNativeContainer, context: Context) {
        view.update(presentation, open: open, toggle: toggle, stop: stop)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: SpeechMiniNativeContainer,
                     context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        return CGSize(width: width, height: 44)
    }
}

@MainActor final class SpeechMiniNativeContainer: UIView {
    private let actions = SpeechMiniActions()
    private let titleButton = SpeechMiniNativeButton(type: .system)
    private let playbackButton = SpeechMiniNativeButton(type: .system)
    private var rendered: SpeechMiniPresentation?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = false
        accessibilityIdentifier = "speech.mini"
        accessibilityContainerType = .semanticGroup
        backgroundColor = .clear
        titleButton.accessibilityIdentifier = "speech.mini.title"
        playbackButton.accessibilityIdentifier = "speech.mini.play"
        titleButton.contentHorizontalAlignment = .leading

        let medium = UITraitCollection(preferredContentSizeCategory: .medium)
        let titleBase = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: medium)
        let titleFont = UIFont.systemFont(ofSize: titleBase.pointSize, weight: .semibold)
        let captionFont = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: medium)
        var title = UIButton.Configuration.plain()
        title.titleAlignment = .leading
        title.titlePadding = 2
        title.titleLineBreakMode = .byTruncatingTail
        title.subtitleLineBreakMode = .byTruncatingTail
        title.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 8)
        title.baseForegroundColor = .label
        title.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { input in
            var output = input; output.font = titleFont; return output
        }
        title.subtitleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { input in
            var output = input; output.font = captionFont; output.foregroundColor = .secondaryLabel; return output
        }
        titleButton.configuration = title
        titleButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        var playback = UIButton.Configuration.plain()
        // Original playback symbol was 17 points; only text styles are medium.
        playback.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 17)
        playback.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 12)
        playback.symbolContentTransition = UISymbolContentTransition(.replace)
        playbackButton.configuration = playback
        playbackButton.scalesLargeContentImage = true

        install(button: titleButton, primary: { [weak actions] in actions?.open() })
        install(button: playbackButton, primary: { [weak actions] in actions?.toggle() })
        titleButton.translatesAutoresizingMaskIntoConstraints = false
        playbackButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleButton)
        addSubview(playbackButton)
        NSLayoutConstraint.activate([
            titleButton.leadingAnchor.constraint(equalTo: leadingAnchor),
            titleButton.topAnchor.constraint(equalTo: topAnchor),
            titleButton.bottomAnchor.constraint(equalTo: bottomAnchor),
            titleButton.trailingAnchor.constraint(equalTo: playbackButton.leadingAnchor),
            playbackButton.topAnchor.constraint(equalTo: topAnchor),
            playbackButton.bottomAnchor.constraint(equalTo: bottomAnchor),
            playbackButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            playbackButton.widthAnchor.constraint(equalToConstant: 56)
        ])
        // Keep two independent real controls and their complete labels.
        accessibilityElements = [titleButton, playbackButton]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: 44) }
    override func accessibilityPerformMagicTap() -> Bool { actions.toggle(); return true }

    private func install(button: SpeechMiniNativeButton, primary: @escaping () -> Void) {
        button.showsMenuAsPrimaryAction = false
        button.showsLargeContentViewer = true
        button.addInteraction(UILargeContentViewerInteraction(delegate: button))
        button.addAction(UIAction { _ in primary() }, for: .primaryActionTriggered)
        button.magicTap = { [weak actions] in actions?.toggle() }
        button.configureDeferredMenu(UIMenu(children: [UIAction(title: "结束朗读", image: UIImage(systemName: "stop.fill")) {
            [weak actions] _ in actions?.stop()
        }]))
    }

    func update(_ value: SpeechMiniPresentation, open: @escaping () -> Void,
                toggle: @escaping () -> Void, stop: @escaping () -> Void) {
        // Always refresh callbacks, even when presentation is unchanged.
        actions.update(open: open, toggle: toggle, stop: stop)
        guard rendered != value else { return }
        let previous = rendered
        rendered = value
        if previous?.title != value.title || previous?.subtitle != value.subtitle {
            var title = titleButton.configuration!
            title.title = value.title
            title.subtitle = value.subtitle
            titleButton.configuration = title
            titleButton.accessibilityLabel = value.readingLabel
            titleButton.largeContentTitle = value.title
        }
        if previous?.playbackSymbol != value.playbackSymbol || previous?.isLoading != value.isLoading {
            var playback = playbackButton.configuration!
            playback.image = UIImage(systemName: value.playbackSymbol)
            playback.showsActivityIndicator = value.isLoading
            playbackButton.configuration = playback
            playbackButton.largeContentImage = UIImage(systemName: value.playbackSymbol)
        }
        playbackButton.accessibilityLabel = value.playbackLabel
        playbackButton.accessibilityValue = value.playbackValue
        playbackButton.largeContentTitle = value.playbackLabel
    }
}

@MainActor private final class SpeechMiniNativeButton: UIButton, UILargeContentViewerInteractionDelegate {
    var magicTap: (() -> Void)?
    private var originalMenu: UIMenu?
    private var menuState = SpeechMiniMenuState()
    private var configurationTokens: [ObjectIdentifier: Int] = [:]
    private var observing = false

    func configureDeferredMenu(_ value: UIMenu) {
        originalMenu = value
        if !observing {
            observing = true
            NotificationCenter.default.addObserver(self, selector: #selector(viewerStatusChanged),
                name: UILargeContentViewerInteraction.enabledStatusDidChangeNotification, object: nil)
        }
        menuState.setEnabled(UILargeContentViewerInteraction.isEnabled)
        applyMenuState()
    }
    deinit { NotificationCenter.default.removeObserver(self) }

    private func applyMenuState() {
        let target = menuState.menuAttached ? originalMenu : nil
        if menu !== target { menu = target }
        if showsMenuAsPrimaryAction != menuState.temporaryPrimaryMenu {
            showsMenuAsPrimaryAction = menuState.temporaryPrimaryMenu
        }
    }
    @objc private func viewerStatusChanged() {
        let enabled = UILargeContentViewerInteraction.isEnabled
        guard enabled != menuState.lcvEnabled else { return }
        // An actual system setting change invalidates pending completion ownership.
        menuState.setEnabled(enabled)
        contextMenuInteraction?.dismissMenu()
        applyMenuState()
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            menuState.cancel()
            contextMenuInteraction?.dismissMenu()
            configurationTokens.removeAll()
            applyMenuState()
        } else {
            menuState.setEnabled(UILargeContentViewerInteraction.isEnabled)
            applyMenuState()
        }
    }

    func largeContentViewerInteraction(_ interaction: UILargeContentViewerInteraction,
                                      didEndOn item: (any UILargeContentViewerItem)?, at point: CGPoint) {
        // This delegate is called only for a successfully ended native LCV gesture.
        // Returning here replaces the default primary action; invalid/outside releases do nothing.
        let valid = interaction.view === self && (item as? UIView) === self
            && window != nil && isEnabled && !isHidden && alpha > 0
            && self.point(inside: point, with: nil) && originalMenu != nil
            && UILargeContentViewerInteraction.isEnabled
        guard menuState.beginFromLCV(validItem: valid) != nil else {
            return
        }
        applyMenuState()
        performPrimaryAction()
    }

    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
        willDisplayMenuFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?) {
        super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
        let token = menuState.menuWillDisplay()
        configurationTokens[ObjectIdentifier(configuration)] = token
    }
    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
        willEndFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?) {
        super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
        guard let token = configurationTokens.removeValue(forKey: ObjectIdentifier(configuration)) else {
            return
        }
        let completed = { [weak self] in
            guard let self else { return }
            guard self.menuState.finish(token) else {
                return
            }
            self.applyMenuState()
        }
        if let animator { animator.addCompletion(completed) } else { completed() }
    }

    override func accessibilityPerformMagicTap() -> Bool {
        guard let magicTap else { return false }
        magicTap()
        return true
    }
}
