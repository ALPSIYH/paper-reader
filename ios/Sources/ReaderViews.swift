import SwiftUI
import WebKit
import PDFKit
import CryptoKit

struct MarkdownReader: UIViewRepresentable {
    var file: URL
    var paper: PreparedPaper
    var language: String
    var displayLanguage: String
    var size: Double
    @ObservedObject var bridge: ReaderBridge
    #if READER_APP
    @ObservedObject var sections = MobileSections.shared
    #endif
    var openPDF: (Int) -> Void
    var viewKey = "text"
    var isActive = true
    var font = "serif"

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> WKWebView {
        let cfg=WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        cfg.userContentController.add(context.coordinator,name:"reader")
        cfg.setURLSchemeHandler(context.coordinator,forURLScheme:"paper-asset")
        do {
            try ReaderWebResources.install(in: cfg, phoneReader: UIDevice.current.userInterfaceIdiom == .phone)
        } catch { bridge.error = error.localizedDescription }
        for name in ["reader-core","mobile"] {
            if let u=Bundle.main.url(forResource:name,withExtension:"js",subdirectory:"Reader"), let js=try? String(contentsOf:u,encoding:.utf8) {
                cfg.userContentController.addUserScript(WKUserScript(source:js,injectionTime:.atDocumentEnd,forMainFrameOnly:true))
            }
        }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-scroll-audit"),
           let url=Bundle.main.url(forResource:"position-audit",withExtension:"js",subdirectory:"Reader"),
           let script=try? String(contentsOf:url,encoding:.utf8) {
            cfg.userContentController.addUserScript(WKUserScript(source:script,injectionTime:.atDocumentEnd,forMainFrameOnly:true))
        }
        #endif
        let web=ReaderWebView(frame:.zero,configuration:cfg)
        web.readerBridge=bridge; web.viewKey=viewKey
        web.installSelectionRevealObservation()
        web.isFindInteractionEnabled=true
        web.navigationDelegate=context.coordinator
        web.isOpaque=false; web.backgroundColor = .clear
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.delegate=context.coordinator
        web.scrollView.pinchGestureRecognizer?.isEnabled=false
        web.scrollView.scrollsToTop=isActive
        bridge.register(web,key:viewKey)
        if let url=Bundle.main.url(forResource:"shell",withExtension:"html",subdirectory:"Reader"),let html=try? String(contentsOf:url,encoding:.utf8) {
            web.loadHTMLString(html,baseURL:nil)
        }
        return web
    }
    func updateUIView(_ web: WKWebView,context:Context) {
        context.coordinator.parent=self
        web.scrollView.scrollsToTop=isActive
        web.accessibilityElementsHidden = !isActive
        context.coordinator.updateState(web, active:isActive, key:viewKey)
        if context.coordinator.loaded { context.coordinator.render(web) }
    }
    static func dismantleUIView(_ web: WKWebView,coordinator:Coordinator) {
        coordinator.capturePosition(web)
        (web as? ReaderWebView)?.cancelSelectionChromeRestore()
        coordinator.isActive = false
        web.configuration.userContentController.removeScriptMessageHandler(forName:"reader")
        web.navigationDelegate=nil
        web.scrollView.delegate=nil
        coordinator.renderTask?.cancel()
    }
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler, WKURLSchemeHandler, UIScrollViewDelegate {
        var parent: MarkdownReader
        var loaded=false
        var rendered=""
        var renderedSize: Double?
        var renderedDisplay: String?
        var renderedFont: String?
        var renderTask: Task<Void,Never>?
        var isActive=true
        var positionGeneration=0
        var renderedActivity: (key:String, active:Bool)?
        init(_ parent:MarkdownReader){self.parent=parent}
        func webView(_ webView:WKWebView,didFinish navigation:WKNavigation!){
            loaded=true; renderedActivity=nil; render(webView)
        }
        func updateState(_ web:WKWebView, active:Bool, key:String) {
            guard loaded else { return }
            guard renderedActivity?.key != key || renderedActivity?.active != active else { return }
            renderedActivity=(key,active)
            parent.bridge.call("window.readerState({active:active,view:view})",["active":active,"view":key],web:web)
        }
        func render(_ web:WKWebView){
            let rules = try? SharedReading.rules()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            var ruleText = rules.flatMap { try? encoder.encode($0) }.flatMap { String(data: $0, encoding: .utf8) } ?? "null"
            #if READER_APP
            if parent.viewKey == "text" { ruleText = MobileSections.shared.rules(ruleText, file: parent.file) }
            #endif
            let stamp=(try? parent.file.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate?.timeIntervalSince1970) ?? 0
            let token=parent.file.path+"|"+String(stamp)+"|"+parent.language+"|"+ruleText
            if token==rendered {
                if renderedFont != parent.font { renderedFont=parent.font;parent.bridge.setFont(parent.font) }
                if renderedSize != parent.size {
                    renderedSize = parent.size
                    parent.bridge.resize(parent.size)
                }
                if renderedDisplay != parent.displayLanguage {
                    renderedDisplay = parent.displayLanguage
                    web.callAsyncJavaScript("window.readerDisplay(display)", arguments:["display":parent.displayLanguage], in:nil, in:.page) { _ in }
                }
                return
            }
            let replacing = !rendered.isEmpty
            rendered=token
            renderTask?.cancel()
            let file=parent.file
            renderTask=Task { [weak self,weak web] in
                do {
                    let md=try await ReaderMarkdownSource.load(file)
                    guard !Task.isCancelled,let self,let web,self.rendered==token else{return}
                    #if READER_APP
                    if self.parent.viewKey == "text" {
                        await MobileSections.shared.prepare(self.parent.paper.id, url: file, markdown: md)
                        guard !Task.isCancelled, self.rendered == token else { return }
                        ruleText = MobileSections.shared.rules(ruleText, file: file)
                    }
                    #endif
                    self.renderedSize=self.parent.size;self.renderedDisplay=self.parent.displayLanguage
                    self.renderedFont=self.parent.font;self.positionGeneration=self.parent.bridge.positionGeneration
                    self.parent.bridge.loadedMarkdown(md,key:self.parent.viewKey,file:file)
                    self.updateState(web, active:self.parent.isActive, key:self.parent.viewKey)
                    // Opening from a list always starts at the title. Resumption is explicit.
                    _ = try await web.callAsyncJavaScript(replacing ? "window.readerReload(md,lang,size,display,JSON.parse(rules))" : "window.readerRender(md,lang,size,0,display,JSON.parse(rules))",
                        arguments:["rules":ruleText,"md":md,"lang":self.parent.language,"size":self.parent.size,
                                   "display":self.parent.displayLanguage],in:nil,contentWorld:.page)
                    self.parent.bridge.setFont(self.parent.font)
                    let paper=self.parent.paper.paper
                    self.parent.bridge.call("window.readerMetadata(metadata)",
                        ["metadata":["journal":paper.journal,"authors":paper.authors,"year":paper.year]],web:web)
                }catch{self?.parent.bridge.error=error.localizedDescription}
            }
        }

        func capturePosition(_ web: WKWebView) {
            guard loaded, positionGeneration == parent.bridge.positionGeneration else { return }
            parent.bridge.capturePosition(parent.paper.id,from:web,viewKey:parent.viewKey)
        }
        func userContentController(_ controller:WKUserContentController,didReceive message:WKScriptMessage){
            guard isActive, positionGeneration == parent.bridge.positionGeneration,
                  let b=message.body as? [String:Any],let type=b["type"] as? String else{return}
            switch type {
            case "parsed":
                if parent.viewKey == "text", let model = b["model"], let data = try? JSONSerialization.data(withJSONObject: model) {
                    parent.bridge.model = try? JSONDecoder().decode(SpeechDocument.self, from: data)
                }
                if parent.viewKey == "text" {
                    parent.bridge.segments=b["segments"] as? [String] ?? []
                    parent.bridge.blocks=b["blocks"] as? [Int] ?? []
                }
                fallthrough
            case "headings":
                let headings=(b["headings"] as? [[String:Any]] ?? []).map { ReaderHeading(title:$0["title"] as? String ?? "",block:$0["block"] as? Int ?? 0,level:$0["level"] as? Int ?? 1) }
                if parent.viewKey == "text" { parent.bridge.headings=headings } else { parent.bridge.digestHeadings=headings }
            case "seek":
                if let index = b["index"] as? Int { parent.bridge.onSeek?(index, b["play"] as? Bool ?? false) }
            case "position":
                guard parent.isActive else{return}
                // emit(_:) already published the block and saved the settled location
                // with progress. Explicit navigation still arrives independently.
                if b["reportedByViewport"] as? Bool == true && parent.bridge.onViewport != nil { return }
                let block=b["block"] as? Int ?? 0
                if parent.bridge.block != block { parent.bridge.block=block }
                // Initial rendering is not a reading event and must not erase the resume location.
                if b["manual"] as? Bool == true || b["navigation"] as? Bool == true {
                    parent.bridge.hasPositionInteraction=true
                    PositionStore.saveReading(parent.paper.id,view:parent.viewKey,block:block,offset:b["offset"] as? Double)
                }
            case "ready":
                parent.bridge.didRender(parent.viewKey)
                if parent.viewKey == "text" { parent.bridge.isReady=true }
            case "selection":
                guard parent.isActive else { return }
                let selection=decode(b["selection"],as:ReaderSelection.self)
                parent.bridge.selection=selection
                if let selection {
                    parent.bridge.onAction?(ReaderContentAction(kind:"restoreSelectionChrome",
                        selection:selection,view:parent.viewKey))
                }
            case "accessibility":
                if let items=decode(b["paragraphs"],as:[ReaderAccessibilityParagraph].self) {
                    (message.webView as? ReaderWebView)?.updateParagraphs(items)
                }
            case "auditHighlight":
                if parent.viewKey == "text", let index = b["index"] as? Int, let epoch = b["epoch"] as? Double {
                    parent.bridge.onAuditHighlight?(index, epoch)
                }
            case "auditPosition":parent.bridge.auditPosition(b)
            case "follow":
                if parent.viewKey == "text" { parent.bridge.followDetached=b["detached"] as? Bool ?? false }
            case "restoreChrome":parent.bridge.onAction?(ReaderContentAction(kind:"restoreChrome"))
            case "action":
                // UI-EVENT-AUDIT BEGIN
                #if DEBUG
                if b["kind"] as? String == "saveTranslation" {
                    parent.bridge.auditUIEvent("translation-save:swift-message", values: [
                        "sourceView": parent.viewKey, "active": parent.isActive,
                        "callbackPresent": parent.bridge.onAction != nil])
                }
                #endif
                // UI-EVENT-AUDIT END
                let selection=decode(b["selection"],as:ReaderSelection.self)
                parent.bridge.onAction?(ReaderContentAction(kind:b["kind"] as? String ?? "",selection:selection,view:b["view"] as? String ?? parent.viewKey))
            case "mediaContext":
                if let selection=decode(b["selection"],as:ReaderSelection.self),let view=message.webView as? ReaderWebView {
                    view.showMediaMenu(selection:selection,point:CGPoint(x:b["x"] as? Double ?? 0,y:b["y"] as? Double ?? 0))
                }
            case "media":
                let media=ReaderMedia(kind:b["kind"] as? String ?? "",source:b["source"] as? String ?? "",title:b["title"] as? String ?? "")
                parent.bridge.onAction?(ReaderContentAction(kind:media.kind == "footnote" ? "footnote" : "openMedia",media:media))
            case "viewport":
                guard parent.isActive else{return}
                var event=ReaderViewport()
                event.view=parent.viewKey;event.block=b["block"] as? Int ?? 0;event.offset=b["offset"] as? Double ?? 0
                event.y=b["y"] as? Double ?? 0;event.direction=b["direction"] as? Int ?? 0
                event.progress=b["progress"] as? Double
                event.narrationVisible=b["narrationVisible"] as? Bool ?? false
                event.manual=b["manual"] as? Bool ?? false;event.settled=b["settled"] as? Bool ?? true;event.atTop=b["atTop"] as? Bool ?? true
                event.atBottom=b["atBottom"] as? Bool ?? false;event.selection=b["selection"] as? Bool ?? false
                event.panel=b["panel"] as? Bool ?? false;event.finding=b["finding"] as? Bool ?? false
                parent.bridge.emit(event)
            case "error":parent.bridge.error=b["text"] as? String
            case "link":
                guard let raw=b["url"] as? String else{return}
                if raw.lowercased().contains(".pdf") || raw.hasPrefix("#page=") {
                    let page=Int(raw.components(separatedBy:"#page=").last ?? "1") ?? 1;parent.openPDF(max(0,page-1))
                }else if let u=URL(string:raw),["https","http"].contains(u.scheme?.lowercased() ?? "") { UIApplication.shared.open(u) }
            default:break
            }
        }
        private func decode<T:Decodable>(_ value:Any?,as type:T.Type)->T? {
            guard let value,!(value is NSNull),let data=try? JSONSerialization.data(withJSONObject:value) else{return nil}
            return try? JSONDecoder().decode(T.self,from:data)
        }
        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            updateManualScrolling(true)
        }
        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate { updateManualScrolling(false); parent.bridge.auditScrollState(reason:"drag-end:" + parent.viewKey) }
        }
        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            updateManualScrolling(false)
            parent.bridge.auditScrollState(reason:"deceleration-end:" + parent.viewKey)
        }
        private func updateManualScrolling(_ scrolling: Bool) {
            guard parent.isActive else { return }
            let web = parent.viewKey == "digest" ? parent.bridge.digestWeb : parent.bridge.web
            parent.bridge.call("window.readerManualScrolling(scrolling)", ["scrolling": scrolling], web: web)
        }
        func scrollViewShouldScrollToTop(_ scrollView:UIScrollView)->Bool {
            parent.bridge.auditScrollState(reason:"to-top-request:" + parent.viewKey)
            guard parent.isActive else{return false}
            parent.bridge.detachFollow()
            parent.bridge.call("window.readerMarkManual()",web:parent.bridge.activeWeb)
            parent.bridge.onAction?(ReaderContentAction(kind:"restoreChrome"))
            return true
        }
        func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
            parent.bridge.auditScrollState(reason:"to-top-completed:" + parent.viewKey)
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            parent.bridge.terminatedView=parent.viewKey
        }
        func webView(_ webView:WKWebView,decidePolicyFor action:WKNavigationAction,decisionHandler:@escaping(WKNavigationActionPolicy)->Void){
            if action.navigationType == .linkActivated { decisionHandler(.cancel) } else { decisionHandler(.allow) }
        }
        func webView(_ webView:WKWebView,start urlSchemeTask:WKURLSchemeTask){
            do {
                guard let req=urlSchemeTask.request.url else {throw ReaderError.message("图片路径无效")}
                let asset=try ReaderAssetURL.resolve(req,paper:parent.paper)
                let url=asset.url,mime=asset.mime
                let data=try Data(contentsOf:url)
                urlSchemeTask.didReceive(URLResponse(url:req,mimeType:mime,expectedContentLength:data.count,textEncodingName:nil))
                urlSchemeTask.didReceive(data);urlSchemeTask.didFinish()
            }catch{urlSchemeTask.didFailWithError(error)}
        }
        func webView(_ webView:WKWebView,stop urlSchemeTask:WKURLSchemeTask){}
    }
}

