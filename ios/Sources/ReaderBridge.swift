import SwiftUI
import WebKit
import PDFKit

struct ReaderHeading: Identifiable {
    var title: String
    var block: Int
    var level: Int
    var id: Int { block }
}

@MainActor final class ReaderBridge: ObservableObject {
    @Published var model: SpeechDocument?
    @Published var segments: [String] = []
    @Published var blocks: [Int] = []
    @Published var headings: [ReaderHeading] = []
    @Published var digestHeadings: [ReaderHeading] = []
    @Published var block = 0
    @Published var error: String?
    @Published var followDetached = false
    @Published var narrationVisible = false
    @Published var selection: ReaderSelection? {
        didSet { (activeWeb as? ReaderWebView)?.selectionChanged(selection) }
    }
    @Published var viewport = ReaderViewport()
    @Published var isReady = false
    /// The view whose web content process the system ended; the reader offers 重新载入.
    @Published var terminatedView: String?
    var onRendered: ((String) -> Void)?
    @Published var isFinding = false
    @Published var pdfOutline: [ReaderPDFOutline] = []
    @Published var pdfMarks: [ReaderPDFMark] = []
    @Published var pdfBlock:Int?
    var onAuditHighlight: ((Int, Double) -> Void)?
    private var auditEnabled = false
    var onSeek: ((Int, Bool) -> Void)?
    var onAction: ((ReaderContentAction) -> Void)?
    var onViewport: ((ReaderViewport) -> Void)?
    var onPDFMarksChanged: (([ReaderPDFMark]) -> Void)?
    var lastNarratedBlock: Int?
    private(set) var positionGeneration = 0
    private(set) var activeView = "text"
    private(set) var sourceMarkdown = ""
    private var sourceURL:URL?
    private(set) var textHighlights: [ReaderTextHighlight] = []
    weak var web: WKWebView?
    weak var digestWeb: WKWebView?
    weak var pdfView: PDFView?
    var pdfController: ReaderPDFController?
    private var pendingPDFLocation: (page: Int, offset: Double)?
    private var restoringPDFLocation = false
    var hasPositionInteraction = false
    private var numberNoticeCount = 0
    private var regenerationLabels: [String:String] = [:]
    private var generationStates: [String: [String: Any]] = [:]
    private var digestHasOverview:Bool?
    private var narrationIndex: Int?
    private var findObservation: Task<Void, Never>?
    private weak var panelWindow: UIWindow?
    private var panelFrame: CGRect?
    private var panelObservation: UUID?
    private var hasPanelInsets = false
    private var deliveredPanelInsets: [ObjectIdentifier: CGFloat] = [:]

    var activeWeb: WKWebView? { activeView == "digest" ? digestWeb : web }
    var startingSegment: Int { ReaderSegmentSelection.startingIndex(block: block, blocks: blocks) }
    var selectedHasHighlight: Bool {
        guard let selection else { return false }
        // A larger or partly overlapping selection must still reach the D68
        // add/absorb transaction. Offer cancellation only inside one old mark.
        return textHighlights.contains {
            $0.block == selection.block && $0.start <= selection.start && $0.end >= selection.end
        }
    }
    func restoreSelectionChrome(view: String, action: @escaping () -> Void) -> Bool {
        guard view == activeView, view == "text" || view == "digest", selection != nil,
              let web = activeWeb as? ReaderWebView else { return false }
        web.restoreSelectionChrome(action)
        return true
    }
    func cancelSelectionChromeRestore() {
        (web as? ReaderWebView)?.cancelSelectionChromeRestore()
        (digestWeb as? ReaderWebView)?.cancelSelectionChromeRestore()
    }
    func register(_ view: WKWebView, key: String) {
        if key == "digest" { digestWeb = view } else { web = view }
        deliveredPanelInsets.removeValue(forKey: ObjectIdentifier(view))
    }
    func loadedMarkdown(_ markdown: String, key: String, file:URL) {
        if key == "text" { sourceMarkdown = markdown;sourceURL=file }
    }
    func getSourceMarkdown() -> String { sourceMarkdown }
    func go(_ block: Int) {
        self.block = block
        if activeView == "pdf" {
            Task { [weak self] in
                guard let self,let paragraph=await self.paragraph(block),let page=paragraph.page else{return}
                self.pdfController?.go(to:page)
            }
        } else {call("window.readerGo(block)", ["block": block], web: activeWeb)}
    }
    /// Pages are zero-based. Pending restoration waits for PDFKit's first layout.
    func restorePDFLocation(page: Int, offset: Double) {
        guard offset.isFinite else { return }
        pendingPDFLocation = (max(0, page), offset)
        applyPendingPDFLocation()
    }
    func applyPendingPDFLocation() {
        guard !restoringPDFLocation, let location = pendingPDFLocation else { return }
        restoringPDFLocation = true
        defer { restoringPDFLocation = false }
        if pdfController?.restore(page: location.page, offset: location.offset) == true { pendingPDFLocation = nil }
    }
    func restoreLocation(block: Int, offset: Double = 0) {
        // K8-READY-AUDIT BEGIN
        #if DEBUG
        if activeView == "text" {
            auditUIEvent("k8:restore-submit", values: ["block": block, "offset": offset,
                "isReady": isReady, "modelPresent": model != nil, "webPresent": activeWeb != nil])
        }
        #endif
        // K8-READY-AUDIT END
        call("window.readerRestore({block: block,offset: offset})", ["block":block,"offset":offset], web: activeWeb)
    }
    /// Explicitly enabled only by the measurement harness; no events by default.
    func enableAudit(_ enabled: Bool) {
        auditEnabled = enabled
        call("window.readerAuditEnabled=enabled", ["enabled": enabled], web: web)
    }
    func highlight(_ index: Int, follow: Bool = true, reveal: Bool = false) {
        narrationIndex = index >= 0 ? index:nil
        if index<0 {followDetached=false; narrationVisible=false}
        call("window.readerHighlight(index,follow,reveal)", ["index":index,"follow":follow,"reveal":reveal], web:web)
    }
    func returnToNarration() {
        followDetached = false
        call("window.readerReturnToNarration()", web:web)
    }
    func detachFollow() {
        followDetached = true
        call("window.readerState({detached:true})", web:web)
    }
    func resize(_ size: Double) {
        for view in [web,digestWeb].compactMap({$0}) { call("window.readerSize(size)",["size":size],web:view) }
    }
    func setFont(_ key: String) {
        for view in [web,digestWeb].compactMap({$0}) {
            call("window.readerFont(css)",["css":ReadingTypography.cssFamilies(serifCJK:key != "sans")],web:view)
        }
    }
    func beginPanelObservation(_ observation: UUID) {
        panelObservation = observation
        panelFrame = nil
        panelWindow = nil
        hasPanelInsets = true
    }
    func observePanel(frame: CGRect, in window: UIWindow, observation: UUID) {
        guard panelObservation == observation else { return }
        panelFrame = frame
        panelWindow = window
        refreshViewportInsets()
    }
    func endPanelObservation(_ observation: UUID) {
        guard panelObservation == observation else { return }
        clearPanelObservation()
    }
    private func clearPanelObservation() {
        panelObservation = nil
        panelFrame = nil
        panelWindow = nil
        refreshViewportInsets()
    }
    private func observedPanelFrame(in window: UIWindow) -> CGRect? {
        guard let panelFrame, let panelWindow else { return nil }
        return panelWindow.convert(panelFrame, to: window)
    }
    /// A sheet covers only its intersection with each reader surface. Its full
    /// height also includes space below the reader's toolbar and safe area.
    func refreshViewportInsets() {
        guard hasPanelInsets else { return }
        for view in [web, digestWeb].compactMap({ $0 }) {
            guard let window = view.window else { continue }
            let overlap = ReaderOcclusionGeometry.bottomOverlap(
                content: view.convert(view.bounds, to: window), panel: observedPanelFrame(in: window))
            let identity = ObjectIdentifier(view)
            guard deliveredPanelInsets[identity] != overlap else { continue }
            deliveredPanelInsets[identity] = overlap
            call("window.readerInsets(0,16,panel)", ["panel": overlap], web: view)
        }
        if let pdf = pdfView as? ReaderPDFView, let window = pdf.window {
            let overlap = ReaderOcclusionGeometry.bottomOverlap(
                content: pdf.convert(pdf.bounds, to: window), panel: observedPanelFrame(in: window))
            let inset = UIEdgeInsets(top: 0, left: 0, bottom: 16 + overlap, right: 0)
            for scroll in pdf.allScrollViews where scroll.contentInset != inset {
                scroll.contentInset = inset
                scroll.verticalScrollIndicatorInsets = inset
            }
        }
    }
    func setPanelPresented(_ presented: Bool) {
        if presented { cancelSelectionChromeRestore() }
        else { clearPanelObservation() }
        for view in [web,digestWeb].compactMap({$0}) { call("window.readerState({panel:presented})",["presented":presented],web:view) }
    }
    func setFindPresented(_ presented: Bool) {
        if presented { cancelSelectionChromeRestore() }
        if isFinding != presented { isFinding = presented }
        if presented { detachFollow() }
        call("window.readerState({finding:presented})",["presented":presented],web:activeWeb)
    }
    func setActiveView(_ key: String) {
        guard activeView != key else { return }
        cancelSelectionChromeRestore()
        dismissFind()
        activeView = key; selection = nil
        for (name, view) in [("text",web),("digest",digestWeb)] {
            view?.scrollView.scrollsToTop = key == name
            view?.accessibilityElementsHidden = key != name
            call("window.readerState({active:active})",["active":key == name],web:view)
        }
        pdfController?.setActive(key == "pdf")
        if key == "text", !followDetached, let narrationIndex { highlight(narrationIndex) }
        auditScrollState(reason:"active:" + key)
    }
    func showFind() {
        setFindPresented(true)
        let interaction = activeView == "pdf" ? pdfView?.findInteraction : activeWeb?.findInteraction
        interaction?.presentFindNavigator(showingReplace:false)
        findObservation?.cancel()
        findObservation = Task { [weak self, weak interaction] in
            while !Task.isCancelled {
                try? await Task.sleep(for:.milliseconds(150))
                guard let self, let interaction else { return }
                if !interaction.isFindNavigatorVisible { self.setFindPresented(false); return }
            }
        }
    }
    func dismissFind() {
        findObservation?.cancel(); findObservation = nil
        activeWeb?.findInteraction?.dismissFindNavigator()
        pdfView?.findInteraction.dismissFindNavigator()
        setFindPresented(false)
    }
    func visibleBlock() async -> Int {
        (try? await activeWeb?.evaluateJavaScript("window.readerVisibleBlock()")) as? Int ?? block
    }
    func selectionContext() async -> ReaderSelection? {
        await decoded("window.readerSelection()", as:ReaderSelection.self) ?? selection
    }
    /// Read-only validation. It never changes the native selection or its geometry.
    func selectionEvidence(_ selected: ReaderSelection) async -> ReaderAnchor {
        var anchor = ReaderAnchor(block: selected.block, quote: selected.text, start: selected.start, end: selected.end)
        do { _ = try await validatedAnchor(anchor); anchor.captureValidated = true }
        catch { anchor.validationError = error.localizedDescription }
        return anchor
    }
    /// Preserve the original save verdict, then dismiss only this request's still-current range.
    func translationSelectionEvidence(_ selected: ReaderSelection) async -> ReaderAnchor {
        guard let sourceWeb = web,
              let data = try? JSONEncoder().encode(selected),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            return await selectionEvidence(selected)
        }
        // The identifier survives a JS-document replacement without reusing a local counter.
        let requestID = UUID().uuidString
        let token = (try? await sourceWeb.callAsyncJavaScript(
            "return window.readerBeginTranslationSelection(selection,requestID)",
            arguments: ["selection": object, "requestID": requestID], in: nil, contentWorld: .page)) as? String
        let anchor = await selectionEvidence(selected)
        if web === sourceWeb, activeView == "text", let token, token == requestID {
            _ = try? await sourceWeb.callAsyncJavaScript(
                "return window.readerConsumeTranslationSelection(token)",
                arguments: ["token": token], in: nil, contentWorld: .page)
        }
        return anchor
    }
    func validatedAnchor(_ anchor: ReaderAnchor) async throws -> String {
        if let error = anchor.validationError { throw ReaderError.message(error) }
        guard let web, let paragraph = await paragraph(anchor.block),
              let range = ReaderNoteRules.range(anchor, in: paragraph.text) else {
            throw ReaderError.message("选区无法在当前可见段落中定位，请重新选择后保存")
        }
        let selected = ReaderSelection(block: anchor.block, text: (paragraph.text as NSString).substring(with: range),
                                       start: range.location, end: NSMaxRange(range))
        let data = try JSONEncoder().encode(selected)
        let object = try JSONSerialization.jsonObject(with: data)
        let value = try await web.callAsyncJavaScript("return window.readerValidateSelection(selection,requireVisible)",
            arguments: ["selection": object, "requireVisible": anchor.captureValidated != true], in: nil, contentWorld: .page)
        guard let result = ReaderBridgeJSON.decodeObject(value, as: ReaderValidatedSelection.self) else {
            throw ReaderError.message("选区校验未返回有效结果，请重新选择后保存")
        }
        guard result.error == nil, let source = result.paragraph, result.anchor != nil else {
            throw ReaderError.message(result.error ?? "选区无法在当前可见段落中定位，请重新选择后保存")
        }
        return source
    }
    /// Capture an ordinary note using the same visible-heading rule as Ask.
    /// Explicit native selections take selectionEvidence instead of this fallback.
    func unselectedNoteAnchor(_ block: Int) async throws -> ReaderAnchor {
        guard let web else { throw ReaderError.message("当前段落尚未载入") }
        let value = try await web.callAsyncJavaScript("return window.readerNoteCapture(block)",
            arguments: ["block": block], in: nil, contentWorld: .page)
        guard let result = ReaderBridgeJSON.decodeObject(value, as: ReaderValidatedSelection.self) else {
            throw ReaderError.message("选区校验未返回有效结果，请重新选择后保存")
        }
        guard result.error == nil, var anchor = result.anchor, let paragraph = result.paragraph,
              ReaderNoteRules.range(anchor, in: paragraph) != nil else {
            throw ReaderError.message(result.error ?? "选区无法在当前可见段落中定位，请重新选择后保存")
        }
        anchor.captureValidated = true
        return anchor
    }
    /// Paragraph IDs for notes, numeric checks and edits always belong to the original manuscript.
    func paragraph(_ block: Int) async -> ReaderParagraph? {
        guard let web else { return nil }
        return await decoded("window.readerParagraph(\(block))", as:ReaderParagraph.self, in:web)
    }
    func blockForPDFPage(_ page:Int) async -> Int? {
        guard let web else{return nil}
        return (try? await web.callAsyncJavaScript("return window.readerBlockForPage(page)",
            arguments:["page":page],in:nil,contentWorld:.page)) as? Int
    }
    func findParagraph(matching text:String) async -> Int? {
        guard let web else {return nil}
        return (try? await web.callAsyncJavaScript("return window.readerFindParagraph(text)",
            arguments:["text":text],in:nil,contentWorld:.page)) as? Int
    }
    /// Returns a value snapshot. Call at the selection-menu action, before
    /// presenting a keyboard; subsequent DOM selection changes cannot alter it.
    func makeAskContext(title: String, selection: ReaderSelection? = nil,
                        document: SpeechDocument? = nil, heard: Set<Int> = [],
                        sentenceIndex: Int? = nil) async -> ReaderAskContext {
        let hasSourceLocation = activeView != "digest"
        let selectedSource = hasSourceLocation ? selection : nil
        let fallbackBlock = hasSourceLocation ? (selectedSource?.block ?? block) : -1
        guard let target = activeView == "digest" ? web : activeWeb else {
            // A PDF with no Markdown model has no paragraph-anchored full text.
            // Keep an actual selected quote if supplied; never manufacture body or counts.
            return ReaderAskContext(title: title, fullText: "", block: fallbackBlock,
                                    paragraph: selectedSource?.text ?? "", selection: selectedSource?.text,
                                    selectionStart: selectedSource?.start, selectionEnd: selectedSource?.end,
                                    selectionValidationError: selectedSource == nil ? nil : "选区无法在当前可见段落中定位，请重新选择后保存")
        }
        var playback: Any = NSNull()
        if hasSourceLocation, let document, let data = try? JSONEncoder().encode(document),
           let object = try? JSONSerialization.jsonObject(with: data) {
            playback = ["document": object, "weights": document.weights, "heard": heard.sorted(),
                        "sentenceIndex": sentenceIndex as Any? ?? NSNull()] as [String: Any]
        }
        var selected: Any = NSNull()
        if let selection = selectedSource, let data = try? JSONEncoder().encode(selection),
           let object = try? JSONSerialization.jsonObject(with: data) { selected = object }
        let location: Any
        if !hasSourceLocation { location = -1 }
        else if activeView == "pdf" { location = pdfBlock ?? block }
        else { location = NSNull() }
        if let value = try? await target.callAsyncJavaScript("return window.readerAskSnapshot(selection,location,playback)",
            arguments: ["selection": selected, "location": location, "playback": playback], in: nil, contentWorld: .page),
           let data = try? JSONSerialization.data(withJSONObject: value),
           var context = try? JSONDecoder().decode(ReaderAskContext.self, from: data) {
            context.title = title
            return context
        }
        return ReaderAskContext(title: title, fullText: "", block: fallbackBlock,
                                paragraph: selectedSource?.text ?? "", selection: selectedSource?.text,
                                    selectionStart: selectedSource?.start, selectionEnd: selectedSource?.end,
                                    selectionValidationError: selectedSource == nil ? nil : "选区无法在当前可见段落中定位，请重新选择后保存")
    }
    func fullText() async -> String {
        (try? await activeWeb?.evaluateJavaScript("window.readerFullText()")) as? String ?? ""
    }
    /// Call after the service commits the Markdown edit. Reload through the same
    /// parser so sentence indices, speech text and visible text cannot diverge.
    func patchTranslation(block: Int, text: String) async throws {
        guard let web,let file=sourceURL else { throw ReaderError.message("阅读稿尚未载入") }
        let markdown=try await ReaderMarkdownSource.load(file)
        sourceMarkdown=markdown
        _ = try await web.callAsyncJavaScript("window.readerReload(md)",arguments:["md":markdown],in:nil,contentWorld:.page)
    }
    func applyTextHighlights(_ highlights: [ReaderTextHighlight]) {
        textHighlights = highlights
        guard let data = try? JSONEncoder().encode(highlights), let json = String(data:data,encoding:.utf8) else { return }
        call("window.readerHighlights(JSON.parse(json))",["json":json],web:web)
    }
    func showTranslation(block: Int, source: String, result: String?, error: String?, saved: Bool = false, pending: Bool = false) {
        call("window.readerTranslation(block,source,result,error,saved,pending)",
             ["block":block,"source":source,"result":result as Any? ?? NSNull(),"error":error as Any? ?? NSNull(),
              "saved":saved,"pending":pending],web:web)
    }
    func translationSaveState(saved: Bool, pending: Bool) {
        call("window.readerTranslationSaveState(saved,pending)",["saved":saved,"pending":pending],web:web)
    }
    func numericNotice(count: Int) {
        numberNoticeCount=max(0,count)
        call("window.readerNumericNotice(count)",["count":numberNoticeCount],web:web)
    }
    func setRegenerationAction(label: String?, view: String? = nil) {
        let key = view ?? activeView
        regenerationLabels[key]=label
        call("window.readerRegeneration(label)",["label":label as Any? ?? NSNull()],web:key == "digest" ? digestWeb : web)
    }
    /// Progress is a fraction in 0...1. Keep the old manuscript readable while its replacement runs.
    func setGenerationState(view: String, stage: String?, progress: Double, error: String?, running: Bool) {
        let state: [String: Any] = ["view": view, "stage": stage as Any? ?? NSNull(),
            "progress": min(1, max(0, progress)), "error": error as Any? ?? NSNull(), "running": running]
        generationStates[view] = state
        call("window.readerGeneration(state)", ["state": state], web: ["digest", "overview"].contains(view) ? digestWeb : web)
    }
    func setOverviewAvailable(_ available:Bool) {
        digestHasOverview=available
        call("window.readerOverview(available)",["available":available],web:digestWeb)
    }
    func didRender(_ key:String) {
        let target=key == "digest" ? digestWeb:web
        if let target { deliveredPanelInsets.removeValue(forKey: ObjectIdentifier(target)) }
        refreshViewportInsets()
        defer { onRendered?(key) }
        if key == "text" {
            enableAudit(auditEnabled)
            numericNotice(count:numberNoticeCount)
            applyTextHighlights(textHighlights)
            if let pdfView,let page=pdfView.currentPage,let document=pdfView.document {
                let index=document.index(for:page)
                Task { [weak self] in
                    guard let self else{return}
                    let block=await self.blockForPDFPage(index)
                    self.pdfBlock=block
                    if self.activeView == "pdf",let block {self.block=block}
                }
            }
        }
        call("window.readerRegeneration(label)",["label":regenerationLabels[key] as Any? ?? NSNull()],web:target)
        if key == "digest",let digestHasOverview {
            call("window.readerOverview(available)",["available":digestHasOverview],web:digestWeb)
        }
        if let state = generationStates[key] {
            call("window.readerGeneration(state)", ["state": state], web: target)
        }
        if key == "digest", let overview = generationStates["overview"] {
            call("window.readerGeneration(state)", ["state": overview], web: digestWeb)
        }
    }
    func performSelectionAction(_ kind: String) {
        guard activeView == "text", let selection else { return }
        if kind == "speak" {
            if onAction == nil, let sentence=selection.sentence { onSeek?(sentence,true) }
            returnToNarration()
        }
        onAction?(ReaderContentAction(kind:kind,selection:selection,view:activeView))
    }
    func resetPositionForNewDocument(_ paperID: String) {
        cancelSelectionChromeRestore()
        positionGeneration += 1
        web = nil; digestWeb = nil
        deliveredPanelInsets.removeAll()
        segments = []; blocks = []; headings = []; model = nil
        lastNarratedBlock = nil; block = 0; isReady = false; selection = nil; narrationVisible = false
    }
    func capturePosition(_ paperID: String, from view: WKWebView? = nil, viewKey: String? = nil) {
        guard hasPositionInteraction else { return }
        let capturedAt = Date(), key = viewKey ?? activeView
        (view ?? activeWeb)?.evaluateJavaScript("window.readerLocation()") { result,_ in
            guard let location = result as? [String:Any], let block = location["block"] as? Int else { return }
            PositionStore.saveReading(paperID,view:key,block:block,offset:location["offset"] as? Double,capturedAt:capturedAt)
        }
    }
    func emit(_ event: ReaderViewport) {
        if event.manual { hasPositionInteraction=true }
        if event.view == "text", narrationVisible != event.narrationVisible { narrationVisible = event.narrationVisible }
        if viewport != event { viewport = event }
        if block != event.block { block = event.block }
        // Manual scroll events are events, not just values: equal coordinates
        // still save interaction timestamps and must reach the owner.
        onViewport?(event)
    }
    #if DEBUG
    private var scrollAuditSequence = 0
    private let scrollAuditSession = UUID().uuidString
    #endif
    // UI-EVENT-AUDIT BEGIN
    /// Temporary opt-in event evidence. Values are snapshotted before the actor write;
    /// no publisher, selection, navigation, or business callback is changed.
    func auditUIEvent(_ reason: String, values: [String: Any] = [:]) {
        #if DEBUG
        guard ProcessInfo.processInfo.arguments.contains("--ui-scroll-audit") else { return }
        guard JSONSerialization.isValidJSONObject(values) else { return }
        var event = values
        scrollAuditSequence += 1
        event["reason"] = "ui:" + reason
        event["epoch"] = Date().timeIntervalSince1970
        event["sequence"] = scrollAuditSequence
        event["view"] = activeView
        auditPosition(event)
        #endif
    }
    // UI-EVENT-AUDIT END
    /// A separate diagnostic stream retains semantic locations across reflow;
    /// it never publishes UI state or calls a navigation/follow operation.
    func auditPosition(_ snapshot: [String:Any]) {
        #if DEBUG
        guard ProcessInfo.processInfo.arguments.contains("--ui-scroll-audit") else { return }
        var values=snapshot
        let key=snapshot["view"] as? String
        let observedWeb=key == "text" ? web : key == "digest" ? digestWeb : nil
        if let observedWeb {
            func rectangle(_ rect:CGRect)->[String:CGFloat] {
                ["x":rect.minX,"y":rect.minY,"width":rect.width,"height":rect.height]
            }
            values["nativeWeb"] = [
                "frame":rectangle(observedWeb.convert(observedWeb.bounds,to:nil)),
                "bounds":rectangle(observedWeb.bounds),
                "readable":rectangle(observedWeb.safeAreaLayoutGuide.layoutFrame),
                "displayScale":observedWeb.traitCollection.displayScale,
                "active":key == activeView,
                "offsetX":observedWeb.scrollView.contentOffset.x,
                "offsetY":observedWeb.scrollView.contentOffset.y
            ]
            if let window = observedWeb.window, let frame = observedPanelFrame(in: window) {
                values["nativePanel"] = ["frame": rectangle(frame), "source": "presentation-controller"]
            }
        }
        values["session"]=scrollAuditSession
        values["pid"]=ProcessInfo.processInfo.processIdentifier
        values["receivedAt"]=Date().timeIntervalSince1970
        if let data=try? JSONSerialization.data(withJSONObject:values,options:[.sortedKeys]) {
            Task { await ReaderScrollAuditWriter.position.append(data) }
        }
        #endif
    }
    /// Opt-in diagnostics only: observe every live surface without altering offsets or flags.
    func auditScrollState(reason: String) {
        #if DEBUG
        guard ProcessInfo.processInfo.arguments.contains("--ui-scroll-audit") else { return }
        func snapshot(_ scroll: UIScrollView) -> [String: Any] {
            ["type": String(describing: type(of: scroll)), "identity": String(describing: ObjectIdentifier(scroll)),
             "x": scroll.contentOffset.x, "y": scroll.contentOffset.y, "scrollsToTop": scroll.scrollsToTop,
             "windowY": scroll.convert(scroll.bounds, to: nil).minY,
             "safeTop": scroll.safeAreaInsets.top, "safeBottom": scroll.safeAreaInsets.bottom,
             "width": scroll.bounds.width, "height": scroll.bounds.height,
             "contentWidth": scroll.contentSize.width, "contentHeight": scroll.contentSize.height]
        }
        scrollAuditSequence += 1
        var values: [String: Any] = ["reason": reason, "active": activeView, "epoch": Date().timeIntervalSince1970,
            "sequence": scrollAuditSequence, "session": scrollAuditSession, "pid": ProcessInfo.processInfo.processIdentifier]
        if let web { values["text"] = snapshot(web.scrollView) }
        if let digestWeb { values["digest"] = snapshot(digestWeb.scrollView) }
        let pdf = (pdfView as? ReaderPDFView)?.allScrollViews ?? []
        values["pdfCount"] = pdf.count; values["pdf"] = pdf.map(snapshot)
        if let pdfView {
            let frame = pdfView.convert(pdfView.bounds, to: nil)
            values["pdfScale"] = pdfView.scaleFactor
            values["pdfAutoScale"] = pdfView.scaleFactorForSizeToFit
            values["pdfFrame"] = ["x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height]
        }
        if let data = try? JSONSerialization.data(withJSONObject: values, options: [.sortedKeys]),
           let json = String(data: data, encoding: .utf8) {
            NSLog("ReaderScrollAudit %@", json)
            Task { await ReaderScrollAuditWriter.shared.append(data) }
        }
        #endif
    }
    func call(_ script: String, _ arguments: [String:Any] = [:], web: WKWebView?) {
        web?.callAsyncJavaScript(script,arguments:arguments,in:nil,in:.page) { _ in }
    }
    private func decoded<T:Decodable>(_ script: String, as type:T.Type, in view:WKWebView? = nil) async -> T? {
        let value = try? await (view ?? activeWeb)?.evaluateJavaScript(script)
        return ReaderBridgeJSON.decodeObject(value, as: type)
    }
}

#if DEBUG
/// Diagnostic-only sidecar. No writer is accessed without --ui-scroll-audit.
/// Sequence/session fields retain event order even if asynchronous tasks arrive out of order.
private actor ReaderScrollAuditWriter {
    static let shared = ReaderScrollAuditWriter()
    static let position = ReaderScrollAuditWriter(url: FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0]
        .appendingPathComponent("ReaderPositionAudit.jsonl"))
    private var handle: FileHandle?
    private let url: URL
    init(url: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ReaderScrollAudit.jsonl")) { self.url = url }
    func append(_ data: Data) {
        do {
            if handle == nil {
                if !FileManager.default.fileExists(atPath: url.path) {
                    guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                }
                handle = try FileHandle(forWritingTo: url)
                try handle?.seekToEnd()
            }
            var line = data; line.append(0x0a)
            try handle?.write(contentsOf: line)
        } catch { NSLog("ReaderScrollAudit sidecar failed: %@", error.localizedDescription) }
    }
}
#endif
