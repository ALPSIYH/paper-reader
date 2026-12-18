import Foundation

/// 部分旧版本在重新生成译文时没有跟着移动笔记。只用本机同篇旧稿和唯一的、
/// 全段逐字一致的英文定位中文段。保留用户的原引文，绝不猜测新译文里的高亮范围。
struct AnchorHistory {
    let current: ReaderDraft
    let earlier: [ReaderDraft]

    static func localFile(_ file: URL, within root: URL) -> Bool {
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        guard file.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(base + "/"),
              CoreSync.stamp(file.path) != nil,
              let v = try? file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
        else { return false }
        return v.isSymbolicLink != true && v.isRegularFile == true
    }

    /// 只查 imports 内本篇的 .reader-backup-<毫秒>，不枚举用户的外部文献目录。
    static func load(_ root: URL, doc: String, names: [String], hash: String) -> AnchorHistory? {
        guard !doc.isEmpty, !doc.contains("/") else { return nil }
        let dir = root.appendingPathComponent("imports", isDirectory: true)
        let active = dir.appendingPathComponent(doc + ".md")
        let prefix = active.lastPathComponent + ".reader-backup-"
        let versions = names.filter { name in
            let stamp = name.dropFirst(prefix.count)
            return name.hasPrefix(prefix) && stamp.count == 13 && stamp.allSatisfy { $0.isASCII && $0.isNumber }
        }
        guard !versions.isEmpty, localFile(active, within: root),
              let text = try? DocsPy.readTextFile(active.path), DocsPy.sha1Hex(text) == hash,
              let meta = DocsMD.frontMatter(text), meta["library_source"] == "bilingual",
              let paper = meta["library_id"], !paper.isEmpty else { return nil }
        var older: [ReaderDraft] = []
        for name in versions {
            let file = dir.appendingPathComponent(name)
            guard localFile(file, within: root), let previous = try? DocsPy.readTextFile(file.path) else { return nil }
            guard !DocsPy.same(text, previous), let old = DocsMD.frontMatter(previous),
                  old["library_source"] == "bilingual", old["library_id"] == paper else { continue }
            older.append(ReaderDraft(previous))
        }
        return older.isEmpty ? nil : AnchorHistory(current: ReaderDraft(text), earlier: older)
    }

    /// 同一段英文必须在两版中都只出现一次。成对关系只接受英文紧接中文，
    /// 中间可有「中文」等标记。重复段落、相互矛盾的旧稿、仍能找到的引文均不动。
    func locate(_ b: Int, quote: String) -> Int? {
        guard b >= 0, !DocsPy.strip(quote).isEmpty, NotesRemap.isChinese(quote),
              current.nearest(quote, to: min(b, current.total)) == nil else { return nil }
        var target: Int?
        for old in earlier {
            guard old.std.indices.contains(b), old.block(of: quote, in: b..<(b + 1)) == b else { continue }
            guard old.std[b].0 == "p", NotesRemap.isChinese(old.std[b].1),
                  old.block(of: quote, in: 0..<b) == nil, old.block(of: quote, in: (b+1)..<old.total) == nil,
                  let e = NotesRemap.partner(old.std, b), e < b, old.std[e].0 == "p",
                  old.std[e].1.filter({ $0.isASCII && $0.isLetter }).count >= 32 else { return nil }
            let source = old.std[e].1
            let same: ((String, String)) -> Bool = { $0.0 == "p" && DocsPy.same($0.1, source) }
            let hits = current.std.indices.filter { same(current.std[$0]) }
            guard hits.count == 1, old.std.filter(same).count == 1, let english = hits.first else { return nil }
            var zh = english + 1
            while zh < current.total, NotesRemap.isMarker(current.std[zh].1) { zh += 1 }
            guard zh < current.total, current.std[zh].0 == "p", NotesRemap.isChinese(current.std[zh].1),
                  NotesRemap.partner(current.std, zh) == english, target == nil || target == zh else { return nil }
            target = zh
        }
        return target
    }
}
