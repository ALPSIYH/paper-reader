import Foundation
import PDFKit
import Vision
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

enum ReaderOCRProof {
    static func alnum(_ text: String) -> [Unicode.Scalar] {
        text.decomposedStringWithCompatibilityMapping.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
    }
    /// SequenceMatcher(None, A, B, autojunk=False): longest contiguous matching
    /// blocks recursively partition the inputs, exactly as desktop pdf_ocr.py.
    static func similarity(_ first: String, _ second: String) -> Double {
        let a = alnum(first), b = alnum(second)
        if a.isEmpty && b.isEmpty { return 1 }
        var positions: [Unicode.Scalar: [Int]] = [:]
        for (j, c) in b.enumerated() { positions[c, default: []].append(j) }
        var pending = [(0, a.count, 0, b.count)], total = 0
        while let (alo, ahi, blo, bhi) = pending.popLast() {
            var bestI = alo, bestJ = blo, best = 0, previous: [Int: Int] = [:]
            for i in alo..<ahi {
                var current: [Int: Int] = [:]
                for j in positions[a[i]] ?? [] where j >= blo && j < bhi {
                    let size = (previous[j - 1] ?? 0) + 1; current[j] = size
                    if size > best { bestI = i - size + 1; bestJ = j - size + 1; best = size }
                }
                previous = current
            }
            if best > 0 {
                total += best
                if alo < bestI && blo < bestJ { pending.append((alo, bestI, blo, bestJ)) }
                if bestI + best < ahi && bestJ + best < bhi { pending.append((bestI + best, ahi, bestJ + best, bhi)) }
            }
        }
        return 2 * Double(total) / Double(a.count + b.count)
    }
    static func numbers(_ text: String) -> Set<String> {
        let ns = text as NSString
        return Set(ReaderDigestService.matches("\\d+(?:[.,]\\d+)*", text).map { ns.substring(with: $0.range).replacingOccurrences(of: ",", with: "") })
    }
    static func rejection(primary: String, secondary: String, output: String) -> String? {
        guard !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "没有结果" }
        if max(similarity(primary, output), secondary.isEmpty ? 0 : similarity(secondary, output)) < 0.9 { return "改动太大" }
        let a = alnum(primary).count, b = secondary.isEmpty ? a : alnum(secondary).count, n = alnum(output).count
        if Double(n) > Double(max(a, b)) * 1.08 + 6 || Double(n) < Double(min(a, b)) * 0.92 - 6 { return "长度和两种读法都差太多" }
        let first = numbers(primary), second = numbers(secondary), out = numbers(output)
        if !out.isSubset(of: first.union(second)) { return "出现了两种读法都没有的数字" }
        if !first.intersection(second).isSubset(of: out) { return "少了两种读法都有的数字" }
        return nil
    }
}

struct ReaderOCRService {
    let client: DeepSeekClient
    let files = FileWork()
    let root: URL
    init(client: DeepSeekClient = DeepSeekClient(), root: URL = ReaderPaths.support.appendingPathComponent("OCR", isDirectory: true)) {
        self.client = client; self.root = root
    }
    func recognize(paper: PreparedPaper, progress: @escaping ReaderDigestService.Progress = { _, _ in }) async throws -> URL {
        guard let pdfURL = paper.pdf else { throw ReaderError.message("没有 PDF") }
        let sourceHash = try await PDFHashCache.shared.sha256(pdfURL)
        let destination = root.appendingPathComponent(sourceHash + ".json")
        #if READER_APP && canImport(ReaderCore)
        if client.usesCommonCore {
            let (updates, writer) = AsyncStream.makeStream(of: (Double, String).self)
            let display = Task {
                for await (fraction, label) in updates { await progress(fraction, label) }
            }
            do {
                let data = try await MobileIntelligence.kernel().recognize(pdfURL, expectedHash: sourceHash,
                    usage: { [client] receipt in try await client.accountPDF(receipt) }) { stage, index, total in
                        let label = stage == "proof" ? "核对文字" : "识别文字"
                        writer.yield((Double(index) / Double(max(1, total)), "\(label) · 第 \(index + 1) / \(total) 页"))
                    }
                writer.finish()
                await display.value
                try Task.checkCancellation()
                try await files.run {
                    try ReaderPaths.create(root)
                    try data.write(to: destination, options: .atomic)
                }
            } catch {
                writer.finish()
                await display.value
                throw error
            }
            await progress(1, "文字已识别")
            return destination
        }
        #endif
        let checkpoint = root.appendingPathComponent(sourceHash + ".checkpoint.json")
        let pages = try await files.run { () throws -> Int in
            guard let pdf = PDFDocument(url: pdfURL), !pdf.isLocked else { throw ReaderError.message("无法打开 PDF，文件可能损坏或受密码保护") }
            return pdf.pageCount
        }
        var records: [[String: String]] = try await files.run {
            guard FileManager.default.fileExists(atPath: checkpoint.path) else { return [] }
            return try JSONDecoder().decode([[String: String]].self, from: Data(contentsOf: checkpoint))
        }
        let prompts = try ReaderServicePrompts()
        for index in 0..<pages {
            try Task.checkCancellation()
            if records.contains(where: { $0["page"] == String(index + 1) }) { continue }
            await progress(Double(index) / Double(max(1, pages)), "识别文字 · 第 \(index + 1) / \(pages) 页")
            let input = try await files.run { () throws -> (Data, String) in
                guard let doc = PDFDocument(url: pdfURL), let page = doc.page(at: index), let copied = page.copy() as? PDFPage else { throw ReaderError.message("无法读取 PDF 第 \(index + 1) 页") }
                let single = PDFDocument(); single.insert(copied, at: 0)
                guard let data = single.dataRepresentation() else { throw ReaderError.message("无法导出 PDF 第 \(index + 1) 页") }
                let bounds = page.bounds(for: .mediaBox)
                let thumbnail = page.thumbnail(of: CGSize(width: bounds.width * 2, height: bounds.height * 2), for: .mediaBox)
                #if canImport(UIKit)
                let image = thumbnail.cgImage
                #else
                let image = thumbnail.cgImage(forProposedRect: nil, context: nil, hints: nil)
                #endif
                guard let image else { throw ReaderError.message("无法绘制 PDF 第 \(index + 1) 页") }
                let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate
                request.usesLanguageCorrection = true; request.recognitionLanguages = ["en-US", "zh-Hans", "zh-Hant"]
                request.minimumTextHeight = 0
                try VNImageRequestHandler(cgImage: image).perform([request])
                let local = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
                return (data, local)
            }
            let primary = try await client.recognizePDFPage(input.0)
            let user = try JSONSerialization.data(withJSONObject: ["blocks": [["id": String(index + 1), "a": primary, "b": input.1]]])
            let proofData = try await client.chatJSON(system: prompts.text("PROOF_SYSTEM"), user: String(decoding: user, as: UTF8.self), maxTokens: 12000)
            let object = try JSONSerialization.jsonObject(with: proofData) as? [String: Any]
            let proof = (object?["blocks"] as? [[String: Any]])?.first { $0["id"] as? String == String(index + 1) }
            let candidate = proof?["text"] as? String ?? "", status = proof?["status"] as? String ?? ""
            if status == "garbled" { throw ReaderError.message("第 \(index + 1) 页识别文字读不通，请核对原 PDF 后重试") }
            let why = ReaderOCRProof.rejection(primary: primary, secondary: input.1, output: candidate)
            var record = ["page": String(index + 1), "text": why == nil ? candidate : primary,
                "primary": primary, "secondary": input.1, "source": "DeepSeek OCR + Vision", "proof": why == nil ? "proof" : "primary"]
            if let why { record["warning"] = "第 \(index + 1) 页校对结果未采用：\(why)；保留主引擎文字" }
            records.append(record)
            let snapshot = records
            try await files.run { try ReaderPaths.create(checkpoint.deletingLastPathComponent()); try JSONEncoder().encode(snapshot).write(to: checkpoint, options: .atomic) }
        }
        guard records.count == pages else { throw ReaderError.message("文字识别未覆盖全部页面") }
        let sorted = records.sorted { Int($0["page"] ?? "0")! < Int($1["page"] ?? "0")! }
        let data = try JSONSerialization.data(withJSONObject: ["version": 1, "sourceHash": sourceHash, "complete": true, "pageCount": pages, "pages": sorted], options: [.sortedKeys])
        try await files.run { try data.write(to: destination, options: .atomic) }
        await progress(1, "文字已识别"); return destination
    }
}
