import Foundation

extension ResearchCatalog {
    public static func abstractPreference(kind:String, value:String) -> String? {
        guard kind == "journal" else {return nil}
        let ids = FeedsCore.journalIDs(value)
        guard let route = JournalAbstractRoutes.resolve(issns:ids,journal:ids.isEmpty ? value : "") else {return nil}
        switch route.preferred {
        case .crossref: return "摘要优先用 Crossref"
        case .openAlex: return "摘要优先用 OpenAlex"
        case .rss: return "摘要优先用期刊 RSS"
        }
    }
}

/// Public journal metadata. No subscription IDs or user-specific preferences.
/// The preferred source applies only to missing text. A complete abstract
/// obtained during discovery never triggers an additional request.
enum JournalAbstractRoutes {
    enum Preferred { case crossref, openAlex, rss }
    struct Route: Hashable {
        let journal: String
        let codes: [String]
        let preferred: Preferred
        let feeds: [String]
        var rss: String? {feeds.first}

        init(_ journal: String, _ ids: String, _ preferred: Preferred, _ urls: String...) {
            self.journal = journal
            self.codes = FeedsCore.journalIDs(ids)
            self.preferred = preferred
            self.feeds = urls
        }
    }

    // Verified publisher feeds for optional enrichment. No subscriptions
    // are created from this directory. Other journals use DOI metadata.
    static let catalog = [
        Route("Africa", "0001-9720,1750-0184", .crossref, "https://www.cambridge.org/core/rss/product/id/E25CAC1112BFD1A7778A0C279A4B8520"),
        Route("African Affairs", "0001-9909,1468-2621", .crossref, "https://academic.oup.com/rss/site_5422/advanceAccess_3283.xml",
              "https://academic.oup.com/rss/site_5422/3283.xml"),
        Route("American Journal of Political Science", "0092-5853,1540-5907", .crossref, "https://onlinelibrary.wiley.com/feed/15405907/most-recent"),
        Route("American Political Science Review", "0003-0554,1537-5943", .crossref, "https://www.cambridge.org/core/rss/product/id/833A7242AC7B607BA7F6168DA072DB3B"),
        Route("China Quarterly", "0009-4439,0305-7410,1468-2648", .crossref, "https://www.cambridge.org/core/rss/product/id/37A7B629381F092FD873F9979093ABFC"),
        Route("Chinese Political Science Review", "2365-4244,2365-4252", .rss, "https://link.springer.com/search.rss?facet-journal-id=41111&sortOrder=newestFirst"),
        Route("Econometrica", "0012-9682,1468-0262", .crossref, "https://onlinelibrary.wiley.com/feed/14680262/most-recent"),
        Route("European Journal of Social Psychology", "0046-2772,1099-0992", .crossref, "https://onlinelibrary.wiley.com/feed/10990992/most-recent"),
        Route("European Policy Analysis", "2380-6567", .crossref, "https://onlinelibrary.wiley.com/feed/23806567/most-recent"),
        Route("Governance", "0952-1895,1468-0491", .crossref, "https://onlinelibrary.wiley.com/feed/14680491/most-recent"),
        Route("International Affairs", "0020-5850,1468-2346", .crossref, "https://academic.oup.com/rss/site_5569/3425.xml"),
        Route("International Journal of Middle East Studies", "0020-7438,1471-6380", .crossref, "https://www.cambridge.org/core/rss/product/id/2FC045068741056222E77F0ACDD76662"),
        Route("International Organization", "0020-8183,1531-5088", .crossref, "https://www.cambridge.org/core/rss/product/id/146C8B1E6606CE283EBC5B10B255F4C0"),
        Route("International Studies Quarterly", "0020-8833,1468-2478", .crossref, "https://academic.oup.com/rss/site_5394/3255.xml"),
        Route("JCMS: Journal of Common Market Studies", "0021-9886,1468-5965", .crossref, "https://onlinelibrary.wiley.com/feed/14685965/most-recent"),
        Route("Journal of Modern African Studies", "0022-278X,1469-7777", .crossref, "https://www.cambridge.org/core/rss/product/id/F354A04F54C97CAAAF842CDEB34C7AD6"),
        Route("Journal of Peace Research", "0022-3433,1460-3578", .crossref, "https://academic.oup.com/rss/site_6743/advanceAccess_4225.xml",
              "https://academic.oup.com/rss/site_6743/4225.xml"),
        Route("Journal of Personality and Social Psychology", "0022-3514,1939-1315", .openAlex, "https://psycnet.apa.org/journals/psp.rss"),
        Route("Journal of Public Administration Research and Theory", "1053-1858,1477-9803", .crossref, "https://academic.oup.com/rss/site_5479/advanceAccess_3340.xml",
              "https://academic.oup.com/rss/site_5479/3340.xml",
              "https://academic.oup.com/rss/site_5479/OpenAccess.xml"),
        Route("Policy & Internet", "1944-2866", .crossref, "https://onlinelibrary.wiley.com/feed/19442866/most-recent"),
        Route("Policy Sciences", "0032-2687,1573-0891", .rss, "https://link.springer.com/search.rss?facet-journal-id=11077&sortOrder=newestFirst"),
        Route("Policy Studies Journal", "0190-292X,1541-0072", .crossref, "https://onlinelibrary.wiley.com/feed/15410072/most-recent"),
        Route("Political Behavior", "0190-9320,1573-6687", .rss, "https://link.springer.com/search.rss?facet-journal-id=11109&sortOrder=newestFirst"),
        Route("Political Psychology", "0162-895X,1467-9221", .crossref, "https://onlinelibrary.wiley.com/feed/14679221/most-recent"),
        Route("Public Administration", "0033-3298,1467-9299", .crossref, "https://onlinelibrary.wiley.com/feed/14679299/most-recent"),
        Route("Public Administration Review", "0033-3352,1540-6210", .crossref, "https://onlinelibrary.wiley.com/feed/15406210/most-recent"),
        Route("Public Opinion Quarterly", "0033-362X,1537-5331", .crossref, "https://academic.oup.com/rss/site_5502/advanceAccess_3363.xml",
              "https://academic.oup.com/rss/site_5502/3363.xml"),
        Route("Regulation & Governance", "1748-5983,1748-5991", .crossref, "https://onlinelibrary.wiley.com/feed/17485991/most-recent"),
        Route("Review of Policy Research", "1541-132X,1541-1338", .crossref, "https://onlinelibrary.wiley.com/feed/15411338/most-recent"),
        Route("Social and Personality Psychology Compass", "1751-9004", .crossref, "https://compass.onlinelibrary.wiley.com/feed/17519004/most-recent"),
        Route("World Economy", "0378-5920,1467-9701", .crossref, "https://onlinelibrary.wiley.com/feed/14679701/most-recent"),
    ]

    static let feedURLs = Set(catalog.flatMap(\.feeds))
    private static let byISSN = Dictionary(uniqueKeysWithValues:catalog.flatMap { route in route.codes.map { ($0,route) } })
    private static let byName = Dictionary(uniqueKeysWithValues:catalog.map { (key($0.journal),$0) })

    private static func key(_ raw:String) -> String {
        let name = JournalFetch.plain(raw).lowercased().replacingOccurrences(of:"&",with:" and ")
        let base = name.hasPrefix("the ") ? String(name.dropFirst(4)) : name
        return base.components(separatedBy:CharacterSet.alphanumerics.inverted).joined()
    }

    static func resolve(issns: [String], journal: String) -> Route? {
        let name = byName[key(journal)]
        guard !issns.isEmpty else { return name }
        guard let route = byISSN[issns[0]], issns.allSatisfy({byISSN[$0] == route}),
              name == nil || name == route else {return nil}
        return route
    }
}
