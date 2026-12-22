import Foundation

/// Candidate routes for one manual run. A feed is requested and parsed at
/// most once, including when its articles fall into different API batches.
struct JournalSupplement {
    typealias Route = JournalAbstractRoutes.Route
    typealias Candidate = ResearchCatalog.Candidate
    private var routes = [String:Route]()
    private var titles = [String:[String:String]]()
    private var feeds = [String:[String:String]]()

    init(_ work:[Candidate], journals:[String:[String]]) {
        for row in work {
            let ids = row.sources.flatMap { journals[$0] ?? [] }
            let doi = FeedsCore.doiOf(row.doi)
            guard let route = JournalAbstractRoutes.resolve(issns:ids,journal:row.journal) else {
                // A publisher prefix only changes lookup order. Never infer
                // feed membership or construct an RSS URL from a DOI.
                if !row.journal.isEmpty, let prefix = doi.split(separator:"/").first {
                    let preferAlex = ["10.1016","10.1080","10.1086","10.1037"].contains(String(prefix))
                    routes[row.id] = Route(row.journal,"",preferAlex ? .openAlex : .crossref)
                }
                continue
            }
            // The Springer feeds have a journal-specific DOI namespace.
            // Keep unrelated and legacy DOIs on the general metadata path.
            if route.preferred == .rss, let rss = route.rss,
               let number = URLComponents(string:rss)?.queryItems?.first(where:{$0.name=="facet-journal-id"})?.value,
               !doi.hasPrefix("10.1007/s"+number+"-") {continue}
            routes[row.id] = route
            for url in route.feeds { titles[url, default:[:]][doi] = row.title }
        }
    }

    func preferred(_ row:Candidate) -> JournalAbstractRoutes.Preferred? {routes[row.id]?.preferred}

    mutating func rss(_ row:Candidate, fetch:(String) throws -> Data?, invalid:() -> Void) throws -> String? {
        guard let route = routes[row.id] else {return nil}
        let doi = FeedsCore.doiOf(row.doi)
        for url in route.feeds {
            if feeds[url] == nil {
                feeds[url] = [:]
                guard let data = try fetch(url) else {continue}
                guard let articles = JournalRSS.articles(data) else {invalid(); continue}
                feeds[url] = JournalRSS.verifiedAbstracts(articles,titles:titles[url] ?? [:])
            }
            if let text = feeds[url]?[doi] {return text}
        }
        return nil
    }
}

extension JournalFetch {
    // Inline tags sometimes split a word. Retain signs, decimal points,
    // formulas, punctuation and case when comparing independently fetched text.
    static func sameAbstract(_ a:String, _ b:String) -> Bool {
        let text = a.filter { !$0.isWhitespace }
        return !text.isEmpty && text == b.filter { !$0.isWhitespace }
    }

    /// A repeated DOI filter is a union. This endpoint only enriches existing
    /// items, never establishes discovery coverage or creates new records.
    static func crossrefBatchURL(_ dois:[String]) -> String {
        let terms = dois.map { "doi:" + FeedsCore.enc($0) }.joined(separator:",")
        return "https://api.crossref.org/works?filter=" + terms +
            "&select=DOI,title,abstract,type,resource&rows=" + String(dois.count)
    }

    static func crossrefWorks(_ data:Data, requested:Set<String>) -> [String:PJ]? {
        guard data.count <= 8_000_000, let root = PJ.parse(data),
              root.get("status").equals("ok"), root.get("message-type").equals("work-list"),
              let items = root.get("message").get("items").array, items.count <= requested.count,
              root.get("message").get("total-results").pureInt == items.count else {return nil}
        var result = [String:PJ]()
        for item in items {
            let doi = FeedsCore.doiOf(item.get("DOI").string ?? "")
            guard requested.contains(doi), result[doi] == nil else { return nil }
            result[doi] = item
        }
        return result
    }
}
