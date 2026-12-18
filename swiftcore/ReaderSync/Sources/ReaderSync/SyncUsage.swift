import Foundation

/// 用量（条文 5.6）。键里有设备编号，各写各的，合并取大；这里是换编号、还原与显示时的算法。
public enum SyncUsage {
    /// `<设备编号>/<日或月>/<种类>`
    public struct Key: Equatable, Sendable {
        public let device: String, day: String, kind: String
        public init?(_ k: String) {
            let (d, rest) = SyncKey.cut(k, "/")
            guard let rest else { return nil }
            let (day, kind) = SyncKey.cut(rest, "/")
            guard let kind, !d.isEmpty, !day.isEmpty, !kind.isEmpty else { return nil }
            self.device = d; self.day = day; self.kind = kind
        }
    }
    public static func key(device: String, day: String, kind: String) -> SyncKey { SyncKey("usage", "\(device)/\(day)/\(kind)", "n") }

    /// 写进记录的数：本机累计减去换编号时已由旧编号写出的基数
    public static func outgoing(local: Int64, base: Int64) -> Int64 { max(0, local - base) }
    /// 库被还原后，本机累计补到多少再接着算；不补的话新用量会被取大挡住
    public static func restored(local: Int64, written: Int64, base: Int64) -> Int64 { max(local, written + base) }
    /// 显示的合计。`others` 是别的设备（含本机旧编号）的数
    public static func shown(local: Int64, base: Int64, others: [Int64]) -> Int64 { local - base + others.reduce(0, +) }
    /// 某一条算不算在这个月里：手机的历史只有月合计，日期一段写 `YYYY-MM`
    public static func covers(day: String, month: String) -> Bool { SyncBytes.same(day, month) || day.utf8.starts(with: (month + "-").utf8) }
}
