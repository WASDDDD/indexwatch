import Foundation

/// Thin, defensive wrappers around the hotd0g shim's NSDictionary-returning C API.
enum Shim {
    static func dict(_ any: Any?) -> [String: Any] {
        guard let d = any as? [AnyHashable: Any] else { return [:] }
        var out: [String: Any] = [:]
        out.reserveCapacity(d.count)
        for (k, v) in d { out[String(describing: k)] = v }
        return out
    }

    static func sub(_ d: [String: Any], _ key: String) -> [String: Any] {
        guard let nested = d[key] else { return [:] }
        return dict(nested)
    }

    static func str(_ d: [String: Any], _ key: String) -> String {
        if let s = d[key] as? String { return s }
        if let n = d[key] as? NSNumber { return n.stringValue }
        return ""
    }

    static func bool(_ d: [String: Any], _ key: String) -> Bool {
        if let n = d[key] as? NSNumber { return n.boolValue }
        if let s = d[key] as? String { return s == "1" || s.lowercased() == "true" }
        return false
    }

    static func double(_ d: [String: Any], _ key: String) -> Double? {
        if let n = d[key] as? NSNumber { return n.doubleValue }
        if let s = d[key] as? String { return Double(s) }
        return nil
    }

    static func int(_ d: [String: Any], _ key: String) -> Int? {
        guard let v = double(d, key) else { return nil }
        return Int(v)
    }

    static func entries(_ d: [String: Any]) -> [[String: Any]] {
        guard let arr = d["entries"] as? [Any] else { return [] }
        return arr.map { dict($0) }
    }

    /// Run blocking shim / filesystem work off the main actor.
    static func async<T>(_ work: @escaping () -> T) async -> T {
        await withCheckedContinuation { (cont: CheckedContinuation<T, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: work())
            }
        }
    }
}
