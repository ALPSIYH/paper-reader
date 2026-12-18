import CryptoKit
import Foundation

/// 各种标识（条文 3.1、3.4 的 draft、3.6、4.3）
public enum SyncID {
    /// 文献的四种 uid
    public enum Kind: String, Sendable { case paper, pdf, coll, text }
    static let pdfLength = 32

    public static func kind(_ uid: String) -> Kind? {
        let (head, rest) = SyncKey.cut(uid, ":")
        return rest == nil ? nil : Kind(rawValue: head)
    }
    /// 书库文件夹名先转成 NFC：同一个带音标的名字，两端从文件系统取到的写法可能不同，照原样用会成为两个 uid
    public static func paper(_ folder: String) -> String { "paper:" + folder.precomposedStringWithCanonicalMapping }
    /// 传入整份 PDF 的 SHA-256（十六进制全长）
    public static func pdf(sha256 hex: String) -> String { "pdf:" + hex.lowercased().prefix(pdfLength) }
    public static func collection(_ listID: String) -> String { "coll:" + listID }
    /// 没有 PDF 的稿件：首次登记时的文字。换行先统一，同一份文字在不同系统上存过也得到同一个值
    public static func text(_ s: String) -> String {
        var out: [UInt8] = []
        var afterCR = false
        for c in s.utf8 {
            if c == 0x0A && afterCR { afterCR = false; continue }
            afterCR = c == 0x0D
            out.append(afterCR ? 0x0A : c)
        }
        return "text:" + hex(out, 32)
    }
    /// 作目录名用
    public static func directoryName(_ uid: String) -> String { uid.replacingOccurrences(of: ":", with: "-") }

    /// 整个文件的 SHA-256。分块读：PDF 可能上百 MB。文件须已在本机，这里不管下载
    public static func sha256(of file: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: file)
        defer { try? h.close() }
        var sum = SHA256()
        while let part = try h.read(upToCount: 1 << 20), !part.isEmpty { sum.update(data: part) }
        return hex(sum.finalize())
    }

    // ---------- 条目编号 ----------
    /// 手机旧 UUID 换成的编号，结果固定，重复换得到同一个
    public static func note(uuid: String) -> String { "n_" + derived("note", uuid, 16) }
    public static func list(uuid: String) -> String { "pl_" + derived("list", uuid, 10) }
    public static func turn(uuid: String) -> String { "t_" + derived("ask", uuid, 16) }
    private static func derived(_ name: String, _ uuid: String, _ n: Int) -> String { hex(Array((name + "|" + uuid.lowercased()).utf8), n) }

    public static func newNote() -> String { "n_" + random(16) }
    public static func newList() -> String { "pl_" + random(10) }
    public static func newTurn() -> String { "t_" + random(16) }
    public static func newLog() -> String { "lg_" + random(12) }
    public enum Platform: String, Sendable { case mac, ios }
    public static func newDevice(_ p: Platform) -> String { p.rawValue + random(12) }

    /// 自定列：由列名算出，两端各建同名列会合成一列
    public static func column(_ name: String) -> String { "c_" + hex(Array(name.utf8), 12) }
    /// 没有编号的旧研究记录；`same` 是同日期同文字里的第几条，从 0 起
    public static func oldLog(list: String, date: String, text: String, same: Int) -> String { "lg_" + hex(Array("\(list)|\(date)|\(text)|\(same)".utf8), 12) }
    /// 自定列的问题的指纹，格子里的 `qh`
    public static func question(_ s: String) -> String { hex(Array(s.utf8), 16) }

    // ---------- 阅读稿版本 ----------
    /// 输入是标准切段得到的各块（条文 3.4）。用去掉空白后的长度而不用文字：电脑读入时繁体转简体，手机不转，逐字转换后长度不变
    public static func draft(_ blocks: [(kind: String, text: String)]) -> String {
        hex(Array(blocks.map { b in "\(b.kind):\(b.text.unicodeScalars.reduce(0) { $0 + (isSpace($1) ? 0 : $1.value > 0xFFFF ? 2 : 1) })" }.joined(separator: "\n").utf8), 16)
    }
    // 两端切段时各自去掉的空白不完全相同（电脑照 Python，手机照 JavaScript），这里取两边的并集，谁先去掉了哪一种都不影响长度
    static func isSpace(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x09...0x0D, 0x1C...0x1F, 0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF: return true
        default: return false
        }
    }

    // ---------- 摘要 ----------
    private static func hex(_ b: [UInt8], _ n: Int) -> String { String(hex(SHA256.hash(data: b)).prefix(n)) }
    private static func hex(_ d: SHA256.Digest) -> String { d.map { String(format: "%02x", $0) }.joined() }
    private static func random(_ n: Int) -> String {
        var g = SystemRandomNumberGenerator()
        return String((0..<n).map { _ in "0123456789abcdef".randomElement(using: &g)! })
    }
}
