import Foundation
import Combine
import CryptoKit

#if os(iOS)
typealias DeskLedgerDocument = LibraryPaper
typealias DeskLedgerRow = LibraryPaper
#else
typealias DeskLedgerDocument = DocInfo
typealias DeskLedgerRow = Row
#endif

/// Only local calendar day, document identifier, last open and aggregate
/// foreground seconds are stored. No text, titles, key presses or screen data.
struct DeskStamp: Codable {
    var lastOpen: Date?
    var seconds = 0.0
    var legacy = false
}

@MainActor
final class DeskLedger: ObservableObject {
    #if os(iOS)
    static let shared = DeskLedger(defaults: .standard, scope: "phone")
    #else
    static let shared = DeskLedger(defaults: .standard, scope: Core.deskScope)
    #endif
    let calendar: Calendar
    let since: Date
    private let defaults: UserDefaults
    private let prefix: String
    private var cache: [String: [String: DeskStamp]] = [:]
    private var damaged = Set<String>()
    private var through: Date?
    @Published private(set) var revision = 0
    @Published var enabled: Bool { didSet { defaults.set(enabled, forKey: prefix + "enabled") } }

    init(defaults: UserDefaults, scope: String, now: Date = .now, calendar: Calendar = .current) {
        self.calendar = calendar
        self.defaults = defaults
        let key = "reading.activity.v1." + SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined() + "."
        prefix = key
        enabled = defaults.object(forKey: key + "enabled") as? Bool ?? true
        since = defaults.object(forKey: key + "start") as? Date ?? now
        if defaults.object(forKey: key + "start") == nil { defaults.set(now, forKey: key + "start") }
    }

    private func key(_ date: Date) -> String {
        let p = calendar.dateComponents([.year, .month, .day], from: date)
        return prefix + "\(p.year ?? 0)-\(p.month ?? 0)-\(p.day ?? 0)"
    }
    private func entries(_ k: String) -> [String: DeskStamp] {
        if let value = cache[k] { return value }
        var value = [String: DeskStamp]()
        if let data = defaults.data(forKey: k) {
            do { value = try JSONDecoder().decode([String: DeskStamp].self, from: data) }
            catch { damaged.insert(k) }
        }
        cache[k] = value
        return value
    }
    private func update(_ id: String, at date: Date, change: (inout DeskStamp) -> Void) {
        let k = key(date)
        var values = entries(k)
        guard !damaged.contains(k) else { return }
        change(&values[id, default: DeskStamp()])
        guard let data = try? JSONEncoder().encode(values) else { return }
        defaults.set(data, forKey: k)
        cache[k] = values
        revision &+= 1
    }

    func opened(_ id: String, at date: Date, legacy: Bool = false) {
        update(id, at: date) { stamp in
            if stamp.lastOpen == nil || date > stamp.lastOpen! {
                stamp.lastOpen = date
                stamp.legacy = legacy
            }
        }
    }

    #if !os(iOS)
    /// Before this version Store kept only the last selection per key. Snapshot
    /// once, reducing paper/document aliases before the next open overwrites it.
    func importPrior(_ previous: [String: Double], docs: [String: DocInfo]) {
        guard !defaults.bool(forKey: prefix + "migrated"), !docs.isEmpty else { return }
        for doc in docs.values {
            let t = max(previous[doc.id] ?? 0, doc.paper?.id.flatMap { previous[$0] } ?? 0)
            guard t > 0, t.isFinite, t < since.timeIntervalSince1970 else { continue }
            opened(doc.id, at: Date(timeIntervalSince1970: t), legacy: true)
        }
        defaults.set(true, forKey: prefix + "migrated")
    }

    func record(row: Row, start: Date, end: Date) {
        if let id = row.docId { record(id: id, start: start, end: end) }
    }
    #endif

    /// Clip an overlapping checkpoint on a fast view replacement. Intervals
    /// are supplied by the reader only, never inferred from open timestamps.
    func record(id: String, start: Date, end: Date) {
        guard enabled, !id.isEmpty, end > start, end.timeIntervalSince(start) <= 91 else { return }
        var cursor = max(start, through ?? start)
        guard end > cursor else { return }
        through = end
        while cursor < end {
            let edge = calendar.dateInterval(of: .day, for: cursor)?.end ?? end
            let next = edge > cursor ? min(edge, end) : end
            let seconds = next.timeIntervalSince(cursor)
            update(id, at: cursor) { $0.seconds += seconds }
            cursor = next
        }
    }

    func window(docs: [String: DeskLedgerDocument], archived: [String], days: Int, today: Date) -> DeskReport {
        let gone = Set(archived)
        let latest = calendar.startOfDay(for: today)
        var result = [DeskDay]()
        for offset in (0..<days).reversed() {
            guard let day = calendar.date(byAdding: .day, value: -offset, to: latest) else { continue }
            let k = key(day)
            let values = entries(k)
            var works = [String: DeskVisit]()
            for (id, stamp) in values {
                guard !gone.contains(id), let doc = docs[id] else { continue }
                #if os(iOS)
                let work = id, row = doc
                #else
                let row = Store.row(doc)
                let work = doc.paper?.id.map { "p:" + $0 } ?? "d:" + id
                #endif
                var item = works[work] ?? DeskVisit(id: work, row: row)
                if let date = stamp.lastOpen, date > (item.opened ?? .distantPast) {
                    item.opened = date
                    item.legacy = stamp.legacy
                    item.row = row
                }
                item.seconds += max(0, stamp.seconds)
                works[work] = item
            }
            result.append(DeskDay(date: day, visits: Array(works.values), damaged: damaged.contains(k)))
        }
        return DeskReport(days: result, calendar: calendar, since: since)
    }
}

struct DeskVisit: Identifiable {
    let id: String
    var row: DeskLedgerRow
    var opened: Date?
    var seconds = 0.0
    var legacy = false
}
struct DeskDay: Identifiable {
    var id: Date { date }
    let date: Date
    let visits: [DeskVisit]
    let damaged: Bool
    var count: Int { visits.filter { $0.opened != nil }.count }
    var seconds: Double { visits.reduce(0) { $0 + $1.seconds } }
}
struct DeskReport {
    let days: [DeskDay]
    let calendar: Calendar
    let since: Date
    var seconds: Double { days.reduce(0) { $0 + $1.seconds } }
    var visits: [DeskVisit] { days.flatMap(\.visits) }
    var opens: [DeskVisit] { visits.filter { $0.opened != nil } }
    var unique: Int { Set(opens.map(\.id)).count }
    var hours: [Int] {
        var bins = Array(repeating: 0, count: 24)
        for visit in opens {
            if let date = visit.opened { bins[calendar.component(.hour, from: date)] += 1 }
        }
        return bins
    }

    /// One row per work inside the selected slice, newest first. Hour
    /// selections are based on the last open, not on time spent in that hour.
    func detail(day: Date? = nil, hour: Int? = nil, timed: Bool = false) -> [DeskVisit] {
        var byID = [String: DeskVisit]()
        for d in days where day == nil || day == d.date {
            for item in d.visits {
                if let hour {
                    guard let date = item.opened, calendar.component(.hour, from: date) == hour else { continue }
                } else if timed {
                    guard item.seconds > 0 else { continue }
                } else if item.opened == nil && (day != nil || item.seconds <= 0) {
                    continue
                }
                // A session carried past midnight contributes time without a
                // new open. Retain the latest open for sorting and resuming.
                if var prior = byID[item.id], (prior.opened ?? .distantPast) >= (item.opened ?? .distantPast) {
                    prior.seconds += item.seconds
                    byID[item.id] = prior
                } else {
                    var next = item
                    next.seconds += byID[item.id]?.seconds ?? 0
                    byID[item.id] = next
                }
            }
        }
        return byID.values.sorted {
            if timed && $0.seconds != $1.seconds { return $0.seconds > $1.seconds }
            if $0.opened == $1.opened { return $0.id < $1.id }
            return ($0.opened ?? .distantPast) > ($1.opened ?? .distantPast)
        }
    }
    static func duration(_ seconds: Double) -> String {
        let amount = max(0, Int(seconds))
        if amount == 0 { return seconds > 0 ? "不足 1 秒" : "—" }
        if amount < 60 { return "\(amount) 秒" }
        let m = amount / 60
        if m < 60 { return "\(m) 分钟" }
        return "\(m / 60) 小时" + (m % 60 == 0 ? "" : " \(m % 60) 分")
    }
}
