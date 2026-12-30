import Foundation

/// UTF-16 text with line lookup, the shape `NSRegularExpression` offsets come in.
struct CSSSource: Sendable {
    let units: [UInt16]
    private let lineStarts: [Int]

    init(_ text: String) {
        units = Array(text.utf16)
        var starts = [0]
        for (index, unit) in units.enumerated() where unit == 0x0A { starts.append(index + 1) }
        lineStarts = starts
    }

    var text: String { String(decoding: units, as: UTF16.self) }

    /// One-based line and column of a UTF-16 offset.
    func location(of offset: Int) -> (line: Int, column: Int) {
        var low = 0
        var high = lineStarts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if lineStarts[mid] <= offset { low = mid } else { high = mid - 1 }
        }
        return (low + 1, offset - lineStarts[low] + 1)
    }
}

enum CSSText {

    /// `css` with every `/* ... */` comment blanked to spaces; newlines are kept, so offsets and
    /// line numbers of everything else are unchanged.
    static func strippingComments(_ css: String) -> String {
        blanking(css, open: "/*", close: "*/")
    }

    /// Blanks each `open ... close` span to spaces, keeping newlines. An unterminated span runs
    /// to the end of the text.
    static func blanking(_ text: String, open: String, close: String) -> String {
        var units = Array(text.utf16)
        let opening = Array(open.utf16)
        let closing = Array(close.utf16)
        var index = 0
        while index + opening.count <= units.count {
            guard Array(units[index..<index + opening.count]) == opening else { index += 1; continue }
            var end = index + opening.count
            while end + closing.count <= units.count, Array(units[end..<end + closing.count]) != closing { end += 1 }
            end = min(end + closing.count, units.count)
            for position in index..<end where units[position] != 0x0A && units[position] != 0x0D {
                units[position] = 0x20
            }
            index = end
        }
        return String(decoding: units, as: UTF16.self)
    }

    /// `text` with the contents of `url(...)` and of quoted strings blanked to spaces, so a
    /// fragment identifier or a string is never read as a colour. Length is unchanged.
    static func maskingStringsAndURLs(_ text: String) -> String {
        var units = Array(text.utf16)
        var index = 0
        var masker = StringAndURLMasker()
        while index < units.count {
            index = masker.mask(&units, at: index) + 1
        }
        return String(decoding: units, as: UTF16.self)
    }
}

/// The state of `CSSText.maskingStringsAndURLs(_:)`: whether the scan is inside a quoted
/// string or a `url(...)`.
private struct StringAndURLMasker {
    private static let urlOpen = Array("url(".utf16)
    private var quote: UInt16?
    private var urlDepth = 0

    /// Blanks `units[index]` if it is inside a string or URL, and updates the state.
    ///
    /// - Returns: The index of the last unit consumed (past `url(` when one opens here).
    mutating func mask(_ units: inout [UInt16], at index: Int) -> Int {
        let unit = units[index]
        if let open = quote {
            if unit == open { quote = nil } else { units[index] = 0x20 }
            return index
        }
        if urlDepth > 0 {
            if unit == 0x29 { urlDepth -= 1 } else { units[index] = 0x20 }
            return index
        }
        if unit == 0x22 || unit == 0x27 {
            quote = unit
            return index
        }
        if Self.opensURL(units, at: index) {
            urlDepth = 1
            return index + Self.urlOpen.count - 1
        }
        return index
    }

    /// Whether `url(` (any case) starts at `index`.
    private static func opensURL(_ units: [UInt16], at index: Int) -> Bool {
        index + urlOpen.count <= units.count
            && Array(units[index..<index + urlOpen.count]).map({ $0 | 0x20 }) == urlOpen
    }
}

/// One `property: value` pair and where its value starts.
struct CSSDeclaration: Sendable, Equatable {
    let property: String
    let value: String
    let valueOffset: Int
}

/// Reads declarations from a stylesheet, tracking nesting so a selector is never a declaration.
enum CSSDeclarationReader {

    /// Declarations inside blocks of `units[range]`.
    ///
    /// - Parameter insideBlock: `true` for a bare declaration list such as a `style` attribute.
    static func read(units: [UInt16], range: Range<Int>, insideBlock: Bool) -> [CSSDeclaration] {
        var scanner = DeclarationScanner(
            units: units, depth: insideBlock ? 1 : 0, statementStart: range.lowerBound)
        var index = range.lowerBound
        while index < range.upperBound {
            index = scanner.consume(at: index) + 1
        }
        scanner.finishStatement(at: range.upperBound)
        return scanner.found
    }
}

/// The state of one `CSSDeclarationReader.read(units:range:insideBlock:)` pass.
private struct DeclarationScanner {
    let units: [UInt16]
    var depth: Int
    var statementStart: Int
    var parentheses = 0
    var quote: UInt16?
    var found: [CSSDeclaration] = []

    init(units: [UInt16], depth: Int, statementStart: Int) {
        self.units = units
        self.depth = depth
        self.statementStart = statementStart
    }

    /// Reads `units[index]`, updating nesting and finishing a statement where one ends.
    ///
    /// - Returns: The index of the last unit consumed (past an escaped character in a string).
    mutating func consume(at index: Int) -> Int {
        let unit = units[index]
        if let open = quote {
            if unit == 0x5C { return index + 1 }
            if unit == open { quote = nil }
            return index
        }
        switch unit {
        case 0x22, 0x27:
            quote = unit
        case 0x28:
            parentheses += 1
        case 0x29:
            parentheses = max(parentheses - 1, 0)
        default:
            if parentheses == 0 { consumeStructural(unit, at: index) }
        }
        return index
    }

    /// Braces and semicolons outside parentheses: the punctuation that opens, closes and ends statements.
    private mutating func consumeStructural(_ unit: UInt16, at index: Int) {
        switch unit {
        case 0x7B:
            depth += 1
            statementStart = index + 1
        case 0x7D:
            finishStatement(at: index)
            depth = max(depth - 1, 0)
            statementStart = index + 1
        case 0x3B:
            finishStatement(at: index)
            statementStart = index + 1
        default:
            break
        }
    }

    /// Records the statement ending at `end` if it is a declaration inside a block.
    mutating func finishStatement(at end: Int) {
        guard depth > 0, end > statementStart else { return }
        let slice = Array(units[statementStart..<end])
        guard let colon = slice.firstIndex(of: 0x3A) else { return }
        let property = String(decoding: slice[0..<colon], as: UTF16.self)
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !property.isEmpty, property.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { return }
        found.append(CSSDeclaration(
            property: property,
            value: String(decoding: slice[(colon + 1)...], as: UTF16.self),
            valueOffset: statementStart + colon + 1))
    }
}
