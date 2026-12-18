import SwiftUI
import PDFKit

@MainActor final class ReaderPDFController {
    static let annotationTag="reader-highlight"
    weak var bridge:ReaderBridge?
    weak var view:ReaderPDFView?
    let paperID:String
    let navigation = PDFNavigationState()
    var marks:[ReaderPDFMark]=[]
    var loaded=false
    var operation:Task<Void,Never>?
    var annotationIDs:[ObjectIdentifier:String]=[:]
    private static let active = NSHashTable<ReaderPDFController>.weakObjects()
    init(paperID:String,bridge:ReaderBridge?) {
        self.paperID=paperID;self.bridge=bridge
        Self.active.add(self)
    }
    static func refreshSynced(_ id: String) {
        for controller in active.allObjects where controller.paperID == id { controller.load() }
    }
    func load() {
        let paperID=paperID, previous=operation
        operation=Task { [weak self] in
            await previous?.value
            do {let marks=try await ReaderPDFMarkStore.shared.load(paperID);guard let self else{return}
                self.loaded=true;self.publish(marks)
            }catch{self?.bridge?.error="高亮没有读取：\(error.localizedDescription)"}
        }
    }
    func publish(_ marks:[ReaderPDFMark]) {
        let canonical=ReaderPDFMark.deduplicated(marks)
        self.marks=canonical;bridge?.pdfMarks=canonical;bridge?.onPDFMarksChanged?(canonical);draw()
    }
    func addSelection() {
        guard let view,let selection=view.currentSelection,let document=view.document else{return}
        let additions=ReaderPDFMark.selection(selection,in:document),previous=operation,paperID=paperID
        guard !additions.isEmpty else{return}
        operation=Task { [weak self,weak view] in
            await previous?.value
            guard let self,self.loaded else{self?.bridge?.error="高亮没有保存：原来的高亮还没读到";return}
            do {let marks=try await ReaderPDFMarkStore.shared.add(additions,to:paperID);self.publish(marks);view?.clearSelection()}
            catch{self.bridge?.error="高亮没有保存：\(error.localizedDescription)"}
        }
    }
    private func enqueueUpdate(_ id:String,note:String?,remove:Bool,expected:String?=nil)->Task<Void,Error> {
        let previous=operation,paperID=paperID
        let commit=Task { @MainActor [weak self] in
            await previous?.value
            guard let self,self.loaded else {throw ReaderError.message("高亮没有保存：原来的高亮还没读到")}
            let marks=try await ReaderPDFMarkStore.shared.update(id,note:note,remove:remove,in:paperID,expected:expected)
            self.publish(marks)
        }
        operation=Task { _ = try? await commit.value }
        return commit
    }
    func updateMarkAndWait(_ id:String,note:String?=nil,remove:Bool=false,expected:String?=nil) async throws {
        try await enqueueUpdate(id,note:note,remove:remove,expected:expected).value
    }
    func updateMark(_ id:String,note:String?=nil,remove:Bool=false) {
        let commit=enqueueUpdate(id,note:note,remove:remove,expected:marks.first { $0.id == id }?.note)
        Task { [weak self] in
            do {try await commit.value}
            catch{self?.bridge?.error="高亮没有保存：\(error.localizedDescription)"}
        }
    }
    func go(to page:Int) {
        guard let view,let destination=view.document?.page(at:page) else{return}
        view.go(to:destination)
        bridge?.onAction?(ReaderContentAction(kind:"restoreChrome"))
    }
    func restore(page: Int, offset: Double) -> Bool {
        guard let view, let url = view.document?.documentURL else { return false }
        do { return try navigation.restore(view, url: url, page: page, offset: offset) }
        catch { bridge?.error = error.localizedDescription; return false }
    }
    func setActive(_ active:Bool) {
        view?.accessibilityElementsHidden = !active
        view?.allScrollViews.forEach {$0.scrollsToTop=active}
        bridge?.auditScrollState(reason:"pdf-active:" + String(active))
    }
    func draw() {
        guard let document=view?.document else{return}
        for index in 0..<document.pageCount {
            guard let page=document.page(at:index) else{continue}
            for annotation in page.annotations where annotation.userName==Self.annotationTag {page.removeAnnotation(annotation)}
        }
        annotationIDs=[:]
        for mark in marks {
            guard mark.page > 0, mark.page <= document.pageCount, let page=document.page(at:mark.page-1) else{continue}
            for rect in mark.rects {
                let annotation=PDFAnnotation(bounds:rect.bounds(in:page.bounds(for:.cropBox)),forType:.highlight,withProperties:nil)
                annotation.color=UIColor.readerHex(mark.color).withAlphaComponent(mark.note.isEmpty ? 0.45:0.7)
                annotation.userName=Self.annotationTag
                page.addAnnotation(annotation);annotationIDs[ObjectIdentifier(annotation)]=mark.id
            }
        }
    }
    func mark(at point:CGPoint)->String? {
        guard let view,let page=view.page(for:point,nearest:false) else{return nil}
        let converted=view.convert(point,to:page)
        return page.annotations.first {$0.userName==Self.annotationTag && $0.bounds.insetBy(dx:-1,dy:-1).contains(converted)}
            .flatMap {annotationIDs[ObjectIdentifier($0)]}
    }
    func outline()->[ReaderPDFOutline] {
        guard let document=view?.document,let root=document.outlineRoot else{return []}
        var result:[ReaderPDFOutline]=[]
        func walk(_ node:PDFOutline,_ depth:Int) {
            for index in 0..<node.numberOfChildren {
                guard let child=node.child(at:index) else{continue}
                if let page=child.destination?.page {result.append(.init(id:result.count,title:child.label ?? "",depth:depth,page:document.index(for:page)))}
                if depth<3 {walk(child,depth+1)}
            }
        }
        walk(root,0);return result
    }
}

/// Delegate only for our chrome-reveal tap. PDFView's built-in gestures keep
/// their own delegates; optional UIKit delegate methods must not be forwarded
/// to PDFView merely because its imported declaration permits an override.
@MainActor final class ReaderPDFRevealGestureDelegate:NSObject,UIGestureRecognizerDelegate {
    weak var revealTap:UITapGestureRecognizer?
    func gestureRecognizer(_ gestureRecognizer:UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer:UIGestureRecognizer)->Bool {
        gestureRecognizer===revealTap || otherGestureRecognizer===revealTap
    }
}

@MainActor final class ReaderPDFView:PDFView {
    weak var readerController:ReaderPDFController?
    let revealGestureDelegate=ReaderPDFRevealGestureDelegate()
    #if DEBUG
    var gestureAudit: ReaderPDFGestureAudit?
    #endif
    var allScrollViews:[UIScrollView] {
        func collect(_ node:UIView)->[UIScrollView] { (node as? UIScrollView).map {[$0]} ?? node.subviews.flatMap(collect) }
        return subviews.flatMap(collect)
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        readerController?.bridge?.applyPendingPDFLocation()
        readerController?.bridge?.refreshViewportInsets()
        #if DEBUG
        gestureAudit?.refresh()
        #endif
    }
    #if DEBUG
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { gestureAudit?.refresh() }
    }
    #endif
    override func buildMenu(with builder:any UIMenuBuilder) {
        super.buildMenu(with:builder)
        guard builder.system == .context,let text=currentSelection?.string,!text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else{return}
        builder.insertSibling(UIMenu(title:"",options:.displayInline,children:[
            UIAction(title:"高亮所选") { [weak self] _ in self?.readerController?.addSelection() }
        ]),beforeMenu:.standardEdit)
    }
    @objc func tapped(_ gesture:UITapGestureRecognizer) {
        guard let controller=readerController else{return}
        if let id=controller.mark(at:gesture.location(in:self)) {
            controller.bridge?.onAction?(ReaderContentAction(kind:"editPDFMark",markID:id))
        } else {controller.bridge?.onAction?(ReaderContentAction(kind:"restoreChrome"))}
    }
}

struct PDFReader:UIViewRepresentable {
    var url:URL
    var paperID:String
    @Binding var page:Int
    var loadError:(String)->Void
    var bridge:ReaderBridge?=nil
    var isActive=true
    func makeCoordinator()->Coordinator {Coordinator(self)}
    func makeUIView(context:Context)->ReaderPDFView {
        let view=ReaderPDFView();view.autoScales=true;view.displayMode = .singlePageContinuous;view.displayDirection = .vertical
        view.backgroundColor = .systemBackground;view.isFindInteractionEnabled=true
        context.coordinator.controller.view=view;view.readerController=context.coordinator.controller
        bridge?.pdfView=view;bridge?.pdfController=context.coordinator.controller
        let tap=UITapGestureRecognizer(target:view,action:#selector(ReaderPDFView.tapped(_:)))
        tap.cancelsTouchesInView=false
        view.revealGestureDelegate.revealTap=tap
        tap.delegate=view.revealGestureDelegate
        view.addGestureRecognizer(tap)
        context.coordinator.observe(view)
        context.coordinator.controller.load()
        return view
    }
    func updateUIView(_ view:ReaderPDFView,context:Context) {
        let coordinator=context.coordinator;coordinator.parent=self
        coordinator.controller.bridge=bridge
        bridge?.pdfView=view;bridge?.pdfController=coordinator.controller
        do {
            let changed=view.document?.documentURL != url
            try coordinator.navigation.update(view,url:url,page:page)
            coordinator.controller.setActive(isActive)
            bridge?.applyPendingPDFLocation()
            if changed {
                coordinator.controller.draw()
                Task { @MainActor in bridge?.pdfOutline=coordinator.controller.outline() }
                coordinator.observeScroll(view)
            }
        }catch{
            guard !coordinator.reportedError else{return};coordinator.reportedError=true
            Task { @MainActor in loadError(error.localizedDescription) }
        }
    }
    static func dismantleUIView(_ view:ReaderPDFView,coordinator:Coordinator) {coordinator.cancel()}
    @MainActor final class Coordinator {
        var parent:PDFReader
        var observer:NSObjectProtocol?
        #if DEBUG
        private var scaleAuditObserver: NSObjectProtocol?
        #endif
        var scrollObservers:[NSKeyValueObservation]=[]
        var navigation: PDFNavigationState { controller.navigation }
        let controller:ReaderPDFController
        var reportedError=false
        var lastY:CGFloat=0
        var lastMoving:ReaderViewport?
        var settle:DispatchWorkItem?
        init(_ parent:PDFReader) {self.parent=parent;controller=ReaderPDFController(paperID:parent.paperID,bridge:parent.bridge)}
        func cancel() {
            #if DEBUG
            controller.view?.gestureAudit?.stop()
            controller.view?.gestureAudit = nil
            #endif
            if let observer {NotificationCenter.default.removeObserver(observer)}
            #if DEBUG
            if let scaleAuditObserver { NotificationCenter.default.removeObserver(scaleAuditObserver) }
            scaleAuditObserver = nil
            #endif
            scrollObservers=[]
        }
        func observe(_ view:ReaderPDFView) {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--ui-scroll-audit") {
                view.gestureAudit = ReaderPDFGestureAudit(view)
                scaleAuditObserver = NotificationCenter.default.addObserver(forName: .PDFViewScaleChanged,
                    object: view, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.parent.bridge?.auditScrollState(reason: "pdf-scale") }
                }
            }
            #endif
            observer=NotificationCenter.default.addObserver(forName:.PDFViewPageChanged,object:view,queue:.main) { [weak self] notification in
                MainActor.assumeIsolated {
                guard let self,!self.navigation.isRestoring,let view=notification.object as? PDFView,
                      let page=view.currentPage,let document=view.document else{return}
                let index=document.index(for:page)
                if self.parent.page != index {self.parent.page=index}
                Task { @MainActor [weak self] in
                    guard let self else{return}
                    let block=await self.parent.bridge?.blockForPDFPage(index)
                    guard self.parent.page==index else{return}
                    self.parent.bridge?.pdfBlock=block
                    if let block,self.parent.isActive {self.parent.bridge?.block=block}
                }
                guard self.parent.isActive else{return}
                PositionStore.saveReading(self.parent.paperID,view:"pdf",page:index,progress:ReaderPDFProgress.fraction(page:index,total:document.pageCount))
                }
            }
        }
        func observeScroll(_ view:ReaderPDFView) {
            scrollObservers=[]
            for scroll in view.allScrollViews {
                scroll.scrollsToTop=parent.isActive
                scrollObservers.append(scroll.observe(\.contentOffset,options:[.new]) { [weak self,weak scroll,weak view] _,_ in
                    MainActor.assumeIsolated {
                        self?.parent.bridge?.auditScrollState(reason:"pdf-offset")
                        guard let self,let scroll,let view,self.parent.isActive else{return}
                        let y=scroll.contentOffset.y;var event=ReaderViewport()
                        event.view="pdf";event.block=self.parent.bridge?.pdfBlock ?? self.parent.bridge?.block ?? 0;event.y=y;event.direction=y==self.lastY ? 0:y>self.lastY ? 1:-1;self.lastY=y
                        event.manual=scroll.isDragging || scroll.isDecelerating
                        event.atTop=y <= -scroll.adjustedContentInset.top+1
                        event.atBottom=y+scroll.bounds.height>=scroll.contentSize.height-1
                        if let document=view.document, let current=view.currentPage {
                            event.progress=ReaderPDFProgress.fraction(page:document.index(for:current),total:document.pageCount)
                        }
                        // Per-frame events made the reader redraw and save on every frame.
                        var moving=event;moving.y=0;moving.settled=false
                        if moving != self.lastMoving { self.lastMoving=moving;event.settled=false;self.parent.bridge?.emit(event) }
                        self.settle?.cancel()
                        let settled=event,paperID=self.parent.paperID,page=self.parent.page
                        let work=DispatchWorkItem { [weak self] in
                            guard let self,self.parent.isActive else{return}
                            self.lastMoving=nil
                            var final=settled;final.settled=true;self.parent.bridge?.emit(final)
                            if final.manual {PositionStore.saveReading(paperID,view:"pdf",page:page,pdfOffset:final.y,progress:final.progress)}
                        }
                        self.settle=work;DispatchQueue.main.asyncAfter(deadline:.now()+0.35,execute:work)
                    }
                })
            }
        }
    }
}

private extension UIColor {
    static func readerHex(_ raw:String)->UIColor {
        var text=raw.trimmingCharacters(in:CharacterSet(charactersIn:"#"))
        if text.count==3 {text=text.map {"\($0)\($0)"}.joined()}
        guard text.count==6,let value=UInt32(text,radix:16) else{return .systemYellow}
        return UIColor(red:CGFloat((value>>16)&255)/255,green:CGFloat((value>>8)&255)/255,blue:CGFloat(value&255)/255,alpha:1)
    }
}
