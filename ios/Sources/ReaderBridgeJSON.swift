import Foundation

/// WebKit object replies used by the selection and paragraph bridge. JavaScript
/// null arrives as NSNull; JSONSerialization throws an Objective-C exception for
/// scalar top-level values, which Swift try? cannot catch. Validate before encoding.
enum ReaderBridgeJSON {
    static func decodeObject<T: Decodable>(_ value: Any?, as type: T.Type) -> T? {
        guard let object = value as? [String: Any],
              JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
