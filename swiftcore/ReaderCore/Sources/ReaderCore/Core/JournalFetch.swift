import Foundation

extension FeedsCore {
    func journalClient() -> JournalFetch {
        let test = fake
        return JournalFetch(request: { url in
            if test { return self.http(url) }
            let host = URL(string:url)?.host
            if host == "api.crossref.org" { return JournalRequestGate.shared.send { self.http(url) } }
            return JournalRequestGate.forHost(host).send {
                if host == "api.openalex.org" { return self.http(url) }
                return AbstractPage.load(url)
            }
        })
    }
}

// Crossref 公共查询池限制并发为 1。按请求开始时间限速，切换期刊也共用同一时钟。
final class JournalRequestGate: @unchecked Sendable {
    static let shared = JournalRequestGate()
    private static let other = JournalRequestGate()
    private static let providers: [String:JournalRequestGate] = {
        let domains = Set(JournalAbstractRoutes.feedURLs.compactMap {URL(string:$0)?.host})
            .union(["api.openalex.org","www.sciencedirect.com","www.tandfonline.com",
                    "www.journals.uchicago.edu","journals.sagepub.com"])
        return Dictionary(uniqueKeysWithValues:domains.map {($0,JournalRequestGate())})
    }()
    static func forHost(_ host:String?) -> JournalRequestGate {
        if host == "api.crossref.org" {return shared}
        return providers[host ?? ""] ?? other
    }
    private let lock = NSLock()
    private var next = 0.0
    // URLSession completion handlers cannot acquire the serial request lock.
    private let retryLock = NSLock()
    private var blockedUntil = 0.0
    func backOff(_ header: String?) {
        guard let header else { return }
        let seconds: TimeInterval
        if let n = TimeInterval(header), n.isFinite, n >= 0 { seconds = n }
        else {
            let date = DateFormatter()
            date.locale = Locale(identifier:"en_US_POSIX")
            date.timeZone = TimeZone(secondsFromGMT:0)
            date.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            guard let absolute = date.date(from:header) else { return }
            seconds = absolute.timeIntervalSinceNow
        }
        retryLock.lock(); defer { retryLock.unlock() }
        blockedUntil = max(blockedUntil,ProcessInfo.processInfo.systemUptime+seconds)
    }
    func send(_ request: () -> FeedsCore.Outcome) -> FeedsCore.Outcome {
        lock.lock()
        defer { lock.unlock() }
        retryLock.lock(); let deadline = blockedUntil; retryLock.unlock()
        let remaining = max(next,deadline) - ProcessInfo.processInfo.systemUptime
        // Leave a resumable gap instead of suspending the app worker indefinitely.
        if remaining > 5 { return .ok(429,Data()) }
        if remaining > 0 { Thread.sleep(forTimeInterval: remaining) }
        next = ProcessInfo.processInfo.systemUptime + 1.05
        return request()
    }
}

struct JournalFetch {
    typealias Item = FeedsCore.Item
    let request: (String) -> FeedsCore.Outcome
    var delay: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    var pageSize = 100
    static let axes = [("pub", "出版"), ("online-pub", "在线出版"), ("created", "登记")]
    var check: () throws -> Void = {}
    var replay: (String) throws -> (InboxRefreshProbe,[Item])? = { _ in nil }
    var record: (InboxRefreshProbe, [Item]) throws -> Void = { _,_ in }
    var fault: (InboxRefreshProbe) -> Void = { _ in }

    func items(issns: [String], from: String, through: String) throws -> [Item] {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "yyyy-MM-dd"
        func valid(_ s: String) -> Bool {
            guard let date = format.date(from: s) else { return false }
            return format.string(from: date) == s
        }
        guard valid(from), valid(through), from <= through else { throw ApiError(400, "期刊更新日期有误") }
        let ids = Set(issns.map { DocsPy.strip($0).uppercased() })
        guard !ids.isEmpty, ids.allSatisfy({ $0.range(of: #"^[0-9]{4}-[0-9]{3}[0-9X]$"#, options: .regularExpression) != nil })
        else { throw ApiError(400, "请检查期刊的 ISSN") }

        var result = [Item](), index = [String: Int]()
        for id in ids.sorted() {
            for (field, label) in Self.axes {
                let filter = "from-\(field)-date:\(from),until-\(field)-date:\(through),type:journal-article"
                let url = "https://api.crossref.org/journals/\(id)/works?filter=\(filter)&rows=\(pageSize)"
                    + "&select=DOI,title,author,container-title,issued,abstract,URL,type&cursor="
                let context = "Crossref \(id)（\(label)）"
                try check()
                var probe = InboxRefreshProbe(issn:id,axis:field)
                let batch: [Item]
                do {
                    if let (receipt, cached) = try replay(probe.id) {
                        probe = receipt
                        batch = cached
                    } else {
                        do {
                            batch = try pages(url, context, &probe)
                        } catch let error as ApiError where error.status == 429 || error.status == 503 {
                            // A partial cursor is never resumed or spliced into a second traversal.
                            try check()
                            delay(error.status == 429 ? 5 : 2)
                            probe = InboxRefreshProbe(issn:id,axis:field)
                            batch = try pages(url, context, &probe)
                        }
                        probe.status = "complete"
                    }
                    try record(probe, batch)
                } catch {
                    probe.status = (error as? ApiError)?.status == 499 ? "pending" : "failed"
                    fault(probe)
                    throw error
                }
                for item in batch {
                    let key = FeedsCore.itemID(item)
                    if let i = index[key] {
                        if result[i].abstract.isEmpty { result[i].abstract = item.abstract }
                        if result[i].authors.isEmpty { result[i].authors = item.authors }
                        if result[i].journal.isEmpty { result[i].journal = item.journal }
                        if result[i].published.isEmpty && !item.published.isEmpty {
                            result[i].published = item.published
                            result[i].year = item.year
                        }
                    } else {
                        index[key] = result.count
                        result.append(item)
                    }
                }
            }
        }
        return result
    }

    private func message(_ url: String, _ context: String) throws -> PJ {
        switch request(url) {
        case .failed(let reason): throw ApiError(503, "\(context) 连接失败，\(reason)")
        case .ok(429, _): throw ApiError(429, "\(context) 请求受限，请稍后再试")
        case .ok(403, _): throw ApiError(403, "\(context) 暂时拒绝访问")
        case .ok(let code, let data):
            guard code == 200 else {
                throw ApiError(code == 408 || code >= 500 ? 503 : 502, "\(context) 返回 \(code)")
            }
            guard let root = PJ.parse(data), root.get("status").equals("ok"),
                  !root.has("message-type") || root.get("message-type").equals("work-list")
            else { throw ApiError(502, "\(context) 未返回有效列表") }
            return root.get("message")
        }
    }

    private func pages(_ url: String, _ context: String, _ probe: inout InboxRefreshProbe) throws -> [Item] {
        let incomplete = ApiError(502, "\(context) 结果不完整，请重新更新")
        var cursor = "*", seen = Set<String>(), total: Int?
        var items = [Item]()
        while true {
            try check()
            let page = try message(url + (cursor == "*" ? "*" : FeedsCore.enc(cursor)), context)
            probe.pages += 1
            if probe.total == nil { probe.total = page.get("total-results").pureInt }
            probe.received += page.get("items").array?.count ?? 0
            guard let expected = page.get("total-results").pureInt, expected >= 0,
                  total == nil || total == expected, let records = page.get("items").array,
                  records.count == min(pageSize, expected - seen.count)
            else { throw incomplete }
            total = expected
            // 按原始返回数验收。封面和空标题仍占分页位置，重复页不能填补缺口。
            for record in records {
                let doi = FeedsCore.doiOf(record.get("DOI").string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let entries = PJ.obj([("items", .arr([record]))])
                let parsed = FeedsCore.parseCrossref(.obj([("message", entries)])).first
                let key: String
                if !doi.isEmpty { key = doi }
                else if let it = parsed, !it.journal.isEmpty, !it.authors.isEmpty,
                        let url = URL(string: it.url), url.host != nil,
                        ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                    key = FeedsCore.dump([it.journal, it.title, it.authors, it.url, String(it.year)])
                } else { throw incomplete }
                guard seen.insert(key).inserted else { throw incomplete }
                guard var item = parsed, !record.has("type") || record.get("type").equals("journal-article") else { continue }
                item.doi = doi
                item.title = Self.plain(item.title)
                guard Self.article(item.title) else { continue }
                if !doi.isEmpty { item.url = "https://doi.org/" + doi }
                // 只有年月时不虚构「1 日」。不要把本地截短的摘要显示成完整摘要。
                if record.get("issued").get("date-parts").array?.first?.array?.count != 3 { item.published = "" }
                item.abstract = Self.cleanedAbstract(record.get("abstract").string ?? "",minimumLength:1) ?? ""
                items.append(item)
            }
            if seen.count == expected { return items }
            guard let next = page.get("next-cursor").string, !next.isEmpty, next != "*" else { throw incomplete }
            cursor = next
        }
    }

    static func plain(_ s: String) -> String {
        guard !s.isEmpty else { return "" }
        // 先去掉标签再读 XML 实体，保留统计比较符号以及行内标记旁的标点。
        var text = s.replacingOccurrences(of: #"(?i)</?(?:jats:)?(?:p|title|sec|br)\b[^<>]*>"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"</?[A-Za-z][\w.:-]*(?:\s+[^<>]*)?/?>"#, with: "", options: .regularExpression)
        if text.contains("&") {
            text = text.replacing(#/&#(x[0-9a-fA-F]{1,6}|[0-9]{1,7});/#) { match in
                let raw = match.1
                let n = raw.hasPrefix("x") ? UInt32(raw.dropFirst(), radix: 16) : UInt32(raw)
                guard let n, let scalar = Unicode.Scalar(n), !CharacterSet.controlCharacters.contains(scalar) else { return String(match.0) }
                return String(scalar)
            }
            for (entity, value) in [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'"), ("&amp;", "&")] {
                text = text.replacingOccurrences(of: entity, with: value)
            }
        }
        return DocsPy.strip(text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression))
    }

    static func article(_ title: String) -> Bool {
        guard title.rangeOfCharacter(from: .letters) != nil, !title.contains("�") else { return false }
        let nonArticle = #"(?i)^(?:(?:front |back |inside |outside )?cover(?: image| page)?$|.*\b(?:front|back) matter$|(?:index$|author index$|subject index$|frontmatter|backmatter|front matter|back matter|table of contents|masthead|issue information|editorial board|call for papers|instructions for authors|publication notice|erratum|corrigendum|correction to|retraction)\b)"#
        return title.range(of: nonArticle, options: .regularExpression) == nil
    }
}
