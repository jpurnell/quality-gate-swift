/// One deliberate fault: a span of a source file and the text that replaces it.
///
/// Spans are UTF-8 byte offsets into the file as it was read, so applying a mutant is a byte splice that cannot
/// drift on non-ASCII text.
public struct Mutant: Sendable, Codable, Hashable {
    /// The file, relative to the package root.
    public let file: String
    /// 1-based line of the span's start.
    public let line: Int
    /// 1-based UTF-8 column of the span's start.
    public let column: Int
    /// The operator family that produced it.
    public let op: MutationOperator
    /// The text the mutant replaces.
    public let original: String
    /// The text it puts in its place.
    public let replacement: String
    /// UTF-8 offset of the span in the file.
    public let utf8Offset: Int
    /// UTF-8 length of the span.
    public let utf8Length: Int
    /// The enclosing declaration, as `name(label:)`, when there is one.
    public let function: String?
    /// What the enumerator saw around the span, from which a recommendation is made.
    public let site: MutationSite?

    /// Creates a mutant.
    public init(
        file: String, line: Int, column: Int, op: MutationOperator, original: String, replacement: String,
        utf8Offset: Int, utf8Length: Int, function: String?, site: MutationSite? = nil
    ) {
        self.file = file
        self.line = line
        self.column = column
        self.op = op
        self.original = original
        self.replacement = replacement
        self.utf8Offset = utf8Offset
        self.utf8Length = utf8Length
        self.function = function
        self.site = site
    }

    /// A stable identity: the same edit at the same place gives the same id on every run.
    public var id: String { "\(file):\(line):\(column):\(op.rawValue):\(replacement)" }

    /// The source with this mutant applied, or `nil` when the span no longer fits the text.
    public func apply(to source: String) -> String? {
        var bytes = Array(source.utf8)
        guard utf8Offset >= 0, utf8Length >= 0, utf8Offset + utf8Length <= bytes.count else { return nil }
        bytes.replaceSubrange(utf8Offset..<(utf8Offset + utf8Length), with: Array(replacement.utf8))
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// The operator families of the logic profile.
public enum MutationOperator: String, Sendable, Codable, CaseIterable {
    /// `<` ↔ `<=`, `>` ↔ `>=`.
    case boundary
    /// `==` ↔ `!=`.
    case equality
    /// `+` ↔ `-`, `*` ↔ `/`.
    case arithmetic
    /// `&&` ↔ `||`.
    case logical
    /// An integer literal plus one.
    case constant
    /// An `if`, `guard` or `while` condition negated as a whole.
    case negate
}

/// The syntax around a mutated span that a recommendation needs.
///
/// `lhs` and `rhs` are set only when the expression is exactly `lhs <operator> rhs`; in a longer one the immediate
/// neighbours are not the operands, and naming them would point at the wrong values.
public struct MutationSite: Sendable, Codable, Hashable {
    /// The binary operator at the span, or for a literal, the operator of the comparison it sits in.
    public let operatorSpelling: String?
    /// The left operand, when the expression is exactly `lhs <operator> rhs`.
    public let lhs: String?
    /// The right operand, when the expression is exactly `lhs <operator> rhs`.
    public let rhs: String?
    /// For a negated condition, the condition's text.
    public let condition: String?
    /// The enclosing function's parameter names, as its body uses them.
    public let parameters: [String]

    /// Creates a site.
    public init(operatorSpelling: String? = nil, lhs: String? = nil, rhs: String? = nil, condition: String? = nil,
                parameters: [String] = []) {
        self.operatorSpelling = operatorSpelling
        self.lhs = lhs
        self.rhs = rhs
        self.condition = condition
        self.parameters = parameters
    }
}
