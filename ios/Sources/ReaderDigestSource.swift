import Foundation
import JavaScriptCore

/// Desktop paperlib_build.draft_text/add_pages/paged_text, using the exact shared
/// reader-core mdBlocks parser rather than a second Markdown grammar.
enum ReaderDigestSource {
    static func parser() throws -> JSContext {
        let override = ProcessInfo.processInfo.environment["READER_CORE_SCRIPT"].map { URL(fileURLWithPath: $0) }
        let url = override ?? Bundle.main.url(forResource: "reader-core", withExtension: "js", subdirectory: "Reader")
            ?? Bundle.main.url(forResource: "reader-core", withExtension: "js")
        guard let url, let context = JSContext() else { throw ReaderError.message("缺少共用 Markdown 解析器") }
        context.evaluateScript(try String(contentsOf: url, encoding: .utf8))
        if let error = context.exception { throw ReaderError.message("Markdown 解析器无法载入：" + error.toString()) }
        return context
    }
    static func blocks(_ md: String, context: JSContext) throws -> [[String: Any]] {
        guard let result = context.objectForKeyedSubscript("mdBlocks")?.call(withArguments: [md])?.toArray() as? [[String: Any]], context.exception == nil else {
            throw ReaderError.message("阅读稿无法分段")
        }
        return result
    }
    static func draft(_ md: String) throws -> String {
        let context = try parser(), all = try blocks(md, context: context)
        let body = md.replacingOccurrences(of: "^﻿?---\\r?\\n[\\s\\S]*?\\r?\\n---\\r?\\n", with: "", options: .regularExpression)
        let ns = body as NSString, markers = ReaderDigestService.matches("<!--\\s*p:(\\d+)\\s*-->", body)
        var pageMap: [Int: Int] = [:]
        if let first = markers.first {
            var b = try blocks(ns.substring(to: first.range.location), context: context).count
            for (k, match) in markers.enumerated() {
                let end = k + 1 < markers.count ? markers[k + 1].range.location : ns.length
                let part = ns.substring(with: NSRange(location: NSMaxRange(match.range), length: end - NSMaxRange(match.range)))
                let count = try blocks(part, context: context).count, page = Int(ns.substring(with: match.range(at: 1)))!
                for i in b..<(b + count) { pageMap[i] = page }; b += count
            }
        }
        func run(keepChinese: Bool) -> String {
            var out: [String] = [], last: Int?
            for (i, block) in all.enumerated() {
                let kind = block["kind"] as? String ?? "", raw = block["text"] as? String ?? ""
                var text = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                if text.isEmpty || kind == "code" { continue }
                if kind.range(of: "^h[1-6]$", options: .regularExpression) != nil {
                    let parts = text.components(separatedBy: CharacterSet(charactersIn: "｜|"))
                    let title = keepChinese ? text : (parts.first ?? text).trimmingCharacters(in: .whitespaces)
                    let pattern = "(?i)^(references?|bibliography|works cited|参考文献|參考文獻)\\b"
                    if !ReaderDigestService.matches(pattern, title).isEmpty || !ReaderDigestService.matches(pattern, parts.last?.trimmingCharacters(in: .whitespaces) ?? "").isEmpty { break }
                    text = String(repeating: "#", count: Int(kind.dropFirst()) ?? 1) + " " + title
                } else if !keepChinese && kind != "table" {
                    let cjk = ReaderDigestService.matches("[㐀-鿿]", text).count, latin = ReaderDigestService.matches("[A-Za-z]", text).count
                    if cjk > 0 && Double(cjk) >= max(1, Double(latin) / 5) { continue }
                }
                if let page = pageMap[i], page != last { out.append("[[p.\(page)]]"); last = page }
                out.append(text)
            }
            return out.joined(separator: "\n\n")
        }
        let en = run(keepChinese: false), full = run(keepChinese: true)
        return Double(en.count) >= Double(full.count) * 0.3 ? en : full
    }
    static func readable(_ pages: [(Int, String)], commonWords: String) -> Bool {
        var text = pages.map(\.1).joined(separator: "\n")
        var body = text.filter { !$0.isWhitespace }
        guard body.count >= max(200, 60 * pages.count) else { return false }
        let cid = ReaderDigestService.matches("\\(cid:\\d+\\)", body).reduce(0) { $0 + $1.range.length }
        guard Double(cid) <= Double(body.count) * 0.25 else { return false }
        if cid > 0 { text = text.replacingOccurrences(of: "\\(cid:\\d+\\)", with: "", options: .regularExpression); body = text.filter { !$0.isWhitespace } }
        let letters = ReaderDigestService.matches("[A-Za-zÀ-ɏ㐀-鿿豈-﫿]", body).count
        let bad = body.unicodeScalars.filter { scalar in
            let v = scalar.value
            return v == 0xfffd || v <= 8 || v == 11 || v == 12 || (14...31).contains(v) || (0xe000...0xf8ff).contains(v)
        }.count
        guard !body.isEmpty, Double(letters) / Double(body.count) >= 0.5, Double(bad) / Double(body.count) <= 0.03 else { return false }
        let ns = text as NSString, latin = ReaderDigestService.matches("[A-Za-z]{2,}", text).map { ns.substring(with: $0.range) }
        if !latin.isEmpty && Double(ReaderDigestService.matches("[㐀-鿿豈-﫿]", body).count) < Double(body.count) * 0.2 {
            let common = Set(commonWords.split(separator: " ").map(String.init))
            let vowels = latin.filter { !$0.lowercased().filter({ "aeiouy".contains($0) }).isEmpty }.count
            let frequent = latin.filter { common.contains($0.lowercased()) }.count
            if Double(vowels) / Double(latin.count) < 0.72 || (latin.count > 400 && Double(frequent) / Double(latin.count) < 0.08) { return false }
        }
        return true
    }
    static func paged(_ pages: [(Int, String)]) -> String {
        var skipped = false
        return pages.compactMap { page, raw -> String? in
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines), low = text.lowercased()
            if text.isEmpty { return nil }
            if !skipped && page <= 2 && text.count < 2600 && ["to cite this article", "journal homepage", "taylor & francis"].contains(where: low.contains) { skipped = true; return nil }
            return "[[p.\(page)]]\n" + text
        }.joined(separator: "\n\n")
    }
    static func addPages(_ text: String, pages: [(Int, String)]) -> String {
        func squash(_ value: String) -> String { value.lowercased().replacingOccurrences(of: "[^0-9a-z㐀-鿿]", with: "", options: .regularExpression) }
        let flat = pages.map { ($0.0, squash($0.1)) }; guard !flat.isEmpty else { return text }
        var out: [String] = [], current: Int?, k = 0, hits = 0
        for raw in text.components(separatedBy: "\n\n") {
            let block = raw.trimmingCharacters(in: .whitespacesAndNewlines); if block.isEmpty { continue }
            if !block.hasPrefix("#") {
                let key = String(squash(block).prefix(40))
                if key.count >= 25 {
                    for j in k..<min(flat.count, k + 4) where flat[j].1.contains(key) || flat[j].1.contains(String(key.prefix(25))) { k = j; hits += 1; break }
                }
                if flat[k].0 != current { current = flat[k].0; out.append("[[p.\(flat[k].0)]]") }
            }
            out.append(block)
        }
        return hits >= 3 ? out.joined(separator: "\n\n") : text
    }
}
