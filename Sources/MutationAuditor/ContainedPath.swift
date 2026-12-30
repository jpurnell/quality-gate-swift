import Foundation

/// Joining a relative path onto a directory, refused when the result would leave it.
///
/// The relative paths this module joins come from `git ls-files`, from its own walks, and from the committed
/// equivalence ledger. The last is a file anyone can edit, so a `..` segment in it must not reach outside the package.
public enum ContainedPath {
    /// `relative` under `base`, or `nil` when the standardised result is not inside `base`.
    public static func join(_ base: String, _ relative: String) -> String? {
        let baseURL = URL(fileURLWithPath: base, isDirectory: true).standardizedFileURL
        let joined = baseURL.appendingPathComponent(relative).standardizedFileURL
        guard joined.pathComponents.starts(with: baseURL.pathComponents),
              joined.pathComponents.count > baseURL.pathComponents.count else { return nil }
        return joined.path
    }

    /// The lines of `text`, splitting on every kind of line break, `\r\n` included.
    public static func lines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).map(String.init)
    }

    /// Lowercase hex of `bytes`, two digits each.
    public static func hex<Bytes: Sequence>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
        let digits = Array("0123456789abcdef")
        var text = ""
        for byte in bytes {
            text.append(digits[Int(byte >> 4)])
            text.append(digits[Int(byte & 0x0F)])
        }
        return text
    }

    /// `value` with exactly `places` decimal places, rounded half away from zero.
    public static func fixed(_ value: Double, places: Int) -> String {
        guard value.isFinite else { return String(value) }
        let places = max(0, min(places, 9))
        var scale = 1
        for _ in 0..<places { scale *= 10 }
        // `Int(exactly:)` is the representability check: nil for anything an Int cannot hold.
        guard let whole = Int(exactly: (abs(value) * Double(scale)).rounded()) else { return String(value) }
        let integer = whole / scale
        let fraction = String(whole % scale)
        let sign = value < 0 && whole != 0 ? "-" : ""
        guard places > 0 else { return sign + String(integer) }
        return sign + String(integer) + "." + String(repeating: "0", count: places - fraction.count) + fraction
    }
}
