import Foundation

struct ReaderAskProgress: Codable, Sendable {
    var section: String
    var heardPercent: Double? = nil
    var note: String? = nil
}

/// Port of tts_server.ask_prefix / ask_fit_full_text, with original block anchors.
enum ReaderAskRules {
    static func quote(_ text: String, limit: Int) -> String {
        let clean = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return clean.count <= limit ? clean : String(clean.prefix(limit)) + "…"
    }
    static func progress(_ rows: [ReaderAskProgress]) -> String {
        var done: [(Int, String)] = [], todo: [(Int, String)] = [], part: [String] = []
        for (i, row) in rows.enumerated() {
            let name = quote(row.section, limit: 60), note = quote(row.note ?? "", limit: 30)
            guard !name.isEmpty else { continue }
            guard let percent = row.heardPercent else { part.append((name + " " + note).trimmingCharacters(in: .whitespaces)); continue }
            guard percent.isFinite else { continue }
            let v = percent >= 100 ? 100 : percent <= 0 ? 0 : min(99, max(1, Int(percent.rounded(.toNearestOrEven))))
            if v >= 100 { done.append((i, name)) }
            else if v <= 0 { todo.append((i, name)) }
            else { part.append("\(name) 聽了 \(v)%" + (note.isEmpty ? "" : "（\(note)）")) }
        }
        func ranges(_ values: [(Int, String)]) -> String {
            var out: [String] = [], run: [(Int, String)] = []
            func close() {
                if run.count >= 3 { out.append(run.first!.1 + "–" + run.last!.1) }
                else { out += run.map(\.1) }
            }
            for value in values {
                if let last = run.last, value.0 != last.0 + 1 { close(); run = [] }
                run.append(value)
            }
            close(); return out.joined(separator: "、")
        }
        return (done.isEmpty ? [] : ["已聽完：" + ranges(done)]).appending(contentsOf: part)
            .appending(contentsOf: todo.isEmpty ? [] : ["尚未聽到：" + ranges(todo)]).joined(separator: "；")
    }
    struct Fit {
        var text: String
        var tokens: Int
        var truncated: Bool
        var lastBlock: Int? = nil
        var lastSection: String? = nil
    }
    static func fit(_ full: String, budget: Int) -> Fit {
        let total = DeepSeekClient.estimatedTokens(full)
        if total <= budget { return Fit(text: full, tokens: total, truncated: false) }
        let pattern = "(?m)^\\[(¶\\d+|§[^\\]\\n]*)\\]"
        let matches = ReaderDigestService.matches(pattern, full), ns = full as NSString
        var starts = matches.map { $0.range.location }
        if starts.first != 0 { starts.insert(0, at: 0) }
        var used = 0, end = 0, lastBlock: Int?, section: String?, lastSection: String?
        for (k, start) in starts.enumerated() {
            let stop = k + 1 < starts.count ? starts[k + 1] : ns.length
            let chunk = ns.substring(with: NSRange(location: start, length: stop - start))
            let count = DeepSeekClient.estimatedTokens(chunk)
            if used + count > budget { break }
            used += count; end = stop
            guard let match = matches.first(where: { $0.range.location == start }) else { continue }
            let mark = ns.substring(with: match.range(at: 1))
            if mark.hasPrefix("¶") { lastBlock = Int(mark.dropFirst()); lastSection = section }
            else {
                section = mark == "§" ? quote((chunk as NSString).substring(from: match.range.length).components(separatedBy: "\n").first ?? "", limit: 40) : mark
            }
        }
        return Fit(text: ns.substring(to: end).replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression), tokens: used, truncated: true, lastBlock: lastBlock, lastSection: lastSection)
    }
    static func header(_ context: ReaderAskContext, fit: Fit) -> String {
        var parts = ["論文全文：" + (context.title.isEmpty ? "（未命名）" : context.title)]
        if context.blocks > 0 { parts.append("共 \(context.blocks) 段落") }
        if context.images > 0 { parts.append("\(context.images) 張圖／表只有圖說") }
        if fit.truncated {
            let whereText = [fit.lastBlock.map { "¶\($0)" }, fit.lastSection].compactMap { $0 }.joined(separator: " ")
            parts.append(whereText.isEmpty ? "全文超過上限，內容你都看不到" : "全文超過上限，只附到 \(whereText)，其後的內容你看不到")
        }
        return "===== " + parts.joined(separator: "；") + " ====="
    }
}

private extension Array {
    func appending(contentsOf values: [Element]) -> [Element] { self + values }
}
