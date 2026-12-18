import SwiftUI

// 问 AI 的回答按 Markdown 显示（D66）：标题、列表、引用、代码、表格、图片、分隔线；行内的粗体、斜体、代码、链接。
// 回答是一边生成一边显示的，每来几个字就重排一次：只做按行切块，不做完整的 Markdown 解析（回答不长，够用，也不会卡）。
struct AnswerView: View {
    let text: String
    var size: Double = 13
    var selectable = true          // 可选中文字时，链接的点击不经过 openURL；要自己处理链接的地方（集合的说明）关掉
    var page = false               // 主题页、项目页的正文：全部无衬线，标题、行距、块距按整页阅读定
    var sup = false                // 综述里的出处编号排成小号上标
    private func headSize(_ level: Int) -> Double { page ? (level <= 1 ? size + 4.5 : level == 2 ? size + 0.5 : size) : size + (level <= 1 ? 3 : level == 2 ? 2 : 1) }
    private func styled(_ s: String, _ size: Double, _ weight: NSFont.Weight = .regular) -> AttributedString {
        var a = Typo.mix(Self.inline(s), size: size, weight: weight, sans: page)
        guard sup else { return a }
        for run in a.runs where run.link?.host == "reader.invalid" && run.link?.path.hasPrefix("/source/") == true {
            a[run.range].font = .system(size: max(12, size * 0.88), weight: .medium)
            a[run.range].baselineOffset = size * 0.18
            a[run.range].foregroundColor = LibraryStyle.accent
        }
        return a
    }

    enum Piece: Hashable {
        case para(String)
        case heading(Int, String)
        case item(mark: String, depth: Int, text: String)
        case quote(String)
        case code(String)
        case table(String)
        case image(alt: String, url: String)
        case rule
    }

    var body: some View {
        let pieces = Self.split(text)
        VStack(alignment: .leading, spacing: page ? 12 : 7) {
            ForEach(Array(pieces.enumerated()), id: \.offset) { _, p in view(p) }
        }
    }

    @ViewBuilder func view(_ p: Piece) -> some View {
        switch p {
        case .para(let s): line(s)
        case .heading(let level, let s):
            if page {
                Text(styled(s, headSize(level), .semibold)).font(.system(size: headSize(level), weight: .semibold)).lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true).padding(.top, level <= 1 ? 0 : 8).padding(.bottom, level <= 1 ? 2 : -6)
            } else {
                Text(Typo.mix(Self.inline(s), size: headSize(level), weight: .semibold)).font(.reading(headSize(level)))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true).padding(.top, 3)
            }
        case .item(let mark, let depth, let s):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(mark).font(.system(size: size - 1)).monospacedDigit().foregroundStyle(.secondary).frame(minWidth: 12, alignment: .trailing)
                line(s)
            }
            .padding(.leading, CGFloat(depth) * 14)
        case .quote(let s):
            line(s).foregroundStyle(.secondary).padding(.leading, 10)
                .overlay(alignment: .leading) { Rectangle().fill(.quaternary).frame(width: 2.5) }
        case .code(let s):
            ScrollView(.horizontal) {
                Text(s).font(.system(size: size - 1.5, design: .monospaced)).textSelection(.enabled).fixedSize().padding(8)
            }
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
        case .table(let s): TableBlock(markdown: s, fontSize: size + 2, cellMax: page ? 220 : 150)
        case .image(let alt, let url): picture(alt, url)
        case .rule: Divider().padding(.vertical, 2)
        }
    }

    @ViewBuilder func line(_ s: String) -> some View {
        let t = page ? Text(styled(s, size)).font(.system(size: size)).lineSpacing(size * 0.48) : Text(Typo.mix(Self.inline(s), size: size)).font(.reading(size)).lineSpacing(4)
        if selectable { t.textSelection(.enabled).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading) }
        else { t.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading) }
    }

    // 外部图片由用户主动打开，避免阅读问答时自动请求第三方网址。
    @ViewBuilder func picture(_ alt: String, _ url: String) -> some View {
        if let u = URL(string: url), u.scheme?.lowercased() == "https",
           let host = u.host, !host.isEmpty, u.user == nil, u.password == nil {
            VStack(alignment: .leading, spacing: 3) {
                Link(destination: u) {
                    Label("在浏览器中查看图片 · " + host, systemImage: "photo")
                }
                if !alt.isEmpty { Text(alt).font(.footnote).foregroundStyle(.secondary) }
            }
        } else {
            Text(alt.isEmpty ? "图片链接不可用" : alt)
        }
    }

    // ----- 切块 -----
    private static let imageLine = try! NSRegularExpression(pattern: #"^!\[([^\]]*)\]\((\S+?)(?:\s+"[^"]*")?\)$"#)
    private static let numbered = try! NSRegularExpression(pattern: #"^(\d{1,3})[.)]\s+(.*)$"#)

    static func split(_ text: String) -> [Piece] {
        var out: [Piece] = [], para: [String] = [], table: [String] = [], quote: [String] = []
        var code: [String]? = nil
        func flush() {
            if !para.isEmpty { out.append(.para(para.joined(separator: "\n"))); para = [] }
            if !table.isEmpty { out.append(table.count >= 2 ? .table(table.joined(separator: "\n")) : .para(table.joined(separator: "\n"))); table = [] }
            if !quote.isEmpty { out.append(.quote(quote.joined(separator: "\n"))); quote = [] }
        }
        for raw in text.components(separatedBy: "\n") {
            let t = raw.trimmingCharacters(in: .whitespaces)
            if code != nil {
                if t.hasPrefix("```") { out.append(.code(code!.joined(separator: "\n"))); code = nil } else { code!.append(raw) }
                continue
            }
            if t.hasPrefix("```") { flush(); code = []; continue }
            if t.isEmpty { flush(); continue }
            if t.hasPrefix("|") { if table.isEmpty { flush() }; table.append(t); continue }
            if !table.isEmpty { flush() }
            if t.hasPrefix(">") { if quote.isEmpty { flush() }; quote.append(String(t.dropFirst()).trimmingCharacters(in: .whitespaces)); continue }
            if !quote.isEmpty { flush() }
            let ns = t as NSString, all = NSRange(location: 0, length: ns.length)
            if let m = imageLine.firstMatch(in: t, range: all) { flush(); out.append(.image(alt: ns.substring(with: m.range(at: 1)), url: ns.substring(with: m.range(at: 2)))); continue }
            if t.hasPrefix("#") {
                let level = t.prefix { $0 == "#" }.count
                let rest = t.dropFirst(level)
                if level <= 6, rest.first == " " { flush(); out.append(.heading(level, rest.trimmingCharacters(in: .whitespaces))); continue }
            }
            if t.count >= 3, t.allSatisfy({ $0 == "-" || $0 == " " }) || t.allSatisfy({ $0 == "*" || $0 == " " }) || t.allSatisfy({ $0 == "_" }) { flush(); out.append(.rule); continue }
            let depth = min(4, raw.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) } / 2)
            if t.count > 2, "-*+•".contains(t.first!), t.dropFirst().first == " " {
                flush(); out.append(.item(mark: "•", depth: depth, text: String(t.dropFirst(2)).trimmingCharacters(in: .whitespaces))); continue
            }
            if let m = numbered.firstMatch(in: t, range: all) {
                flush(); out.append(.item(mark: ns.substring(with: m.range(at: 1)) + ".", depth: depth, text: ns.substring(with: m.range(at: 2)))); continue
            }
            para.append(t)
        }
        if let c = code { out.append(.code(c.joined(separator: "\n"))) }      // 还在生成、代码块没收尾
        flush()
        return out
    }

    // ----- 行内：`代码`、**粗体**、*斜体*、[标题](网址)、直接写出来的网址 -----
    private static let token = try! NSRegularExpression(pattern:
        #"`([^`\n]+)`|\*\*([^*\n]+?)\*\*|(?<![*A-Za-z0-9])\*([^*\s][^*\n]*?)\*(?![*A-Za-z0-9])|!?\[([^\]\n]+)\]\((https?://[^\s)]+)\)|(https?://[^\s<>"）】」，。；、]+)"#)

    static func inline(_ s: String) -> AttributedString {
        let ns = s as NSString
        var out = AttributedString(), at = 0
        for m in token.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out.append(AttributedString(ns.substring(with: NSRange(location: at, length: m.range.location - at))))
            var end = m.range.location + m.range.length
            if m.range(at: 1).location != NSNotFound {
                var a = AttributedString(ns.substring(with: m.range(at: 1))); a.inlinePresentationIntent = .code; out.append(a)
            } else if m.range(at: 2).location != NSNotFound {
                var a = inline(ns.substring(with: m.range(at: 2))); a.inlinePresentationIntent = .stronglyEmphasized; out.append(a)
            } else if m.range(at: 3).location != NSNotFound {
                var a = AttributedString(ns.substring(with: m.range(at: 3))); a.inlinePresentationIntent = .emphasized; out.append(a)
            } else if m.range(at: 4).location != NSNotFound {
                var a = AttributedString(ns.substring(with: m.range(at: 4))); a.link = URL(string: ns.substring(with: m.range(at: 5))); out.append(a)
            } else {
                var u = ns.substring(with: m.range(at: 6))
                while let c = u.last, ".,;:)".contains(c) { u.removeLast() }
                var a = AttributedString(u); a.link = URL(string: u); out.append(a)
                end = m.range.location + (u as NSString).length
            }
            at = end
        }
        out.append(AttributedString(ns.substring(from: at)))
        return out
    }
}
