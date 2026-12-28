import Foundation

/// Safe, deterministic JSON I/O and collision-free `.witness` bundle folder creation.
/// Recursively sanitizes `NaN`/`Inf` (logging a warning instead of silently dropping the file)
/// and omits `nil` optionals / `NSNull` dictionary entries for compatibility with strict JSON readers.
enum SafeJSON {
    enum Error: Swift.Error, LocalizedError {
        case invalidTopLevel
        case encodingFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidTopLevel: "Top-level JSON value must be a dictionary or array."
            case .encodingFailed(let msg): "Failed to encode JSON: \(msg)"
            }
        }
    }

    /// Recursively sanitizes any Foundation/Swift JSON-like value.
    /// - `NaN` / `±Inf` become `0.0` (or `nonFiniteReplacement`) and increment `sanitizedCount`.
    /// - `nil` optionals and `NSNull` inside dictionaries are omitted (unless `keepNulls` is `true`).
    /// - `NSNull` / `nil` inside arrays are omitted when `keepNulls == false`.
    static func sanitize(
        _ value: Any,
        path: String = "$",
        keepNulls: Bool = false,
        nonFiniteReplacement: Double = 0.0,
        sanitizedCount: inout Int
    ) -> Any? {
        // Unwrap Swift Optional<T> boxed inside Any.
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .optional {
            guard let child = mirror.children.first else {
                return keepNulls ? NSNull() : nil
            }
            return sanitize(child.value, path: path, keepNulls: keepNulls, nonFiniteReplacement: nonFiniteReplacement, sanitizedCount: &sanitizedCount)
        }

        if value is NSNull {
            return keepNulls ? NSNull() : nil
        }

        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                if let clean = sanitize(v, path: "\(path).\(k)", keepNulls: keepNulls, nonFiniteReplacement: nonFiniteReplacement, sanitizedCount: &sanitizedCount) {
                    out[k] = clean
                }
            }
            return out
        }

        if let arr = value as? [Any] {
            var out: [Any] = []
            out.reserveCapacity(arr.count)
            for (i, v) in arr.enumerated() {
                if let clean = sanitize(v, path: "\(path)[\(i)]", keepNulls: keepNulls, nonFiniteReplacement: nonFiniteReplacement, sanitizedCount: &sanitizedCount) {
                    out.append(clean)
                }
            }
            return out
        }

        if let s = value as? String { return s }
        // Distinguish CFBoolean from numeric NSNumber (including 0/1) so integers never flip to Bool.
        if type(of: value) == Bool.self, let b = value as? Bool { return b }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return num.boolValue }
            let objCType = String(cString: num.objCType)
            if objCType == "f" || objCType == "d" {
                let d = num.doubleValue
                if !d.isFinite {
                    sanitizedCount += 1
                    AppLogger.warn("json", "sanitized non-finite float (\(d)) at \(path)")
                    return nonFiniteReplacement
                }
                return d
            }
            return num
        }
        if let d = value as? Double {
            if d.isFinite { return d }
            sanitizedCount += 1
            AppLogger.warn("json", "sanitized non-finite Double (\(d)) at \(path)")
            return nonFiniteReplacement
        }
        if let f = value as? Float {
            if f.isFinite { return Double(f) }
            sanitizedCount += 1
            AppLogger.warn("json", "sanitized non-finite Float (\(f)) at \(path)")
            return nonFiniteReplacement
        }
        if let cg = value as? CGFloat {
            let d = Double(cg)
            if d.isFinite { return d }
            sanitizedCount += 1
            AppLogger.warn("json", "sanitized non-finite CGFloat (\(d)) at \(path)")
            return nonFiniteReplacement
        }

        if let url = value as? URL { return url.path }
        if let uuid = value as? UUID { return uuid.uuidString }
        if let date = value as? Date { return isoFormatter.string(from: date) }

        return String(describing: value)
    }

    static func data(
        from object: Any,
        pretty: Bool = true,
        keepNulls: Bool = false,
        nonFiniteReplacement: Double = 0.0
    ) throws -> Data {
        var count = 0
        guard let clean = sanitize(object, keepNulls: keepNulls, nonFiniteReplacement: nonFiniteReplacement, sanitizedCount: &count),
              clean is [String: Any] || clean is [Any],
              JSONSerialization.isValidJSONObject(clean) else {
            throw Error.invalidTopLevel
        }
        var opts: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
        if pretty { opts.insert(.prettyPrinted) }
        return try JSONSerialization.data(withJSONObject: clean, options: opts)
    }

    /// Atomically writes a sanitized dictionary or array to `url` (creating parent directories if needed).
    @discardableResult
    static func write(
        _ object: Any,
        to url: URL,
        pretty: Bool = true,
        keepNulls: Bool = false
    ) -> Bool {
        do {
            try writeThrowing(object, to: url, pretty: pretty, keepNulls: keepNulls)
            return true
        } catch {
            AppLogger.error("json", "write failed for \(url.lastPathComponent): \(error.localizedDescription)")
            return false
        }
    }

    static func writeThrowing(
        _ object: Any,
        to url: URL,
        pretty: Bool = true,
        keepNulls: Bool = false
    ) throws {
        var payload = try data(from: object, pretty: pretty, keepNulls: keepNulls)
        if pretty, payload.last != 0x0A { payload.append(0x0A) }
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try payload.write(to: url, options: .atomic)
    }

    /// Encodes a `Codable` value safely: converts non-finite floats via a sentinel, then sanitizes to `0.0` with a warning.
    static func writeEncodable<T: Encodable>(_ value: T, to url: URL, pretty: Bool = true) throws {
        let sentinel = "__WITNESS_NONFINITE__"
        let enc = JSONEncoder()
        enc.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        enc.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: sentinel,
            negativeInfinity: sentinel,
            nan: sentinel
        )
        let raw = try enc.encode(value)
        let obj = try JSONSerialization.jsonObject(with: raw)
        let cleaned = replaceSentinel(obj, sentinel: sentinel, label: url.lastPathComponent)
        try writeThrowing(cleaned, to: url, pretty: pretty, keepNulls: false)
    }

    /// Converts an `Encodable` value into a sanitized `[String: Any]` dictionary.
    static func dictionary<T: Encodable>(from value: T) -> [String: Any]? {
        let sentinel = "__WITNESS_NONFINITE__"
        let enc = JSONEncoder()
        enc.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: sentinel,
            negativeInfinity: sentinel,
            nan: sentinel
        )
        guard let raw = try? enc.encode(value),
              let obj = try? JSONSerialization.jsonObject(with: raw) else { return nil }
        let cleaned = replaceSentinel(obj, sentinel: sentinel, label: String(describing: T.self))
        var count = 0
        return sanitize(cleaned, sanitizedCount: &count) as? [String: Any]
    }

    private static func replaceSentinel(_ value: Any, sentinel: String, label: String) -> Any {
        if let s = value as? String, s == sentinel {
            AppLogger.warn("json", "sanitized non-finite Encodable float in \(label)")
            return 0.0
        }
        if let d = value as? [String: Any] {
            var out: [String: Any] = [:]
            out.reserveCapacity(d.count)
            for (k, v) in d where !(v is NSNull) {
                out[k] = replaceSentinel(v, sentinel: sentinel, label: label)
            }
            return out
        }
        if let a = value as? [Any] {
            return a.map { replaceSentinel($0, sentinel: sentinel, label: label) }
        }
        return value
    }

    enum DictionaryReadResult {
        case value([String: Any])
        case missing
        case readError(Swift.Error)
        case parseError(Swift.Error?)
    }

    /// Returns `true` when `error` (or an underlying error) indicates a missing file (`ENOENT` / `NSFileReadNoSuchFileError`).
    static func isNoSuchFile(_ error: Swift.Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && (ns.code == NSFileReadNoSuchFileError || ns.code == NSFileNoSuchFileError) {
            return true
        }
        if ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT) {
            return true
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Swift.Error {
            return isNoSuchFile(underlying)
        }
        return false
    }

    /// Reads a JSON object dictionary while distinguishing missing files, read/permission errors, and parse errors.
    static func readDictionaryResult(from url: URL) -> DictionaryReadResult {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            return isNoSuchFile(error) ? .missing : .readError(error)
        }
        do {
            let obj = try JSONSerialization.jsonObject(with: data)
            guard let dict = obj as? [String: Any] else {
                return .parseError(Error.invalidTopLevel)
            }
            return .value(dict)
        } catch {
            return .parseError(error)
        }
    }

    static func readDictionary(from url: URL) -> [String: Any]? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
    }

    static func readDecodable<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: d)
    }

    /// Formats a `Date` as ISO-8601 UTC string.
    static func isoString(_ date: Date = .now) -> String {
        isoFormatter.string(from: date)
    }

    /// Formats a finite `Double` for CSV (replacing NaN/Inf with `0`).
    @inlinable
    static func finite(_ x: Double, fallback: Double = 0.0) -> Double {
        x.isFinite ? x : fallback
    }

    @inlinable
    static func finite(_ x: Float, fallback: Float = 0.0) -> Float {
        x.isFinite ? x : fallback
    }

    /// Creates a collision-free `.witness` folder named `yyyy-MM-dd HH.mm.ss.witness`
    /// (appending `-2`, `-3`, ... on same-second collisions).
    static func createBundleFolder(in root: URL, date: Date = .now) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let stem = bundleDateFormatter.string(from: date)
        var suffix = 1
        while suffix < 10_000 {
            let name = suffix == 1 ? "\(stem).witness" : "\(stem)-\(suffix).witness"
            let candidate = root.appending(path: name, directoryHint: .isDirectory)
            if !fm.fileExists(atPath: candidate.path) {
                do {
                    try fm.createDirectory(at: candidate, withIntermediateDirectories: false)
                    return candidate
                } catch {
                    // Another caller may have raced on the same name; retry next suffix.
                    if !fm.fileExists(atPath: candidate.path) { throw error }
                }
            }
            suffix += 1
        }
        let fallback = root.appending(path: "\(stem)-\(UUID().uuidString.prefix(8)).witness", directoryHint: .isDirectory)
        try fm.createDirectory(at: fallback, withIntermediateDirectories: true)
        return fallback
    }

    static func parseBundleDate(from name: String) -> Date? {
        let stem = name.hasSuffix(".witness") ? String(name.dropLast(8)) : name
        let prefix = String(stem.prefix(19))
        return bundleDateFormatter.date(from: prefix)
    }

    private static let bundleDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return f
    }()

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}
