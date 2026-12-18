import Foundation
import ReaderSync

/// Local counters stay local. The wire carries each device's own monotonic
/// amount, never the combined number shown in settings.
enum MobileSyncUsage {
    private struct VoiceUsage: Decodable { let months: [String:Int] }

    static func reconcile(_ engine: MobileSyncEngine, first: Bool) async throws {
        let months = try await ReaderUsageStore.shared.snapshot()
        let audioURL = ReaderPaths.support.appendingPathComponent("Audio/usage.json")
        let voice = FileManager.default.fileExists(atPath: audioURL.path)
            ? try JSONDecoder().decode(VoiceUsage.self, from: Data(contentsOf: audioURL)).months : [:]
        var counters = [String:[String:Int]]()
        for m in months {
            counters[m.month] = ["ds_in": m.input, "ds_hit": m.cacheHit, "ds_out": m.output, "cloud_chars": m.speech,
                                 "ds_ocr_pages": m.ocrPages ?? 0]
            for (kind, n) in m.providers ?? [:] where ReaderUsageMonth.providerKind(kind) {
                counters[m.month]?[kind] = n
            }
        }
        for (month,n) in voice { counters[month, default: [:]]["cloud_chars"] = max(n, counters[month]?["cloud_chars"] ?? 0) }
        let now = Date()
        let parts = Calendar.current.dateComponents([.year,.month,.day], from: now)
        let today = String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
        let ms = Int64(now.timeIntervalSince1970 * 1000)
        try engine.transaction { store, recorder in
            let all = try store.items(c: "usage", f: "n")
            for (month,kinds) in counters where month.count == 7 {
                for (kind,n) in kinds where n > 0 {
                    var known = min(Int64(n), max(0, try engine.usageBase(month: month, kind: kind)))
                    for i in all {
                        guard let key = SyncUsage.Key(i.record.key.k), key.device == engine.device,
                              key.kind == kind, SyncUsage.covers(day: key.day, month: month) else { continue }
                        let amount = i.record.val["n"]?.int ?? 0
                        known = min(Int64(n), known + min(Int64(n) - known, max(0, amount)))
                    }
                    guard Int64(n) > known else { continue }
                    let day = first || !today.hasPrefix(month) ? month : today
                    let key = SyncUsage.key(device: engine.device, day: day, kind: kind)
                    let prior = try store.get(key)?.val["n"]?.int ?? 0
                    let value: SyncObject = ["n": .int(prior + (Int64(n) - known))]
                    if first { try recorder.adopt(key, value, t: 1) }
                    else { try recorder.write(key, value, at: ms) }
                }
            }
        }
    }

    static func forDisplay(_ local: [ReaderUsageMonth]) throws -> [ReaderUsageMonth] {
        guard let engine = MobileSyncLink.engine else { return local }
        var result = local
        try engine.transaction { store,_ in
            for j in result.indices {
                let month = result[j].month
                func net(_ n: Int, _ kind: String) throws -> Int {
                    max(0, n - Int(min(Int64(max(n, 0)), max(0, try engine.usageBase(month: month, kind: kind)))))
                }
                result[j].input = try net(result[j].input, "ds_in")
                result[j].cacheHit = try net(result[j].cacheHit, "ds_hit")
                result[j].output = try net(result[j].output, "ds_out")
                result[j].speech = try net(result[j].speech, "cloud_chars")
                result[j].ocrPages = try net(result[j].ocrPages ?? 0, "ds_ocr_pages")
                for (kind,n) in result[j].providers ?? [:] {
                    result[j].providers?[kind] = try net(n, kind)
                }
            }
            for i in try store.items(c: "usage", f: "n") {
                guard let key = SyncUsage.Key(i.record.key.k), key.device != engine.device,
                      key.day.count >= 7, let n = i.record.val["n"]?.int, n > 0, n < 1_000_000_000_000,
                      ["ds_in","ds_hit","ds_out","cloud_chars","ds_ocr_pages"].contains(key.kind)
                        || ReaderUsageMonth.providerKind(key.kind) else { continue }
                let month = String(key.day.prefix(7))
                if !result.contains(where: { $0.month == month }) { result.append(.init(month: month)) }
                guard let j = result.firstIndex(where: { $0.month == month }) else { continue }
                switch key.kind {
                case "ds_in": result[j].input += Int(n)
                case "ds_hit": result[j].cacheHit += Int(n)
                case "ds_out": result[j].output += Int(n)
                case "cloud_chars": result[j].speech += Int(n)
                case "ds_ocr_pages": result[j].ocrPages = (result[j].ocrPages ?? 0) + Int(n)
                default:
                    var counters = result[j].providers ?? [:]
                    counters[key.kind, default: 0] += Int(n)
                    result[j].providers = counters
                }
            }
        }
        return result.sorted { $0.month > $1.month }
    }
}
