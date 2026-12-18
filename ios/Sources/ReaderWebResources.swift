import SwiftUI
import WebKit

@MainActor enum ReaderWebResources {
    private static func colors(_ style: UIUserInterfaceStyle) -> String {
        let traits = UITraitCollection(userInterfaceStyle: style)
        func css(_ value: UIColor) -> String {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            value.resolvedColor(with: traits).getRed(&r, green: &g, blue: &b, alpha: &a)
            return "rgba(\(r * 255),\(g * 255),\(b * 255),\(a))"
        }
        return "--bg:\(css(.systemBackground));--fg:\(css(.label));--muted:\(css(.secondaryLabel));" +
            "--line:\(css(.separator));--accent:\(css(.systemBlue));--hl:\(css(.systemBlue.withAlphaComponent(0.16)));" +
            "--user-hl:\(css(.systemYellow.withAlphaComponent(0.38)));"
    }
    // The phone styles never change the parser's nodes, text ranges or narration colours.
    // A monolingual heading is full size even when the second language is merely hidden.
    private static let phoneTypesetting = """
    :root { --ink:#146556; --fg:#202923; --muted:#586760; --rule:#b7c8c0; --notice:#994800 }
    @media (prefers-color-scheme:dark) {
        :root { --ink:#80d6bd; --fg:#e4eae6; --muted:#a6b8ae; --rule:#40564d; --notice:#ffb674 }
    }
    @media (prefers-contrast:more) {
        :root { --fg:CanvasText; --ink:CanvasText; --muted:CanvasText; --rule:CanvasText; --notice:CanvasText }
    }
    #content { padding-inline:clamp(18px,5.6vw,26px) }
    #content :is(h1,h2,h3,h4) { text-align:start; text-wrap:balance; line-height:1.3; row-gap:.16em }
    #content :is(h1,h2,h3,h4) .s { text-align:start; letter-spacing:normal }
    #content :is(h1,h2,h3,h4) .reader-latin { color:var(--fg); font-size:1em; font-weight:650; letter-spacing:-.02em }
    #content :is(h1,h2,h3,h4) .reader-cjk { line-height:1.45; color:var(--ink) }
    #content h1 { margin:0 0 .55em }
    #content[data-display-language="all"] h1:has(.reader-latin) .reader-cjk { font-size:.84em }
    #content :is(h2,h3,h4) { margin:1.55em 0 .6em }
    #content[data-display-language="all"] :is(h2,h3,h4):has(.reader-cjk) .reader-latin {
        color:var(--muted); font-size:max(13px,.77em); font-weight:550; letter-spacing:normal
    }
    #content .reader-bibliography { text-align:start; line-height:1.5 }
    #content .journal { margin:0 0 .72em; font-size:max(12px,.71em); letter-spacing:.055em }
    #content .authors { margin:0; font-size:max(13px,.84em) }
    #content hr.reader-bibliography { border-color:var(--rule); margin:1.15em 0 1.35em }
    #content p.reader-latin { line-height:1.62 }
    #content p.reader-cjk { line-height:1.8 }
    #content :is(h2,h3,h4) + p { margin-top:.6em }
    #content[data-display-language="all"] > p.reader-latin:has(+ p.reader-cjk) { margin-bottom:.6em }
    #content[data-display-language="all"] > p.reader-latin + p.reader-cjk { margin-top:.6em }
    #content blockquote, #content .translation-card { border-inline-start:2px solid var(--ink); padding-inline-start:14px }
    #content th { background:color-mix(in srgb,var(--ink) 8%,var(--bg)) }
    #content th, #content td { border-color:var(--rule) }
    #content .reader-page { font-size:max(12px,.72em); font-variant-numeric:tabular-nums }
    #content .reader-regeneration, #content .translation-card button, #content a:not(.reader-page) { color:var(--ink) }
    #content .numeric-notice { color:var(--notice); font-weight:600 }
    """
    static func install(in configuration: WKWebViewConfiguration, phoneReader: Bool = false) throws {
        configuration.setURLSchemeHandler(ReaderFontScheme(), forURLScheme: "reader-font")
        let reading = try SharedReading.load()
        let shared: [String: Any] = ["DEFAULT_RULES": try JSONSerialization.jsonObject(with: JSONEncoder().encode(reading.DEFAULT_RULES)),
                                     "FAMILY_GROUP_CHARS": reading.FAMILY_GROUP_CHARS]
        let encoded = String(data: try JSONSerialization.data(withJSONObject: shared), encoding: .utf8)!
        let css = ":root{\(colors(.light))}@media(prefers-color-scheme:dark){:root{\(colors(.dark))}}" +
            ReadingTypography.fontFaceCSS + ReadingTypography.cssFamilies(serifCJK: UserDefaults.standard.string(forKey: "cjkFont") != "sans") +
            (phoneReader ? phoneTypesetting : "")
        let encodedCSS = String(data: try JSONEncoder().encode(css), encoding: .utf8)!
        let script = """
        window.readerShared = \(encoded);
        (()=>{const s=document.createElement('style');s.textContent=\(encodedCSS);document.head.append(s);})();
        """
        configuration.userContentController.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
    }
}

struct SpeechPreview: Decodable { var model: SpeechDocument; var index: Int }

/// The same DOM parser used by the visible reader; also works from library settings
/// while the visible reading view is gone. No request, synthesis or file write.
@MainActor final class SpeechScriptCompiler: NSObject, WKNavigationDelegate {
    private static let offlineShell = #"<html><head><meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src paper-asset: data:; font-src reader-font:; style-src 'unsafe-inline';"></head><body><p id='status'></p><article id='content'></article></body></html>"#
    private var web: WKWebView?
    private var continuation: CheckedContinuation<Void, Error>?
    func preview(url: URL, language: String, rules: ReadingRules, newLanguage: String,
                 newRules: ReadingRules, index: Int) async throws -> SpeechPreview {
        let md = try await ReaderMarkdownSource.load(url)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        try ReaderWebResources.install(in: configuration)
        for name in ["reader-core", "mobile"] {
            let file = Bundle.main.url(forResource: name, withExtension: "js", subdirectory: "Reader")!
            configuration.userContentController.addUserScript(WKUserScript(source: try String(contentsOf: file, encoding:.utf8),
                injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        }
        let view = WKWebView(frame: .zero, configuration: configuration)
        web = view; view.navigationDelegate = self
        try await withCheckedThrowingContinuation { next in
            continuation = next
            view.loadHTMLString(Self.offlineShell, baseURL: nil)
        }
        defer { view.navigationDelegate = nil; web = nil }
        var before = String(data: try JSONEncoder().encode(rules), encoding: .utf8)!
        var after = String(data: try JSONEncoder().encode(newRules), encoding: .utf8)!
        #if READER_APP
        before = MobileSections.shared.rules(before, file: url)
        after = MobileSections.shared.rules(after, file: url)
        #endif
        let result = try await view.callAsyncJavaScript("""
            window.readerRender(md,language,18.5,0,'all',JSON.parse(before));
            return JSON.stringify(window.readerPreview(newLanguage,JSON.parse(after),index));
            """, arguments: ["md":md,"language":language,"newLanguage":newLanguage,"before":before,"after":after,"index":index], in: nil, contentWorld: .page)
        guard let json = result as? String, let data = json.data(using: .utf8) else {
            throw ReaderError.message("无法读取朗读设置预览")
        }
        return try JSONDecoder().decode(SpeechPreview.self, from: data)
    }
    /// 整篇的朗读稿：与阅读页同一个解析器，不显示、不发请求
    func model(url: URL, language: String, rules: ReadingRules) async throws -> SpeechDocument {
        let md = try await ReaderMarkdownSource.load(url)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        try ReaderWebResources.install(in: configuration)
        for name in ["reader-core", "mobile"] {
            let file = Bundle.main.url(forResource: name, withExtension: "js", subdirectory: "Reader")!
            configuration.userContentController.addUserScript(WKUserScript(source: try String(contentsOf: file, encoding:.utf8),
                injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        }
        let view = WKWebView(frame: .zero, configuration: configuration)
        web = view; view.navigationDelegate = self
        try await withCheckedThrowingContinuation { next in
            continuation = next
            view.loadHTMLString(Self.offlineShell, baseURL: nil)
        }
        defer { view.navigationDelegate = nil; web = nil }
        var ruleText = String(data: try JSONEncoder().encode(rules), encoding: .utf8)!
        #if READER_APP
        await MobileSections.shared.prepare(url.deletingLastPathComponent().lastPathComponent, url: url, markdown: md)
        ruleText = MobileSections.shared.rules(ruleText, file: url)
        #endif
        let result = try await view.callAsyncJavaScript("return JSON.stringify(window.readerModel(md,language,JSON.parse(rules)));",
            arguments: ["md": md, "language": language, "rules": ruleText], in: nil, contentWorld: .page)
        guard let json = result as? String, let data = json.data(using: .utf8) else { throw ReaderError.message("无法整理这篇的朗读稿") }
        return try JSONDecoder().decode(SpeechDocument.self, from: data)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { continuation?.resume(); continuation = nil }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        continuation?.resume(throwing: error); continuation = nil
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        continuation?.resume(throwing: error); continuation = nil
    }
}
