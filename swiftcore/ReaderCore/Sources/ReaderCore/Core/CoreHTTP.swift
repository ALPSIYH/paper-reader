import Foundation

// 接口回给界面的错误：状态码、给人看的话、附加字段。照 Python 服务的 ApiError，回应是 {"error": 话, 附加字段…}
public struct ApiError: Error {
    public let status: Int, message: String, extra: [String: Any]
    public init(_ status: Int, _ message: String, _ extra: [String: Any] = [:]) { self.status = status; self.message = message; self.extra = extra }
    public var response: BackendResponse { .json(status, extra.merging(["error": message]) { _, new in new }) }
}

public extension BackendRequest {
    // 请求内容当成 JSON 对象；没有内容时是空对象。错误的话和服务一样
    func jsonObject() throws -> [String: Any] {
        guard let b = body, !b.isEmpty else { return [:] }
        guard let v = try? JSONSerialization.jsonObject(with: b, options: [.fragmentsAllowed]) else { throw ApiError(400, "请求内容不是有效的 JSON") }
        guard let o = v as? [String: Any] else { throw ApiError(400, "请求内容必须是 JSON 对象") }
        return o
    }
}

public enum CoreTime {
    // 照 Python 的 now_iso()：本地时间、带时区、到秒，例如 2026-12-03T16:40:02+08:00
    public static func nowISO(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ssxxx"
        return f.string(from: date)
    }
}

// JSON 里区分真假值和数字（Foundation 解析出来的都是 NSNumber）
public enum JSONKind {
    public static func isBool(_ v: Any?) -> Bool { (v as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false }
    public static func isNull(_ v: Any?) -> Bool { v == nil || v is NSNull }
    // 整数（不是真假值、不是小数）
    public static func int(_ v: Any?) -> Int? {
        guard let n = v as? NSNumber, !isBool(n), !CFNumberIsFloatType(n) else { return nil }
        return n.intValue
    }
}
