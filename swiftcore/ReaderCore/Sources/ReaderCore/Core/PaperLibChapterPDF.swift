import Foundation
import PDFKit

// 从一本书的 PDF 里取出连着的几页，另存成一个 PDF（K3）。页码从 1 数，两头都算。
enum PLChapterPDF {
    static func slice(_ path: String, from: Int, to: Int, out: String) -> Bool {
        guard let doc = PDFDocument(url: URL(fileURLWithPath: path)), from >= 1, to >= from, from <= doc.pageCount else { return false }
        let part = PDFDocument()
        for i in (from - 1)..<min(to, doc.pageCount) {
            guard let page = doc.page(at: i), let copy = page.copy() as? PDFPage else { return false }
            part.insert(copy, at: part.pageCount)
        }
        let tmp = out + ".\(getpid()).tmp"
        guard part.pageCount > 0, part.write(to: URL(fileURLWithPath: tmp)) else { try? FileManager.default.removeItem(atPath: tmp); return false }
        if rename(tmp, out) != 0 { try? FileManager.default.removeItem(atPath: tmp); return false }
        return true
    }
}
