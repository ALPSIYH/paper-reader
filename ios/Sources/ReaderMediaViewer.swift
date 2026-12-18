import SwiftUI
import WebKit

/// A full-screen content viewer. UIKit/WebKit retains system pinch and pan;
/// reader-level pinch dismissal never owns these gestures.
struct ReaderMediaViewer:View {
    let media:ReaderMedia
    let paper:PreparedPaper
    @Environment(\.dismiss) private var dismiss
    var body:some View {
        NavigationStack {
            ReaderZoomMedia(media:media,paper:paper)
                .toolbar { ToolbarItem(placement:.topBarLeading) {
                    Button(role:.close) { dismiss() }.accessibilityIdentifier("reader.media.close")
                } }
        }
    }
}

struct ReaderFootnoteView:View {
    let media:ReaderMedia
    @Environment(\.dismiss) private var dismiss
    var body:some View {
        NavigationStack {
            ScrollView {Text(media.source).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading).padding()}
                .navigationTitle(media.title).navigationBarTitleDisplayMode(.inline)
                .toolbar {ToolbarItem(placement:.topBarTrailing) {
                    Button(role:.close) {dismiss()}.accessibilityIdentifier("reader.footnote.close")
                }}
        }
    }
}

private struct ReaderZoomMedia:UIViewRepresentable {
    let media:ReaderMedia
    let paper:PreparedPaper
    func makeCoordinator()->Coordinator {Coordinator(paper:paper)}
    func makeUIView(context:Context)->WKWebView {
        let configuration=WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(context.coordinator,forURLScheme:"paper-asset")
        let view=WKWebView(frame:.zero,configuration:configuration)
        view.isOpaque=false;view.backgroundColor = .systemBackground
        view.scrollView.minimumZoomScale=1;view.scrollView.maximumZoomScale=8
        let content:String
        if media.kind=="image" {
            let source=media.source.replacingOccurrences(of:"&",with:"&amp;").replacingOccurrences(of:"\"",with:"&quot;")
            content="<img src=\"\(source)\" alt=\"\(media.title.replacingOccurrences(of:"\"",with:"&quot;"))\">"
        } else {content=media.source}
        view.loadHTMLString("""
        <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none';img-src paper-asset: data:;style-src 'unsafe-inline'">
        <style>:root{color-scheme:light dark}body{margin:0;color:CanvasText;background:Canvas;font:17px -apple-system}
        img{display:block;max-width:100%;height:auto;margin:auto}table{border-collapse:collapse;min-width:100%;margin:20px 0}
        td,th{padding:12px;border:1px solid GrayText;white-space:normal;min-width:100px}</style></head>
        <body>\(content)</body></html>
        """,baseURL:nil)
        return view
    }
    func updateUIView(_ view:WKWebView,context:Context) { }
    final class Coordinator:NSObject,WKURLSchemeHandler {
        let paper:PreparedPaper
        init(paper:PreparedPaper) {self.paper=paper}
        func webView(_ webView:WKWebView,start task:any WKURLSchemeTask) {
            do {
                guard let request=task.request.url else {throw ReaderError.message("图片路径无效")}
                let asset=try ReaderAssetURL.resolve(request,paper:paper)
                let data=try Data(contentsOf:asset.url)
                task.didReceive(URLResponse(url:request,mimeType:asset.mime,expectedContentLength:data.count,textEncodingName:nil))
                task.didReceive(data);task.didFinish()
            }catch{task.didFailWithError(error)}
        }
        func webView(_ webView:WKWebView,stop task:any WKURLSchemeTask) { }
    }
}

enum ReaderAssetURL {
    static func resolve(_ request:URL,paper:PreparedPaper)throws->(url:URL,mime:String) {
        guard let components=URLComponents(url:request,resolvingAgainstBaseURL:false),
              var path=components.queryItems?.first(where:{$0.name=="path"})?.value else {throw ReaderError.message("图片路径无效")}
        if let decoded=path.removingPercentEncoding {path=decoded}
        if path.hasPrefix("file://"),let url=URL(string:path) {path=url.path}
        if path.hasPrefix("/") {
            let marker="/papers/"+paper.id+"/"
            guard let range=path.range(of:marker) else {throw ReaderError.message("图片不在这篇文献内")}
            path=String(path[range.upperBound...])
        }
        let root=paper.directory.resolvingSymlinksInPath().standardizedFileURL
        let url=root.appendingPathComponent(path).resolvingSymlinksInPath().standardizedFileURL
        guard url.path.hasPrefix(root.path+"/") else {throw ReaderError.message("图片路径越界")}
        let types=["png":"image/png","jpg":"image/jpeg","jpeg":"image/jpeg","webp":"image/webp",
                   "gif":"image/gif","svg":"image/svg+xml","heic":"image/heic","avif":"image/avif"]
        guard let mime=types[url.pathExtension.lowercased()] else {throw ReaderError.message("不支持此图片格式")}
        return (url,mime)
    }
}
