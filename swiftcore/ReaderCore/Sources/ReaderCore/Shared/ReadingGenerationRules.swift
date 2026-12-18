import Foundation

enum ReadingGenerationRules {
    /// Split without losing any character. The joined chunks equal the original input.
    static func chunks(_ text: String, limit: Int = 1800) -> [String] {
        precondition(limit > 0)
        var remainder = text[...]
        var result: [String] = []
        while remainder.count > limit {
            let hardEnd = remainder.index(remainder.startIndex, offsetBy: limit)
            let window = remainder[..<hardEnd]
            let lower = window.index(window.startIndex, offsetBy: max(0, limit / 2))
            let candidates = window[lower...]
            var end = hardEnd
            if let boundary = candidates.range(of: "\n\n", options: .backwards) { end = boundary.upperBound }
            else if let boundary = candidates.indices.last(where: { index in
                let character = remainder[index]
                if character.isWhitespace { return true }
                guard "。！？.!?".contains(character) else { return false }
                let next = remainder.index(after: index)
                if character == ".", next < remainder.endIndex,
                   remainder[next].isNumber || remainder[next].isASCII && remainder[next].isLetter { return false }
                return true
            }) {
                end = candidates.index(after: boundary)
            }
            result.append(String(remainder[..<end]))
            remainder = remainder[end...]
        }
        if !remainder.isEmpty { result.append(String(remainder)) }
        return result
    }

    private struct Response: Decodable {
        struct Item: Decodable { let id: String; let zh: String }
        let translations: [Item]
    }

    static func validatedTranslations(_ data: Data, for blocks: [ReadingBlock]) throws -> [String: String] {
        let result = try structurallyValidTranslations(data, for: blocks)
        let issues = blocks.compactMap { block -> ReadingNumericIssue? in
            let translation = result[block.id]!
            let difference = numberDifference(source: block.original, translation: translation)
            return difference.missing.isEmpty ? nil : ReadingNumericIssue(block: block, translation: translation, missing: difference.missing)
        }
        guard issues.isEmpty else { throw ReadingNumericError(issues: issues) }
        return result
    }

    static func structurallyValidTranslations(_ data: Data, for blocks: [ReadingBlock]) throws -> [String: String] {
        let response: Response
        do { response = try JSONDecoder().decode(Response.self, from: data) }
        catch { throw ReadingContentError(message: "译文 JSON 格式不符") }
        let expected = Set(blocks.map(\.id))
        let returned = response.translations.map(\.id)
        guard expected.count == blocks.count, response.translations.count == blocks.count,
              Set(returned).count == returned.count, Set(returned) == expected else {
            throw ReadingStructureError(pages: blocks.map(\.page))
        }
        var result: [String: String] = [:]
        for item in response.translations {
            let text = item.zh.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw ReadingContentError(message: "第 \(item.id) 段译文为空") }
            result[item.id] = text
        }
        return result
    }

    static func numericTokens(_ text: String) -> [String] {
        // Chinese does not require spaces around numbers. Limit the identifier boundary to
        // ASCII letters/digits; Unicode \p{L} incorrectly excluded valid text such as 共50.
        let normalized = text.precomposedStringWithCompatibilityMapping
        // Only groups of three digits count as thousands separators. A Chinese
        // comma in “2022，2022年” separates two values, not the number 20222022.
        let regex = try! NSRegularExpression(
            pattern: #"(?<![A-Za-z0-9])(?:[−–][ \t\r\n]*|[-+])?(?:[0-9]{1,3}(?:,[0-9]{3})+(?:\.[0-9]+)?|[0-9]+(?:\.[0-9]+)?|\.[0-9]+)(?:[eE][+−-]?[0-9]+)?(?:[ \t]*%)?"#
        )
        return regex.matches(in: normalized, range: NSRange(normalized.startIndex..., in: normalized)).compactMap { match in
            guard let range = Range(match.range, in: normalized) else { return nil }
            var token = String(normalized[range])
            // Extracted table cells often put the mathematical minus on its own
            // line. Keep that sign attached across whitespace. An en dash
            // after a numeric range endpoint (2016 – 2020) is a separator instead.
            if token.first == "–",
               let previous = normalized[..<range.lowerBound].last(where: { !$0.isWhitespace }),
               previous.isNumber || previous == "%" {
                token.removeFirst()
            }
            // PDF text can flatten a sentence-ending citation and its superscript
            // footnote to “(Author 2003).1\n”. The period belongs to the sentence.
            // Keep genuine .05/.1 decimals everywhere else, including percentages
            // and scientific notation; footnote markers must still be preserved.
            if token.hasPrefix("."), range.lowerBound > normalized.startIndex,
               ")]}".contains(normalized[normalized.index(before: range.lowerBound)]),
               token.dropFirst().first != "0", token.dropFirst().allSatisfy({ $0.isASCII && $0.isNumber }),
               range.upperBound == normalized.endIndex || normalized[range.upperBound].isWhitespace {
                token.removeFirst()
            }
            return canonicalNumber(token)
        }
    }

    /// Exact decimal normalization; never rounds through Float/Double.
    private static func canonicalNumber(_ token: String) -> String {
        var value = token.replacingOccurrences(of: "−", with: "-")
            .replacingOccurrences(of: "–", with: "-").replacingOccurrences(of: ",", with: "")
            .filter { !$0.isWhitespace }.lowercased()
        let percent = value.hasSuffix("%")
        if percent { value.removeLast() }
        let negative = value.hasPrefix("-")
        if negative || value.hasPrefix("+") { value.removeFirst() }
        let scientific = value.split(separator: "e", omittingEmptySubsequences: false)
        guard scientific.count <= 2 else { return token }
        let exponent = scientific.count == 2 ? Int(scientific[1]) : 0
        guard let exponent, (-1000...1000).contains(exponent) else { return token }
        let parts = scientific[0].split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return token }
        var digits = parts.joined()
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return token }
        var power = exponent - (parts.count == 2 ? parts[1].count : 0)
        while digits.first == "0" { digits.removeFirst() }
        if digits.isEmpty { return "0" + (percent ? "%" : "") }
        while digits.last == "0" { digits.removeLast(); power += 1 }
        let decimalPosition = digits.count + power
        let magnitude: String
        if power >= 0 { magnitude = digits + String(repeating: "0", count: power) }
        else if decimalPosition <= 0 { magnitude = "0." + String(repeating: "0", count: -decimalPosition) + digits }
        else {
            let point = digits.index(digits.startIndex, offsetBy: decimalPosition)
            magnitude = String(digits[..<point]) + "." + String(digits[point...])
        }
        return (negative ? "-" : "") + magnitude + (percent ? "%" : "")
    }

    static func numberDifference(source: String, translation: String) -> (source: [String], translation: [String], missing: [String]) {
        let original = numericTokens(source), translated = numericTokens(translation)
        var available: [String: Int] = [:]
        for value in translated { available[value, default: 0] += 1 }
        var missing: [String] = []
        for value in original {
            if available[value, default: 0] > 0 { available[value, default: 0] -= 1 }
            else { missing.append(value) }
        }
        return (original, translated, missing)
    }

    static func numbersPreserved(source: String, translation: String) -> Bool {
        numberDifference(source: source, translation: translation).missing.isEmpty
    }

    static func batches(_ blocks: [ReadingBlock], limit: Int = 4500) -> [[ReadingBlock]] {
        var result: [[ReadingBlock]] = [], current: [ReadingBlock] = []
        var size = 0
        for block in blocks {
            if size + block.original.count > limit && !current.isEmpty {
                result.append(current); current = []; size = 0
            }
            current.append(block); size += block.original.count
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

}

enum ReadingReviewRules {
    static let sourceOnlyKinds: Set<String> = ["reference", "metadata", "table", "figure"]
    /// Normalize newly returned model Chinese only. Never apply this to source
    /// blocks, persisted user edits, or an entire rendered Markdown document.
    static func normalizedChinese(_ text: String) -> String {
        let transform = StringTransform("Traditional-Simplified")
        // Identifiers can legally contain Unicode; preserve URL/DOI bytes even then.
        let identifiers = try! NSRegularExpression(pattern: #"(?:https?://|doi:\s*)\S+|\b10\.[0-9]{4,9}/\S+"#, options: .caseInsensitive)
        var result = "", cursor = text.startIndex
        for match in identifiers.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text) else { continue }
            let chinese = String(text[cursor..<range.lowerBound])
            result += chinese.applyingTransform(transform, reverse: false) ?? chinese
            result += text[range]; cursor = range.upperBound
        }
        let tail = String(text[cursor...])
        return result + (tail.applyingTransform(transform, reverse: false) ?? tail)
    }
    static func warningPage(_ warning: String, pageCount: Int) -> Int {
        // This is a nearby-page anchor emitted by native extraction, not an exact block location.
        let pattern = try! NSRegularExpression(pattern: #"^第\s*([0-9]+)\s*页附近"#)
        let text = warning as NSString
        guard let match = pattern.firstMatch(in: warning, range: NSRange(location: 0, length: text.length)),
              let page = Int(text.substring(with: match.range(at: 1))), (1...max(1, pageCount)).contains(page) else { return 1 }
        return page
    }
    static func languageIssue(_ block: ReadingBlock, _ translation: String) -> String? {
        guard !sourceOnlyKinds.contains(block.kind) else { return nil }
        func hasHan(_ text: String) -> Bool {
            text.unicodeScalars.contains { (0x3400...0x9FFF).contains($0.value) || (0x20000...0x3134F).contains($0.value) }
        }
        let letters = block.original.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
        let words = block.original.split(whereSeparator: { !$0.isLetter }).count
        guard !hasHan(block.original), letters >= 16,
              block.kind != "heading" || words >= 5, !hasHan(translation) else { return nil }
        return "这段需要中文译文，但候选仍是英文或原样复制；不能把原文当作已完成翻译。"
    }
    /// Normalize only for translation checks. OCR must still agree on the
    /// original digits. Keep decimal magnitudes exact by shifting base ten.
    static func translationNumbers(_ source: String, _ translation: String) -> (String, String) {
        func replacing(_ text: String, _ pattern: String, _ body: ([String]) -> String?) -> String {
            let re = try! NSRegularExpression(pattern: pattern)
            let ns = text as NSString
            var out = text
            for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
                let groups = (1..<m.numberOfRanges).map { i in
                    m.range(at: i).location == NSNotFound ? "" : ns.substring(with: m.range(at: i))
                }
                if let value = body(groups) { out = (out as NSString).replacingCharacters(in: m.range, with: value) }
            }
            return out
        }
        func scaled(_ text: String) -> String {
            let powers = ["thousand":3, "million":6, "billion":9, "trillion":12,
                          "万":4, "萬":4, "亿":8, "億":8, "万亿":12, "萬億":12,
                          "十万":5, "十萬":5, "百万":6, "百萬":6, "千万":7, "千萬":7, "十亿":9, "十億":9, "百亿":10, "百億":10, "千亿":11, "千億":11]
            let pattern = #"(?i)(?<![a-z0-9.])([0-9]+(?:,[0-9]{3})*(?:\.[0-9]+)?|\.[0-9]+)\s*((?:thousand|million|billion|trillion)(?![a-z])|万亿|萬億|[十百千]?[万萬亿億])"#
            return replacing(text, pattern) { groups in
                guard let power = powers[groups[1].lowercased()] else { return nil }
                return groups[0] + "e" + String(power)
            }
        }
        func normalized(_ text: String) -> String {
            text.precomposedStringWithCompatibilityMapping
                .replacingOccurrences(of: #"(?i)(?<=\d)\s*per\s*cent\b"#, with: "%", options: .regularExpression)
                .replacingOccurrences(of: #"(?<![A-Za-z0-9])-[ \t]+(?=\d|\.\d)"#, with: "−", options: .regularExpression)
        }
        let en = scaled(normalized(source))
        var zh = normalized(translation)
            .replacingOccurrences(of: #"[负負]\s*(?=\d|\.\d|百分之)"#, with: "−", options: .regularExpression)
        let tokens = ReadingGenerationRules.numericTokens(en)
        // An indefinite article naturally becomes 一 in 一组 or 一年.
        // Do not introduce a numeric requirement for ordinary prose.
        guard !tokens.isEmpty else { return (en, scaled(zh)) }
        // An abbreviated year counts only inside the corresponding named
        // agreement. Do not turn an arbitrary pair of digits into a year.
        if en.range(of: #"(?i)\b1992\s+consensus\b"#, options: .regularExpression) != nil {
            zh = zh.replacingOccurrences(of: #"(?<![零〇一二三四五六七八九十百千0-9])九二(?=共[识識])"#, with: "1992", options: .regularExpression)
        }
        // Only use Chinese digits adjacent to a known count/ordinal context.
        // 一 in 一致, 统一, 一般 etc. must not pay for a missing numeric token.
        let count = #"(?<![0-9零〇一二两兩三四五六七八九十百千万萬亿億])([负負−–+\-]?)([零〇一二两兩三四五六七八九十百千]+)(?=\s*([年题題章人名页頁项項例组組万萬亿億%]))"#
        func digits(_ groups: [String]) -> String? {
            guard let n = smallInteger(groups[1]) else { return nil }
            return (["负", "負"].contains(groups[0]) ? "−" : groups[0]) + String(n)
        }
        zh = replacing(zh, #"(?<=百分之)([负負−–+\-]?)([零〇一二两兩三四五六七八九十百千]+)"#, digits)
        zh = replacing(zh, count) { groups in
            if groups[1] == "一", groups[0].isEmpty, !tokens.contains("1"),
               !"万萬亿億%".contains(groups[2]) { return nil }
            return digits(groups)
        }
        zh = replacing(zh, #"(?<=研究)()([一二三四五六七八九十百千]+)(?=$|[\s,。.;:、)】])"#, digits)
        zh = zh.replacingOccurrences(of: #"百分之\s*([+−-]?(?:\d+(?:\.\d+)?|\.\d+))(?![.\d%])"#, with: "$1%", options: .regularExpression)
        return (en, scaled(zh))
    }

    static func missingNumbers(_ source: String, _ translation: String) -> [String] {
        let (source, translation) = translationNumbers(source, translation)
        // A binary/two-point measurement legitimately becomes 二分/两点 in Chinese.
        // Credit only this named source construction, never arbitrary missing digits.
        let expression = try! NSRegularExpression(pattern: #"(?i)\b2[\s\-‐‑–]*point\b"#)
        let equivalent = try! NSRegularExpression(pattern: #"二分|两点|二点|二类|两类"#)
        let count = min(expression.numberOfMatches(in: source, range: NSRange(source.startIndex..., in: source)),
                        equivalent.numberOfMatches(in: translation, range: NSRange(translation.startIndex..., in: translation)))
        let original = fractionValues(source), translated = fractionValues(translation)
        var available: [String: Int] = [:]
        for value in translated.values { available[value, default: 0] += 1 }
        let missingFractions = original.values.filter { value in
            if available[value, default: 0] > 0 { available[value]! -= 1; return false }
            return true
        }
        return ReadingGenerationRules.numberDifference(source: original.remainder,
            translation: translated.remainder + String(repeating: " 2", count: count)).missing + missingFractions
    }
    /// A fraction is one directed value, not two interchangeable integer tokens.
    /// Removing both sides also prevents its denominator from masking an omitted year/count.
    private static func fractionValues(_ text: String) -> (remainder: String, values: [String]) {
        var remainder = text.precomposedStringWithCompatibilityMapping
        let numeral = "[0-9零〇一二两兩三四五六七八九十百千]+"
        let patterns = [
            #"(?<![A-Za-z0-9./⁄])([+−–-]?)[ \t]*([0-9]{1,9})[ \t]*[/⁄][ \t]*([0-9]{1,9})([ \t]*%)?(?![A-Za-z0-9/⁄]|\.[0-9])"#,
            "([负負+−–-]?)(" + numeral + ")分之(" + numeral + ")([ \\t]*%)?"
        ]
        var values: [String] = []
        for (index, pattern) in patterns.enumerated() {
            let regex = try! NSRegularExpression(pattern: pattern), ns = remainder as NSString
            var replacements: [NSRange] = []
            for match in regex.matches(in: remainder, range: NSRange(location: 0, length: ns.length)) {
                guard let first = smallInteger(ns.substring(with: match.range(at: 2))),
                      let second = smallInteger(ns.substring(with: match.range(at: 3))) else { continue }
                let numerator = index == 0 ? first : second, denominator = index == 0 ? second : first
                guard denominator > 0 else { continue }
                var a = numerator, b = denominator
                while b != 0 { let next = a % b; a = b; b = next }
                let sign = ns.substring(with: match.range(at: 1))
                let negative = numerator != 0 && ["-", "−", "–", "负", "負"].contains(sign)
                let percent = match.range(at: 4).location != NSNotFound
                values.append((negative ? "-" : "") + "\(numerator / a)/\(denominator / a)" + (percent ? "%" : ""))
                replacements.append(match.range)
            }
            for range in replacements.reversed() {
                remainder = (remainder as NSString).replacingCharacters(in: range, with: " ")
            }
        }
        return (remainder, values)
    }
    private static func smallInteger(_ text: String) -> Int? {
        if let value = Int(text), (0...999_999_999).contains(value) { return value }
        let digits: [Character: Int] = ["零": 0, "〇": 0, "一": 1, "二": 2, "两": 2, "兩": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9]
        let units: [Character: Int] = ["十": 10, "百": 100, "千": 1000]
        var value = 0, digit: Int?, previousUnit = 10_000
        for character in text {
            if let next = digits[character] {
                if let previous = digit, previous != 0 { return nil }
                digit = next
            } else if let unit = units[character], unit < previousUnit {
                value += (digit ?? 1) * unit; digit = nil; previousUnit = unit
            } else { return nil }
        }
        return value + (digit ?? 0)
    }
    static func markdown(title: String, blocks: [ReadingBlock], translations: [String: String],
                         images: [Int: String] = [:]) -> String {
        let titleBlock = blocks.first { $0.kind == "heading" && $0.level == 1 }
        let englishTitle = (titleBlock?.original ?? title).replacingOccurrences(of: "\n", with: " ")
        let chineseTitle = titleBlock.flatMap { translations[$0.id] }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var output = "# " + englishTitle + ((!chineseTitle.isEmpty && chineseTitle != englishTitle) ? "｜" + chineseTitle.replacingOccurrences(of: "\n", with: " ") : "") + "\n\n"
        var inserted = Set<Int>()
        func image(_ page: Int) -> String {
            guard let ref = images[page], ref.hasSuffix("-p\(page).png"),
                  ref.range(of: #"^assets/sha256-[0-9a-f]{64}-p[1-9][0-9]*\.png\z"#, options: .regularExpression) != nil,
                  inserted.insert(page).inserted else { return "" }
            return "![第 \(page) 页原图](\(ref))\n\n"
        }
        func paragraph(_ block: ReadingBlock) -> String {
            let translation = translations[block.id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var text = "<!-- p:\(block.page) -->\n<!-- block:\(block.id) -->\n\n"
            if ["table", "figure"].contains(block.kind) {
                return text + "[查看\(block.kind == "table" ? "表格" : "图示")原文（第 \(block.page) 页）](#page=\(block.page))\n\n"
            }
            if block.kind == "heading" {
                text += String(repeating: "#", count: max(2, min(4, block.level))) + " " + block.original.replacingOccurrences(of: "\n", with: " ")
                if !translation.isEmpty && translation != block.original { text += "｜" + translation.replacingOccurrences(of: "\n", with: " ") }
                return text + "\n\n"
            }
            text += block.original + "\n\n"
            if !sourceOnlyKinds.contains(block.kind), !translation.isEmpty { text += translation + "\n\n" }
            if block.kind == "caption", block.original.range(of: #"(?i)^\s*(?:Figure|Fig\.?)\s*\d"#, options: .regularExpression) != nil {
                text += "[查看原图（第 \(block.page) 页）](#page=\(block.page))\n\n"
            }
            return text
        }
        for block in blocks where block.id != titleBlock?.id && block.kind != "metadata" && block.kind != "footnote" {
            output += paragraph(block)
            if ["table", "figure", "caption", "formula"].contains(block.kind) { output += image(block.page) }
        }
        // A review may reclassify the source paragraph; retain its original visual.
        for page in images.keys.sorted() where !inserted.contains(page) { output += image(page) }
        let notes = blocks.filter { $0.kind == "footnote" }
        if !notes.isEmpty {
            output += "## Notes｜注释\n\n"
            for block in notes { output += paragraph(block) }
        }
        return output
    }
    static func publicationName(existing: [String], now: Date = Date()) throws -> String {
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmssSSS'Z'"
        let maximum = existing.filter { $0.lowercased().hasSuffix(".md") }.sorted().last
        var stem = maximum.map { String($0.dropLast(3)) } ?? "bilingual_en_zh"
        var date = now
        // Publication may append _mobile after a generated _review version. Strip
        // the entire version chain so repeated review/publish does not grow names.
        let pattern = try! NSRegularExpression(pattern: #"_(?:review|mobile)_(\d{8}T\d{9}Z)_[A-Za-z0-9-]+"#)
        let ns = stem as NSString
        let versions = pattern.matches(in: stem, range: NSRange(location: 0, length: ns.length))
        if let first = versions.first {
            if let previous = versions.compactMap({ formatter.date(from: ns.substring(with: $0.range(at: 1))) }).max(), date <= previous {
                date = previous.addingTimeInterval(0.002)
            }
            stem = ns.substring(to: first.range.location)
        }
        var name = stem + "_review_" + formatter.string(from: date) + "_" + UUID().uuidString.lowercased() + ".md"
        if let maximum, name <= maximum {
            date = date.addingTimeInterval(0.002)
            name = stem + "_review_" + formatter.string(from: date) + "_" + UUID().uuidString.lowercased() + ".md"
        }
        guard name.utf8.count <= 240, maximum.map({ name > $0 }) ?? true else { throw ReaderError.message("旧稿文件名过长，无法创建排序正确的新版本；请先整理版本名。") }
        return name
    }
}

