import UIKit
import WebKit

/// Owns public responder-chain editing and accessibility custom actions. The
/// system edit menu (including Copy, Translate and Look Up) is preserved.
@MainActor final class ReaderWebView: WKWebView, @preconcurrency UIEditMenuInteractionDelegate {
    weak var readerBridge: ReaderBridge?
    var viewKey = "text"
    var paragraphs: [ReaderAccessibilityParagraph] = []
    private var mediaSelection:ReaderSelection?
    private lazy var mediaMenu=UIEditMenuInteraction(delegate:self)
    private var paragraphElements: [ReaderParagraphElement] = []
    private var selectionGeometry = ReaderSelectionGeometry()
    private lazy var selectionReveal = ReaderSelectionRevealController(web: self)

    func installSelectionRevealObservation() { selectionReveal.install() }
    func selectionChanged(_ selection: ReaderSelection?) { selectionReveal.selectionChanged(selection) }
    func restoreSelectionChrome(_ action: @escaping () -> Void) {
        selectionReveal.restoreChromeAfterSelection(action)
    }
    func cancelSelectionChromeRestore() { selectionReveal.cancel() }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard window != nil else { return }
        let frame = convert(bounds, to: nil)
        let delta = selectionGeometry.compensation(frame: frame,
            hasSelection: readerBridge?.selection != nil && readerBridge?.activeView == viewKey,
            dragging: scrollView.isDragging, suppressOrigin: selectionReveal.suppressesReleasedToolbarOrigin)
        if abs(delta) > 0.01 {
            // UIKit's text interaction is still tracking the stationary finger.
            // Move the scroll coordinate with the surface origin in this same
            // layout pass, so the selected text does not move underneath it.
            scrollView.contentOffset.y += delta
        }
        selectionReveal.didLayout(frame: frame)
        readerBridge?.refreshViewportInsets()
        #if DEBUG
        if abs(delta) > 0.01 { readerBridge?.auditScrollState(reason: "selection-origin:" + viewKey) }
        #endif
    }

    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with:builder)
        guard viewKey == "text", builder.system == .context, let bridge = readerBridge, bridge.selection != nil else { return }
        let action: (String,String) -> UIAction = { [weak bridge] title,kind in
            UIAction(title:title) { _ in bridge?.performSelectionAction(kind) }
        }
        let more = UIMenu(title:"更多",children:[
            action("就所选问 AI…","ask"), action("为所选记笔记…","note"),
            action("改译文…","editTranslation"),
            UIAction(title:bridge.selection?.page.map { "跳到 PDF 第 \($0+1) 页" } ?? "跳到 PDF",attributes:bridge.selection?.page == nil ? .disabled : []) { [weak bridge] _ in
                bridge?.performSelectionAction("openPDF")
            }
        ])
        let own = UIMenu(title:"",options:.displayInline,children:[
            action("从这一句开始朗读","speak"),
            action(bridge.selectedHasHighlight ? "取消高亮" : "高亮所选",bridge.selectedHasHighlight ? "removeHighlight" : "highlight"),
            action("译成中文","translate"), more
        ])
        builder.insertSibling(own,beforeMenu:.standardEdit)
    }
    func showMediaMenu(selection:ReaderSelection,point:CGPoint) {
        guard viewKey == "text" else { return }
        mediaSelection=selection
        if mediaMenu.view == nil {addInteraction(mediaMenu)}
        mediaMenu.presentEditMenu(with:UIEditMenuConfiguration(identifier:nil,sourcePoint:point))
    }
    func editMenuInteraction(_ interaction:UIEditMenuInteraction,menuFor configuration:UIEditMenuConfiguration,
                             suggestedActions:[UIMenuElement])->UIMenu? {
        guard viewKey == "text", let selection=mediaSelection else{return nil}
        return UIMenu(children:[UIAction(title:"从这里开始朗读") { [weak self] _ in
            self?.readerBridge?.onAction?(ReaderContentAction(kind:"speak",selection:selection,view:self?.viewKey))
        }])
    }
    func updateParagraphs(_ items: [ReaderAccessibilityParagraph]) {
        paragraphs = items
        // A block is a source location, not a unique accessibility identity.
        // Keep separate language/occurrence elements, and consume each old
        // element once so a layout refresh never aliases or drops paragraphs.
        var existing=Dictionary(grouping:paragraphElements) {
            $0.paragraph.id ?? "\($0.paragraph.block)|\($0.paragraph.language)"
        }
        paragraphElements=items.map { paragraph in
            let key=paragraph.id ?? "\(paragraph.block)|\(paragraph.language)"
            if var candidates=existing[key], !candidates.isEmpty {
                let element=candidates.removeFirst()
                existing[key]=candidates
                element.update(paragraph)
                return element
            }
            return ReaderParagraphElement(web:self,paragraph:paragraph)
        }
    }
    override var accessibilityElements: [Any]? {
        get {
            if UIAccessibility.isVoiceOverRunning, !paragraphElements.isEmpty { return paragraphElements }
            return super.accessibilityElements
        }
        set { super.accessibilityElements = newValue }
    }
    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        guard direction == .up || direction == .down else { return super.accessibilityScroll(direction) }
        let delta = scrollView.bounds.height * (direction == .down ? 0.8 : -0.8)
        let next = min(max(-scrollView.adjustedContentInset.top,scrollView.contentOffset.y+delta),
                       max(0,scrollView.contentSize.height-scrollView.bounds.height))
        readerBridge?.detachFollow()
        scrollView.setContentOffset(CGPoint(x:0,y:next),animated:!UIAccessibility.isReduceMotionEnabled)
        UIAccessibility.post(notification:.pageScrolled,argument:nil)
        return true
    }
}

@MainActor private final class ReaderParagraphElement: UIAccessibilityElement {
    weak var web: ReaderWebView?
    private(set) var paragraph: ReaderAccessibilityParagraph
    init(web: ReaderWebView, paragraph: ReaderAccessibilityParagraph) {
        self.web = web; self.paragraph = paragraph
        super.init(accessibilityContainer:web)
        update(paragraph)
    }
    func update(_ paragraph:ReaderAccessibilityParagraph) {
        self.paragraph=paragraph
        accessibilityLabel=paragraph.text;accessibilityLanguage=paragraph.language
        accessibilityValue=paragraph.value
        switch paragraph.role {
        case "button":accessibilityTraits = .button
        case "link":accessibilityTraits = .link
        case "image":accessibilityTraits = .image
        default:accessibilityTraits = paragraph.heading ? [.header,.staticText]:.staticText
        }
        accessibilityCustomActions = web?.viewKey == "text" && paragraph.block >= 0 && (paragraph.role == nil || paragraph.role == "text") ? [
            ("从这一段开始朗读","speak"),("高亮这一段","highlight"),("记笔记…","note"),("问 AI…","ask")
        ].map { title,kind in
            UIAccessibilityCustomAction(name:title) { [weak self] _ in
                guard let self,let web=self.web else{return false}
                web.callAsyncJavaScript("window.readerParagraphAction(kind,block)",
                    arguments:["kind":kind,"block":self.paragraph.block],in:nil,in:.page) { _ in }
                return true
            }
        } : nil
    }
    override var accessibilityFrame: CGRect {
        get {
            guard let web else { return .zero }
            let frame = CGRect(x:paragraph.x,y:paragraph.y-web.scrollView.contentOffset.y,
                               width:paragraph.width,height:paragraph.height)
            return UIAccessibility.convertToScreenCoordinates(frame,in:web)
        }
        set { }
    }
    override func accessibilityActivate() -> Bool {
        if paragraph.action == "activate", let id=paragraph.id {
            web?.callAsyncJavaScript("window.readerAccessibilityActivate(id)",arguments:["id":id],in:nil,in:.page) { _ in }
        } else {web?.readerBridge?.onAction?(ReaderContentAction(kind:"restoreChrome"))}
        return true
    }
}
