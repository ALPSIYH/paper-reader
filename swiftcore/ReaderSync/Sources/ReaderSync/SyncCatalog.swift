import Foundation

/// 合并的五种规则（条文 2.1、5.2 至 5.6）
enum SyncRule: Sendable {
    case newest     // 取新
    case bounded    // 带界
    case epoch      // 纪元
    case union      // 并集
    case largest    // 取大
}

/// 值里一个子字段的类型
indirect enum SyncShape: Sendable {
    case int, time, count, percent, bit, text, scalar, stamp, ranges
    case word([String])
    case list(SyncShape)
    case pair(SyncShape, SyncShape)
    case object([SyncPart])

    func accepts(_ v: SyncJSON) -> Bool {
        switch self {
        case .int: return v.int != nil
        case .time, .count: return v.int.map { $0 >= 0 && $0 <= SyncCodec.maxInteger } ?? false
        case .percent: return v.int.map { $0 >= 0 && $0 <= 100 } ?? false
        case .bit: return v.int == 0 || v.int == 1
        case .text: return v.string != nil
        case .scalar: return v.int != nil || v.string != nil
        case .stamp: return SyncStamp(v).map { $0.t >= 0 && $0.t <= SyncCodec.maxInteger } ?? false
        case .word(let all): return v.string.map { s in all.contains { SyncBytes.same($0, s) } } ?? false
        case .ranges:
            // 要求已经是整理好的样子：单独一条没有经过归并就落库，写法不整齐会使「自己并自己」的结果变样
            guard let a = v.array else { return false }
            var last: Int64 = -2
            for r in a {
                guard let p = r.array, p.count == 2, let x = p[0].int, let y = p[1].int, x >= 0, x <= y, y < SyncCodec.maxInteger, x > last + 1 else { return false }
                last = y
            }
            return true
        case .list(let s): return v.array?.allSatisfy(s.accepts) ?? false
        case .pair(let x, let y): return v.array.map { $0.count == 2 && x.accepts($0[0]) && y.accepts($0[1]) } ?? false
        case .object(let parts): return v.object.map { SyncShape.accepts(parts, $0) } ?? false
        }
    }
    // 多出来的子字段不管（条文 4.5：留着原文）
    static func accepts(_ parts: [SyncPart], _ o: SyncObject) -> Bool {
        parts.allSatisfy { p in o[p.name].map(p.shape.accepts) ?? !p.required }
    }
}
struct SyncPart: Sendable {
    let name: String, shape: SyncShape, required: Bool
}

/// 一个字段的规定：怎样合并、值里有什么、能不能清空、带不带参数
struct SyncField: Sendable {
    var rule: SyncRule = .newest
    var parts: [SyncPart]
    var clearable = false
    var hasParam = false
    /// 落败的文字要存进 sync_lost 的三种（条文 5.8）
    var keepsLoser = false
}

/// 本程序认得的类与字段（条文 2.1、2.2）。做成值而不是写死的判断，是因为程序更新后要发现「认得的变多了」并从头重读（条文 4.5），
/// 测试也要能扮成旧版。
///
/// 「类型不符」的判法：子字段在而类型不对，一律不收；缺子字段，只在合并、投影或标识离不开它时才不收（下面不带问号的），
/// 因为条文 2.2 说「没有的字段不写」。
public struct SyncCatalog: Sendable {
    var classes: [String: [String: SyncField]]

    public static let current = SyncCatalog(classes: table)

    func field(_ key: SyncKey) -> SyncField? {
        // 类与字段名都是小写字母，String 的相等与按字节相等在这里是一回事
        guard let fs = classes[key.c], let spec = fs[key.field] else { return nil }
        if spec.hasParam { return (key.param ?? "").isEmpty ? nil : spec }
        return key.param == nil ? spec : nil
    }
    /// 认得的类与字段，排好序。存进 sync_ctl.known，下次启动时不同就从头重读
    public var known: [String] { classes.flatMap { c, fs in fs.keys.map { c + "." + $0 } }.sorted() }

    func accepts(_ key: SyncKey, _ val: SyncObject) -> Bool {
        guard let spec = field(key) else { return false }
        switch key.c {
        case "member", "log", "col": if key.listID.isEmpty || key.tail.isEmpty { return false }
        case "usage": if SyncUsage.Key(key.k) == nil { return false }
        default: break
        }
        if val["clear"] != nil { return spec.clearable && val.isCleared }
        return SyncShape.accepts(spec.parts, val)
    }

    /// 本机改一项时的新值：认得的子字段全部换成新的，不认得的照原文留着（条文 4.5）。清空只有一种写法，不带别的字段。
    func renew(_ key: SyncKey, from old: SyncObject?, to new: SyncObject) -> SyncObject {
        guard let spec = field(key), let old, !new.isCleared else { return new }
        var out = old.without(spec.parts.map(\.name) + ["clear"])
        for f in new.fields { out[f.key] = f.value }
        return out
    }

    // ---------- 登记表 ----------
    private static func p(_ list: KeyValuePairs<String, SyncShape>) -> [SyncPart] {
        list.map { name, shape in
            name.hasSuffix("?") ? SyncPart(name: String(name.dropLast()), shape: shape, required: false) : SyncPart(name: name, shape: shape, required: true)
        }
    }
    private static func one(_ list: KeyValuePairs<String, SyncShape>, clear: Bool = false, param: Bool = false, keepsLoser: Bool = false) -> SyncField {
        SyncField(parts: p(list), clearable: clear, hasParam: param, keepsLoser: keepsLoser)
    }
    private static let bounded = SyncField(rule: .bounded, parts: p(["on": .bit, "cut": .stamp]))
    private static let gone = one(["on": .bit, "del?": .time])
    private static let anchor = SyncShape.object(p(["b": .count, "q": .text, "t": .text, "draft": .text, "h?": .text, "s?": .count, "e?": .count, "side?": .text]))

    private static let table: [String: [String: SyncField]] = [
        "doc": [
            "info": one(["title": .text, "kind": .text, "created": .time, "doi?": .text, "bytes?": .count]),
            "is": bounded,
            "arch": bounded,
            "voice": one(["voice": .text], param: true),
            "lang": one(["v": .text]),
            "mode": one(["v": .text]),
            "sect": one(["headings?": .list(.text), "levels?": .list(.int), "parts?": .list(.text), "empirical?": .list(.text), "by?": .text, "at?": .time],
                        clear: true, param: true),
            "sedit": one(["e": .list(.pair(.text, .text))], clear: true, param: true),
            "hide": one(["on": .bit]),
            "opened": SyncField(rule: .largest, parts: p(["n": .count])),
            "num": one(["on": .bit], param: true),
        ],
        "read": ["st": SyncField(rule: .epoch, parts: p(["e": .stamp, "s": .word(SyncMerge.readOrder), "p": .percent, "r": .time, "z": .time]))],
        "pos": [
            "last": one(["view": .text], clear: true),
            "text": one(["b": .count, "total?": .count, "draft?": .text, "q?": .text], clear: true),
            "pdf": one(["page": .count, "total?": .count], clear: true),
            "speech": one(["b": .count, "q?": .text, "draft?": .text], clear: true),
        ],
        "heard": ["r": SyncField(rule: .union, parts: p(["ranges": .ranges]), hasParam: true)],
        "flag": ["v": one(["color": .text], clear: true)],
        "rating": ["v": one(["level": .int], clear: true)],
        "note": [
            "made": one(["doc": .text, "kind": .text, "created": .time, "text": .text, "model?": .text, "sec?": .text, "anchor?": anchor]),
            "text": one(["text": .text], keepsLoser: true),
            "at": one(["b": .count, "q": .text, "s?": .count, "e?": .count, "state?": .text], param: true),
            "is": gone,
        ],
        "ask": [
            "made": one(["doc": .text, "created": .time,
                         "q": .object(p(["id": .text, "text": .text, "prefix?": .text, "anchor?": anchor, "sent?": .text])),
                         "a?": .object(p(["id": .text, "text": .text, "stopped?": .bit, "usage?": .text]))]),
            "is": gone,
        ],
        "pdfnote": [
            "made": one(["doc": .text, "page": .count, "rects": .list(.list(.int)), "created": .time, "color?": .text, "text?": .text]),
            "note": one(["text": .text], keepsLoser: true),
            "is": gone,
        ],
        "list": [
            "made": one(["created": .time]),
            "name": one(["name": .text, "group?": .text, "title?": .text, "en?": .text]),
            "pos": one(["p": .int]),
            "is": bounded,
            "kind": one(["v": .text], clear: true),
            "rule": one(["j": .text], clear: true),
            "note": one(["text": .text, "at?": .time], clear: true, keepsLoser: true),
            "attr": one(["j": .text], clear: true, param: true),
            "review": one(["text": .text, "generated_at?": .time, "model?": .text, "options?": .text, "paper_ids?": .text, "sources?": .text, "stats?": .text], clear: true),
        ],
        "member": ["in": one(["on": .bit, "added?": .time]), "pos": one(["p": .int])],
        "pref": ["v": one(["v": .scalar], clear: true)],
        "usage": ["n": SyncField(rule: .largest, parts: p(["n": .count]))],
        "alias": ["to": one(["to": .text])],
        "log": ["made": one(["date": .text, "text": .text]), "is": gone],
        "col": [
            "made": one(["name": .text, "question": .text, "created": .time]),
            "cell": one(["qh": .text, "j": .text], param: true),
            "is": bounded,
        ],
        "feed": ["made": one(["kind": .text, "value": .text, "label?": .text, "created?": .time]), "is": gone],
        "feeditem": [
            "receipt": one(["rows":.count,"at":.time,"actions":.count],param:true),
            "archive": one(["j": .text]),
            "hit": one(["j": .text], param: true),
            "action": one(["j": .text], param: true),
            "cursor": one(["j": .text]),
            "days": one(["j": .text]),
            // 每个命中来源各占一个键，抓取永远不写用户的 state / is。
            "discovery": one(["created": .time, "seen": .time, "title": .text, "doi?": .text, "authors?": .text, "journal?": .text, "year?": .int,
                              "published?": .text, "url?": .text, "abstract?": .text, "title_zh?": .text, "abstract_zh?": .text], param: true),
            "state": one(["state": .text, "at": .time, "title?": .text, "doi?": .text, "authors?": .text, "journal?": .text, "year?": .int, "url?": .text,
                          "sources?": .list(.text)]),
            "is": gone,
        ],
        "svc": ["v": one(["j": .text], clear: true)],
    ]
}
