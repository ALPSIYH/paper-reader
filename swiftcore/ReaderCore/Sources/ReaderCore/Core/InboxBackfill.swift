import Foundation
import ReaderSync

extension FeedsCore {
    private typealias Candidate = ResearchCatalog.Candidate

    /// The phone's projection can contain older papers never downloaded into
    /// this device's cache. Include newly discovered papers from this run too.
    private func missingCandidates(_ supplied:[Candidate]?, run:String, recheck:Bool) throws -> [Candidate] {
        var result = [Candidate]()
        if let supplied {
            result = supplied.filter { $0.abstract.isEmpty }
            let known = Set(supplied.map(\.id))
            let rows = try db.all("""
                SELECT * FROM feed_items WHERE coalesce(abstract,'')='' AND id IN
                  (SELECT item FROM inbox_refresh_hits WHERE run=?)
                """,[run])
            result += rows.filter { !known.contains($0.str("id") ?? "") }.map { Candidate(row:$0) }
        } else {
            for row in try db.all("""
                SELECT i.*, f.extra AS archive_flag FROM feed_items i LEFT JOIN inbox_flags f ON i.id=f.item
                WHERE coalesce(i.abstract,'')='' AND (? = 1 OR coalesce(f.extra,'')<>'unavailable')
                """,[recheck ? 1 : 0]) {
                var c = Candidate(row:row)
                c.inbox = try projection(row)
                if row.str("archive_flag") == "unavailable", c.extra != "unavailable" {continue}
                result.append(c)
            }
        }
        return result
    }

    /// Successful metadata is syncable. Failed attempts, limits and journal
    /// coverage are device-local. Never treat a missing result as proof of absence.
    func backfillMissing(_ report: inout InboxRefreshReport, supplied:[ResearchCatalog.Candidate]?,
                         scope:[String:Int64], journals:[String:[String]], includeArchived:Bool, client:JournalFetch,
                         progress:(String)->Void, check:() throws -> Void) throws {
        let standalone = report.abstractOnly == true
        guard standalone || !scope.isEmpty else { return }
        let mobile = supplied != nil
        let now = SyncTime.now()
        let attempts = try abstractAttempts()
        let recheck = standalone && includeArchived
        let rows = try missingCandidates(supplied,run:report.id,recheck:recheck)
        var ids = Set<String>()
        func priority(_ row:Candidate) -> Int {
            switch row.value["state"]?.string {
            case "waiting": return 0
            case "new","wanted","later": return 1
            default: return 2
            }
        }
        let eligible = rows.filter { row in
            let doi = Self.doiOf(row.doi)
            if row.extra == "unavailable" {
                // Historical availability was a snapshot. Revisit it only on
                // explicit archive checks where two sources can corroborate it.
                let codes = row.sources.flatMap { journals[$0] ?? [] }
                guard recheck, JournalAbstractRoutes.resolve(issns:codes,journal:row.journal)?.rss != nil else {return false}
            }
            return !row.conflict &&
                (includeArchived && row.sources.isEmpty || row.sources.contains { scope[$0] != nil }) &&
                Self.validAbstractDOI(doi) && Self.itemID(Item(doi:doi)) == row.id &&
                JournalFetch.article(row.title) && ids.insert(row.id).inserted
        }.sorted { a,b in
            let t = attempts[a.id] ?? 0, u = attempts[b.id] ?? 0
            if (priority(a)==0) != (priority(b)==0) { return priority(a)==0 }
            if (t == 0) != (u == 0) { return t == 0 }
            if priority(a) != priority(b) { return priority(a) < priority(b) }
            if t != u { return t < u }
            return a.seen == b.seen ? a.id < b.id : a.seen > b.seen
        }
        // A normal refresh is bounded. "Only abstracts" can cover a large
        // backlog in one pass. Rotating the fallback separately avoids always
        // spending the individual lookup budget on the same six articles.
        let selected = Array(eligible.filter { c in
            guard let last = attempts[c.id], last <= now else { return true }
            return now-last >= (standalone ? 5*60_000 : priority(c)==0 ? 3_600_000 : 86_400_000)
        }.prefix(standalone ? 600 : 48))
        report.abstractEligible = eligible.count
        report.waitingChecked = 0
        report.waitingFilled = 0
        guard !selected.isEmpty else { return }
        let prior = try db.all("SELECT key,value FROM meta WHERE key GLOB 'feeds:detail:*'")
        var details = [String:Int64]()
        for p in prior {
            if let k = p.str("key") { details[String(k.dropFirst("feeds:detail:".count))] = Int64(p.str("value") ?? "") }
        }
        var supplement = JournalSupplement(selected,journals:journals)
        let work = selected.sorted { a,b in
            if (priority(a)==0) != (priority(b)==0) {return priority(a)==0}
            let t = details[a.id] ?? 0, u = details[b.id] ?? 0
            if t != u {return t < u}
            if priority(a) != priority(b) {return priority(a) < priority(b)}
            // Group historical deposits to avoid splitting two Crossref
            // lookups across every batch of interleaved journal titles.
            let deposit = supplement.preferred(a) == .crossref
            if standalone, deposit != (supplement.preferred(b) == .crossref) {return deposit}
            return false
        }
        var deepBudget = standalone ? 12 : 6
        var disabled = Set<String>()
        var answered = Set<String>()
        var issues = Set<String>()
        func fetch(_ url:String, provider:String) throws -> Data? {
            try check()
            guard let host = URL(string:url)?.host, !disabled.contains(host) else { return nil }
            let result = client.request(url)
            try check()
            switch result {
            case .ok(200,let data):
                answered.insert(url)
                return data
            case .ok(404,_) where provider != "OpenAlex", .ok(410,_) where provider != "OpenAlex":
                answered.insert(url)
                return nil
            default:
                disabled.insert(host)
                issues.insert(provider)
                report.waitingIssue = issues.sorted().joined(separator:"、") + " 暂时无法提供部分结果，可稍后再查"
                return nil
            }
        }
        var abstractPages = [String:String]()
        func crossref(_ row:Candidate) throws -> String? {
            let doi = Self.doiOf(row.doi)
            guard let data = try fetch("https://api.crossref.org/works/"+Self.enc(doi),provider:"Crossref") else { return nil }
            if let url = JournalFetch.scienceDirectAbstractPage(data,doi:doi) { abstractPages[doi] = url }
            return JournalFetch.verifiedAbstract(data,doi:doi,title:row.title)
        }
        var batchWorks = Set<String>()
        var offset = 0
        while offset < work.count {
            try check()
            var batch = [Candidate](), size = 0
            while offset < work.count && batch.count < 24 {
                let row = work[offset], cost = Self.enc(Self.doiOf(row.doi)).utf8.count + 3
                if size + cost > 1700 && !batch.isEmpty { break }
                if let local = try db.one("SELECT doi,abstract,title FROM feed_items WHERE id=?",[row.id]) {
                    guard (local.str("abstract") ?? "").isEmpty,
                          Self.doiOf(local.str("doi") ?? "") == Self.doiOf(row.doi), local.str("title")==row.title else {
                        offset += 1
                        continue
                    }
                } else if !mobile { offset += 1; continue }
                batch.append(row); size += cost; offset += 1
            }
            guard !batch.isEmpty else { continue }
            progress("补查摘要 · \(offset) / \(work.count)")
            var answers = [String:(String,String)](), detailed = Set<String>()
            let sorted = batch.sorted { a,b in
                let t = details[a.id] ?? 0, u = details[b.id] ?? 0
                if t != u { return t < u }
                if priority(a) != priority(b) {return priority(a)<priority(b)}
                return a.seen == b.seen ? a.id < b.id : a.seen > b.seen
            }
            // Keep the existing Crossref-first path for explicit holds.
            for row in sorted where row.extra != "unavailable" && priority(row)==0 && deepBudget>0 && !disabled.contains("api.crossref.org") {
                deepBudget -= 1
                detailed.insert(row.id)
                if let text = try crossref(row) { answers[row.id] = (text,"Crossref") }
            }
            func fromFeed(_ row:Candidate) throws -> String? {
                try supplement.rss(row,fetch:{ try fetch($0,provider:"期刊 RSS") },invalid:{
                    report.waitingIssue = "部分期刊 RSS 无法解析，已保留其他来源的结果"
                })
            }
            func tryRSS(first:Bool) throws {
                for row in batch where row.extra != "unavailable" && answers[row.id] == nil && (supplement.preferred(row) == .rss) == first {
                    try check()
                    if let text = try fromFeed(row) {
                        answers[row.id] = (text,"期刊 RSS")
                    }
                }
            }
            func tryCrossref(first:Bool) throws {
                // New discoveries have already passed through Crossref this run.
                // A separate metadata lookup is useful for historical articles.
                guard standalone, !disabled.contains("api.crossref.org") else {return}
                let rows = batch.filter { row in
                    guard answers[row.id] == nil, !detailed.contains(row.id),
                          let preferred = supplement.preferred(row) else {return false}
                    return (preferred == .crossref) == first
                }
                guard !rows.isEmpty else {return}
                let dois = rows.map { Self.doiOf($0.doi) }
                guard let data = try fetch(JournalFetch.crossrefBatchURL(dois),provider:"Crossref") else {return}
                guard let works = JournalFetch.crossrefWorks(data,requested:Set(dois)) else {
                    report.waitingIssue = "Crossref 批量结果不完整，已保留其他来源的结果"
                    return
                }
                for row in rows {
                    let doi = Self.doiOf(row.doi)
                    guard let work = works[doi] else {continue}
                    batchWorks.insert(row.id)
                    if let text = JournalFetch.verifiedAbstract(work,doi:doi,title:row.title) {
                        if row.extra == "unavailable" {
                            guard let original = try fromFeed(row),
                                  JournalFetch.sameAbstract(text,original) else { continue }
                            answers[row.id] = (text,InboxEvent.confirmedProvider)
                        } else {
                            answers[row.id] = (text,"Crossref")
                        }
                    } else if let page = JournalFetch.scienceDirectAbstractPage(work,doi:doi) {
                        abstractPages[doi] = page
                    }
                }
            }
            try tryRSS(first:true)
            try tryCrossref(first:true)
            let missing = batch.filter { answers[$0.id]==nil && $0.extra != "unavailable" }
            var alexOK = false
            if !missing.isEmpty {
                let titles = Dictionary(uniqueKeysWithValues:missing.map { (Self.doiOf($0.doi),$0.title) })
                let filter = missing.map { Self.enc(Self.doiOf($0.doi)) }.joined(separator:"%7C")
                let url = "https://api.openalex.org/works?filter=doi:" + filter +
                    "&select=doi,title,type,is_retracted,abstract_inverted_index&per_page=100"
                if let data = try fetch(url,provider:"OpenAlex") {
                    if data.count <= 8_000_000, let object = try? JSONSerialization.jsonObject(with:data) as? [String:Any],
                       let results = object["results"] as? [[String:Any]],
                       (object["meta"] as? [String:Any])?["count"] as? Int ?? results.count == results.count {
                        alexOK = true
                        let valid = JournalFetch.verifiedOpenAlexAbstracts(data,titles:titles)
                        for row in missing {
                            if let text = valid[Self.doiOf(row.doi)] { answers[row.id] = (text,"OpenAlex") }
                        }
                    } else {
                        disabled.insert("api.openalex.org")
                        report.waitingIssue = "OpenAlex 返回内容不完整，可稍后再查"
                    }
                }
            }
            try tryRSS(first:false)
            try tryCrossref(first:false)
            // Save the batch before longer individual requests. Cancelling or
            // losing the network cannot discard a verified batch or advance a journal.
            for row in batch where answers[row.id] != nil {
                try check()
                try commitAbstract(row,answer:answers[row.id],detailed:detailed.contains(row.id),mobile:mobile,scope:scope,report:&report)
            }
            for row in sorted where answers[row.id]==nil {
                if row.extra == "unavailable" {
                    if batchWorks.contains(row.id) {
                        try check()
                        try commitAbstract(row,answer:nil,detailed:false,mobile:mobile,scope:scope,report:&report)
                    }
                    continue
                }
                let held = detailed.contains(row.id)
                let checkedBatch = batchWorks.contains(row.id)
                let hasCrossref = !checkedBatch && !disabled.contains("api.crossref.org")
                let doi = Self.doiOf(row.doi)
                var publisher = Self.publisherURL(doi) ?? abstractPages[doi]
                let canVisit = publisher.flatMap { URL(string:$0)?.host }.map { !disabled.contains($0) } ?? false
                if !held && (deepBudget == 0 || (!hasCrossref && !canVisit)) {
                    if alexOK || checkedBatch {
                        try check()
                        try commitAbstract(row,answer:nil,detailed:false,mobile:mobile,scope:scope,report:&report)
                    }
                    continue
                }
                if !held {
                    deepBudget -= 1
                    if hasCrossref, let text = try crossref(row) {answers[row.id] = (text,"Crossref")}
                    publisher = publisher ?? abstractPages[doi]
                }
                if answers[row.id]==nil, let publisher, let html = try fetch(publisher,provider:"出版方"),
                   let text = JournalFetch.verifiedPublisherAbstract(html,doi:Self.doiOf(row.doi),title:row.title) {
                    answers[row.id] = (text,"出版方")
                }
                try check()
                let individualOK = answered.contains("https://api.crossref.org/works/"+Self.enc(Self.doiOf(row.doi))) ||
                    publisher.map(answered.contains) == true
                if alexOK || individualOK || checkedBatch {
                    try commitAbstract(row,answer:answers[row.id],detailed:individualOK,mobile:mobile,scope:scope,report:&report)
                }
            }
            try core.sync { try saveReport(report) }
            // A host outage must not skip later batches from other journals.
        }
    }

    func abstractAttempts() throws -> [String:Int64] {
        var attempts = [String:Int64]()
        for p in try db.all("SELECT key,value FROM meta WHERE key GLOB 'feeds:abstract:*'") {
            if let k = p.str("key") { attempts[String(k.dropFirst("feeds:abstract:".count))] = Int64(p.str("value") ?? "") }
        }
        return attempts
    }

    static func validAbstractDOI(_ doi:String) -> Bool {
        doi.utf8.count <= 480 && doi.range(of:#"^10\.[0-9]{4,9}/[-a-z0-9._();/:+]+$"#,options:.regularExpression) != nil &&
            !doi.contains("/../") && !doi.contains("/./")
    }

    static func publisherURL(_ doi:String) -> String? {
        guard validAbstractDOI(doi) else { return nil }
        switch doi.split(separator:"/").first {
        case "10.1080": return "https://www.tandfonline.com/doi/abs/"+doi
        case "10.1007": return "https://link.springer.com/article/"+doi
        case "10.1111","10.1002": return "https://onlinelibrary.wiley.com/doi/abs/"+doi
        case "10.1086": return "https://www.journals.uchicago.edu/doi/abs/"+doi
        case "10.1177": return "https://journals.sagepub.com/doi/abs/"+doi
        default: return nil
        }
    }

    private func commitAbstract(_ row:Candidate,answer:(String,String)?,detailed:Bool,mobile:Bool,
                                scope:[String:Int64],report:inout InboxRefreshReport) throws {
        let doi = Self.doiOf(row.doi), at = SyncTime.now()
        let anchor = row.sources.first { scope[$0] != nil } ?? ""
        let explicit = row.value["state"]?.string == "waiting"
        var updated = report
        updated.waitingChecked = (updated.waitingChecked ?? 0)+1
        let accepted = try core.sync {
            try db.tx { () -> Bool in
                let local = try db.one("SELECT * FROM feed_items WHERE id=?",[row.id])
                if let local {
                    guard Self.doiOf(local.str("doi") ?? "") == doi, local.str("title")==row.title,
                          (local.str("abstract") ?? "").isEmpty else { return false }
                    if !mobile {
                        if !anchor.isEmpty {
                            let stamp = try db.val("SELECT created_at FROM feed_sources WHERE id=?",[anchor])
                            guard SyncTime.ms(stamp) == scope[anchor] else {return false}
                        }
                        let current = try projection(local)
                        guard !current.conflict,
                              current.extra != "unavailable" || (row.extra == "unavailable" &&
                                (answer == nil || answer?.1 == InboxEvent.confirmedProvider)),
                              !explicit || (local.str("state")=="waiting" &&
                                current.choiceTime == row.inbox.choiceTime &&
                                (SyncTime.ms(local["state_at"]) ?? 1) == row.value["at"]?.int),
                              anchor.isEmpty || Self.ids(local.str("sources")).contains(anchor) else {return false}
                    }
                } else if !mobile { return false }
                try db.run("INSERT OR REPLACE INTO meta(key,value) VALUES(?,?)",["feeds:abstract:"+row.id,String(at)])
                if detailed { try db.run("INSERT OR REPLACE INTO meta(key,value) VALUES(?,?)",["feeds:detail:"+row.id,String(at)]) }
                guard let (abstract,provider) = answer else {return true}
                if mobile {
                    try db.run("""
                        INSERT OR IGNORE INTO feed_items(id,doi,title,sources,first_seen,state)
                        VALUES(?,?,?,'[]',?,'archived')
                        """,[row.id,doi,row.title,SyncTime.iso(row.seen)])
                } else {
                    let write = {
                        try self.db.run("UPDATE feed_items SET abstract=? WHERE id=? AND coalesce(abstract,'')=''",[abstract,row.id])
                    }
                    if try SyncTables.exists(db) { _ = try SyncTables.applying(db,write) }
                    else { _ = try write() }
                }
                var event = InboxEvent(kind:"backfill",at:at,fields:[
                    "doi":doi,"title":row.title,"abstract":abstract,"source":anchor,
                    "created":scope[anchor].map(String.init) ?? "","run":report.id,
                    "choice":String(row.inbox.choiceTime ?? row.value["at"]?.int ?? 0),"provider":provider,
                    "mode":explicit ? "waiting":"automatic"
                ])
                if row.extra == "unavailable", provider == InboxEvent.confirmedProvider {
                    event.fields["verification"] = "crossref+rss"
                }
                try InboxEvent.save(db,id:row.id,key:"hit."+DocsPy.sha1Hex("backfill|"+report.id),event:event)
                var counts = updated.abstractProviders ?? [:]
                counts[provider,default:0] += 1
                updated.abstractProviders = counts
                updated.waitingFilled = (updated.waitingFilled ?? 0)+1
                updated.recount()
                try saveReport(updated)
                return true
            }
        }
        if accepted { report = updated }
    }
}

extension JournalFetch {
    // Crossref supplies Elsevier's PII. Construct the public abstract endpoint
    // locally and never follow a journal record's arbitrary URL or PDF link.
    static func scienceDirectAbstractPage(_ data:Data,doi:String) -> String? {
        guard doi.hasPrefix("10.1016/"), let root=PJ.parse(data),root.get("status").equals("ok"),
              root.get("message-type").equals("work") else {return nil}
        return scienceDirectAbstractPage(root.get("message"),doi:doi)
    }

    static func scienceDirectAbstractPage(_ work:PJ,doi:String) -> String? {
        guard doi.hasPrefix("10.1016/"), FeedsCore.doiOf(work.get("DOI").string ?? "")==doi,
              work.get("type").equals("journal-article"),
              let resource=work.get("resource").get("primary").get("URL").string,
              let url=URL(string:resource),url.scheme=="https",url.host=="linkinghub.elsevier.com",
              url.path.range(of:#"^/retrieve/pii/S[0-9X]{16}$"#,options:.regularExpression) != nil else {return nil}
        return "https://www.sciencedirect.com/science/article/abs/pii/" + url.lastPathComponent
    }

    static func verifiedAbstract(_ data:Data, doi:String, title:String) -> String? {
        guard let root = PJ.parse(data),root.get("status").equals("ok"),root.get("message-type").equals("work") else {return nil}
        return verifiedAbstract(root.get("message"),doi:doi,title:title)
    }

    static func verifiedAbstract(_ work:PJ,doi:String,title:String) -> String? {
        guard FeedsCore.doiOf(work.get("DOI").string ?? "") == doi,
              work.get("type").equals("journal-article"),
              let expected = work.get("title").array?.first?.string else {return nil}
        func canonical(_ raw:String) -> String {
            Self.plain(raw).lowercased().components(separatedBy:CharacterSet.alphanumerics.inverted).joined()
        }
        let original=canonical(title)
        guard !original.isEmpty,canonical(expected)==original else {return nil}
        return cleanedAbstract(work.get("abstract").string ?? "")
    }
}
