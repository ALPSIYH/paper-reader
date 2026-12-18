import Foundation

/// Read-only display/source adapter for Paper Library's bilingual_en_zh manuscripts.
/// Port of paperlib.bilingual_to_reader; never rewrites the user's source Markdown.
enum ReaderSuiteMarkdown {
    private static func matches(_ pattern: String, _ text: String) -> [NSTextCheckingResult] {
        (try? NSRegularExpression(pattern: pattern).matches(in: text, range: NSRange(text.startIndex..., in: text))) ?? []
    }
    static func normalized(_ markdown: String, filename: String = "") throws -> String {
        let suite = filename.hasPrefix("bilingual_en_zh_") || markdown.range(of: "(?m)^>\\s*\\*\\*(中文|中文表格|译文|譯文)\\*\\*\\s*$", options: .regularExpression) != nil
            || markdown.range(of: "(?im)^#{1,6}\\s*PDF Page\\s+\\d+\\s*$", options: .regularExpression) != nil
        return suite ? try convert(markdown) : markdown
    }
    static func line(_ raw: String) -> String {
        var text = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .replacingOccurrences(of: "<(?=[A-Za-z/!])", with: "< ", options: .regularExpression)
        let leading = text.prefix { "#>|".contains($0) }
        if !leading.isEmpty {
            text = leading.map { $0 == "#" ? "＃" : $0 == ">" ? "＞" : "¦" }.joined() + text.dropFirst(leading.count)
        }
        return text.replacingOccurrences(of: "^[-+*](\\s)", with: "–$1", options: .regularExpression)
    }
    static func convert(_ markdown: String) throws -> String {
        let rules = try ReaderServicePrompts()
        let patterns = try Dictionary(uniqueKeysWithValues: ["SUITE_NOTICE", "SUITE_PAGELINK", "SUITE_BLOCK", "ZH_MARK", "KICKER", "RUNHEAD"].map {
            ($0, try NSRegularExpression(pattern: rules.text($0)))
        })
        func match(_ name: String, _ text: String) -> NSTextCheckingResult? { patterns[name]!.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) }
        func capture(_ m: NSTextCheckingResult, _ text: String, _ group: Int = 1) -> String? {
            let range = m.range(at: group); return range.location == NSNotFound ? nil : (text as NSString).substring(with: range)
        }
        func trim(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
        func splitTitle(_ value: String) -> [String] {
            value.replacingOccurrences(of: "\\s+\\|\\s+|｜", with: "\u{1f}", options: .regularExpression)
                .components(separatedBy: "\u{1f}").map(trim).filter { !$0.isEmpty }
        }
        let lines = markdown.replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n")
        let firstTitle = lines.map(trim).first { $0.range(of: "^#\\s+\\S", options: .regularExpression) != nil }.map { String($0.dropFirst(2)).trimmingCharacters(in: .whitespaces) } ?? ""
        var units: [(Int, Int, String)] = [], i = 0, seenH1 = false
        while i < lines.count && units.count < 8 {
            let s = trim(lines[i])
            if s.hasPrefix("#") { if seenH1 { break }; seenH1 = true; i += 1; continue }
            if let m = match("SUITE_PAGELINK", s), let value = capture(m, s), (Int(value) ?? 0) > 1 { break }
            if let m = match("SUITE_BLOCK", s), (Int(capture(m, s) ?? "") ?? 0) > 1 { break }
            if s.isEmpty || s.first.map({ "<>![|".contains($0) }) == true || (match("SUITE_NOTICE", s)) != nil { i += 1; continue }
            var j = i
            while j < lines.count && !trim(lines[j]).isEmpty && !trim(lines[j]).hasPrefix(">") { j += 1 }
            let text = lines[i..<j].map(trim).joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: "* "))
            var k = j
            while k < lines.count && trim(lines[k]).isEmpty { k += 1 }
            var end = j
            if k < lines.count, match("ZH_MARK", trim(lines[k])) != nil {
                while k < lines.count && trim(lines[k]).hasPrefix(">") { k += 1 }; end = k
            }
            units.append((i, end, text)); i = end
        }
        func key(_ text: String) -> String { text.lowercased().replacingOccurrences(of: "[^a-z0-9㐀-鿿]+", with: "", options: .regularExpression) }
        let want = key(splitTitle(firstTitle).first ?? "")
        let hit = units.firstIndex { want.count >= 8 && key($0.2) == want }
        let drop: [(Int, Int, String)]
        if let hit, hit <= 5, units.prefix(hit).allSatisfy({ $0.2.count < 260 }) { drop = Array(units.prefix(hit + 1)) }
        else { drop = units.prefix(4).filter { match("KICKER", $0.2) != nil || ($0.2.count < 220 && match("RUNHEAD", $0.2) != nil) } }
        let skip = Set(drop.flatMap { Array($0.0..<$0.1) })
        var output: [String] = [], chinese: [String] = [], inChinese = false, seenTitle = false, lastPage: Int?, inBody = false
        func flushChinese() { if inChinese && !chinese.isEmpty { output += [line(chinese.joined(separator: " ")), ""] }; chinese = []; inChinese = false }
        func mark(_ page: Int) { if page != lastPage { output += ["<!-- p:\(page) -->", ""]; lastPage = page } }
        for (index, raw) in lines.enumerated() where !skip.contains(index) {
            let text = raw.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression), s = trim(text)
            if let m = matches("(?i)^#{1,6}\\s*PDF Page\\s+(\\d+)\\s*$", s).first { flushChinese(); mark(Int(capture(m, s)!)!); continue }
            if let m = match("SUITE_PAGELINK", s) { flushChinese(); if let n = capture(m, s).flatMap(Int.init) { mark(n) }; continue }
            if let m = match("SUITE_BLOCK", s) { flushChinese(); inBody = true; mark(Int(capture(m, s)!)!); continue }
            if let m = matches("^(#{1,6})\\s+(.+)$", s).first {
                flushChinese(); let level = capture(m, s)!.count, title = trim(capture(m, s, 2)!)
                if level == 1 && !seenTitle { seenTitle = true; output += ["# " + title, ""]; continue }
                inBody = true; var parts = splitTitle(title)
                if parts.count == 2 && parts[0] == parts[1] { parts.removeLast() }
                output += [String(repeating: "#", count: max(2, level - 1)) + " " + parts.prefix(2).joined(separator: "｜"), ""]; continue
            }
            if s.hasPrefix(">") {
                let content = trim(s.replacingOccurrences(of: "^>\\s?", with: "", options: .regularExpression))
                if content.range(of: "^\\*\\*(中文|中文表格|译文|譯文)\\*\\*$", options: .regularExpression) != nil { flushChinese(); inChinese = true; inBody = true; continue }
                if inChinese { if !content.isEmpty { chinese.append(content) }; continue }
                output.append(text); continue
            }
            if s.isEmpty { if inChinese && !chinese.isEmpty { flushChinese() } else if !inChinese { output.append("") }; continue }
            flushChinese()
            if !inBody, match("SUITE_NOTICE", s) != nil { continue }
            if let image = matches("^!\\[([^\\]]*)\\]\\(([^)\\s]+)\\)\\s*$", s).first,
               let source = capture(image, s, 2), let page = matches("/p(\\d{1,4})_", source).first {
                mark(Int(capture(page, source)!)!)
            }
            output.append(text)
        }
        flushChinese()
        return trim(output.joined(separator: "\n").replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)) + "\n"
    }
}
