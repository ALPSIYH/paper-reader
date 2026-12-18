import Foundation

// 文字一律按 UTF-8 字节比较。Swift 的 String 把「é」的两种写法当成相等，而条文 4.4 规定文字不做归一化、比较时比字节；
// 用 String 自己的 == 或拿它当字典的键，会把两个不同的键并成一个。
enum SyncBytes {
    static func compare(_ a: String, _ b: String) -> Int {
        var a = a, b = b
        return a.withUTF8 { x in
            b.withUTF8 { y in
                let n = min(x.count, y.count)
                if n > 0 {
                    let r = memcmp(x.baseAddress!, y.baseAddress!, n)
                    if r != 0 { return Int(r) }
                }
                return x.count - y.count
            }
        }
    }
    static func same(_ a: String, _ b: String) -> Bool { compare(a, b) == 0 }
    static func less(_ a: String, _ b: String) -> Bool { compare(a, b) < 0 }
    static func hash(_ s: String, into h: inout Hasher) {
        var s = s
        s.withUTF8 { h.combine(bytes: UnsafeRawBufferPointer($0)) }
        h.combine(UInt8(0xFF))      // 分隔：UTF-8 里不会出现这个字节
    }
}

// 当字典或集合的键用的文字，按字节比
struct ByteKey: Hashable, Comparable {
    let s: String
    init(_ s: String) { self.s = s }
    static func == (a: ByteKey, b: ByteKey) -> Bool { SyncBytes.same(a.s, b.s) }
    static func < (a: ByteKey, b: ByteKey) -> Bool { SyncBytes.less(a.s, b.s) }
    func hash(into h: inout Hasher) { SyncBytes.hash(s, into: &h) }
}
