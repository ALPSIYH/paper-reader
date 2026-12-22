import Foundation

/// Static publisher endpoints only. No shared cookies, credentials or embedded
/// resources. Springer uses an anonymous round-trip for the public XML feed.
final class AbstractPage: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let done = DispatchSemaphore(value:0)
    private var bytes = Data()
    private var status = 0
    private var outcome = FeedsCore.Outcome.failed("未取得公开摘要")
    private let limit = 4_000_000
    private var feed: URL?
    private var springer: URL?
    private var headOnly: Bool {springer != nil && feed == nil}

    private static func isSpringerArticle(_ url:URL) -> Bool {
        guard url.path.hasPrefix("/article/10.1007/") else {return false}
        let doi = String(url.path.dropFirst("/article/".count))
        return FeedsCore.publisherURL(doi) == url.absoluteString
    }
    private var redirects = 0

    static func allowsRedirect(from feed:URL, to next:URL, step:Int) -> Bool {
        let article = isSpringerArticle(feed)
        guard article || JournalAbstractRoutes.feedURLs.contains(feed.absoluteString),
              feed.host == "link.springer.com", next.scheme == "https",
              next.port == nil, next.user == nil, next.password == nil,
              next.fragment == nil, (0...2).contains(step) else { return false }
        if next.host == "idp.springer.com" {
            if step == 1 && next.path == "/transit" {return !article}
            guard step == 0, next.path == "/authorize",
                  let items = URLComponents(url:next,resolvingAgainstBaseURL:false)?.queryItems else {return false}
            return items.filter { $0.name == "redirect_uri" }.map(\.value) == [feed.absoluteString]
        }
        if article {return step == 1 && next == feed}
        guard step > 0, next.host == feed.host, next.path == feed.path,
              let original = URLComponents(url:feed,resolvingAgainstBaseURL:false)?.queryItems,
              let items = URLComponents(url:next,resolvingAgainstBaseURL:false)?.queryItems else {return false}
        return original.allSatisfy { expected in items.filter { $0.name == expected.name } == [expected] }
    }

    static func load(_ url:String) -> FeedsCore.Outcome {
        guard let target = URL(string:url), target.scheme=="https" else {return .failed("网址无效")}
        let reader = AbstractPage()
        let config = URLSessionConfiguration.ephemeral
        if JournalAbstractRoutes.feedURLs.contains(url) {reader.feed = target}
        // Ephemeral cookies live only for this one anonymous request.
        if reader.feed?.host == "link.springer.com" || isSpringerArticle(target) {
            reader.springer = target
        } else {
            config.httpCookieStorage = nil
            config.httpShouldSetCookies = false
        }
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 10
        let session = URLSession(configuration:config,delegate:reader,delegateQueue:nil)
        defer {session.invalidateAndCancel()}
        var req = URLRequest(url:target,timeoutInterval:8)
        req.setValue(reader.feed == nil ? "text/html, application/xhtml+xml" :
            "application/rss+xml, application/atom+xml, application/xml, text/xml, application/rdf+xml",forHTTPHeaderField:"Accept")
        req.setValue("PaperReader/1.4 (abstract metadata)",forHTTPHeaderField:"User-Agent")
        session.dataTask(with:req).resume()
        guard reader.done.wait(timeout:.now()+12) == .success else {return .failed("连接超时")}
        return reader.outcome
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let feed = springer, let next = request.url, request.httpMethod == "GET",
              Self.allowsRedirect(from:feed,to:next,step:redirects) else {completionHandler(nil); return}
        redirects += 1
        completionHandler(request)
    }
    func urlSession(_ session:URLSession,dataTask:URLSessionDataTask,didReceive response:URLResponse,
                    completionHandler:@escaping (URLSession.ResponseDisposition)->Void) {
        status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if (status == 429 || status == 503), let http = response as? HTTPURLResponse {
            JournalRequestGate.forHost(dataTask.originalRequest?.url?.host).backOff(http.value(forHTTPHeaderField:"Retry-After"))
        }
        if status != 200 {outcome = .ok(status,Data())}
        let types = feed == nil ? ["text/html","application/xhtml+xml"] :
            ["application/rss+xml","application/atom+xml","application/xml","text/xml","application/rdf+xml"]
        let valid = types.contains(response.mimeType ?? "") && (springer == nil || response.url?.host == springer?.host)
        completionHandler(status == 200 && valid && response.expectedContentLength <= limit ? .allow : .cancel)
    }
    func urlSession(_ session:URLSession,dataTask:URLSessionDataTask,didReceive data:Data) {
        guard bytes.count + data.count <= limit else { dataTask.cancel(); return }
        let start = max(0,bytes.count - 7)
        bytes.append(data)
        // Only inspect metadata for Springer article pages. Do not retain the body.
        if headOnly, let end = bytes.range(of:Data("</head>".utf8),in:start..<bytes.count)?.upperBound {
            outcome = .ok(200,Data(bytes.prefix(end)))
            dataTask.cancel()
        }
    }
    func urlSession(_ session:URLSession,task:URLSessionTask,didCompleteWithError error:Error?) {
        if error == nil && status == 200 && !headOnly { outcome = .ok(200,bytes) }
        done.signal()
    }
}
