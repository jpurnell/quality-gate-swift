import Foundation
import Testing
@testable import QualityGateCore

/// The parser behind ``RegexStructure``, read item by item.
///
/// `RegexStructureTests` judges the analyser by its findings, and a finding is a coarse
/// observation of a parse: a cursor that skips one character too many often leaves the same
/// finding behind. These tests compare the whole parsed sequence — every atom, quantifier and
/// the text each was written as — so a parse that goes wrong anywhere says so.
@Suite("RegexStructure parse and shape boundaries")
struct RegexStructureMutationTests {

    typealias Item = RegexStructure.Item
    typealias Quantifier = RegexStructure.Quantifier

    // MARK: - Builders

    private static func parse(_ pattern: String) -> [Item]? {
        var parser = PatternParser(Array(pattern))
        return parser.parseAll()
    }

    private static func item(_ atom: RegexStructure.Atom, _ text: String, _ quantifier: Quantifier? = nil) -> Item {
        Item(atom: atom, quantifier: quantifier, text: text)
    }

    private static func literal(_ character: Character) -> Item {
        item(.literal(character), String(character))
    }

    private static func group(
        _ kind: RegexStructure.GroupKind, _ alternatives: [[Item]], _ text: String, _ quantifier: Quantifier? = nil
    ) -> Item {
        item(.group(RegexStructure.Group(kind: kind, alternatives: alternatives)), text, quantifier)
    }

    private static func bounds(_ min: Int, _ max: Int?, possessive: Bool = false) -> Quantifier {
        Quantifier(min: min, max: max, possessive: possessive)
    }

    private static var a: Item { literal("a") }
    private static var b: Item { literal("b") }

    // MARK: - Group prefixes

    @Test("lookbehind, positive and negative, is a lookaround group")
    func lookbehind() {
        #expect(Self.parse("(?<=a)b") == [Self.group(.lookaround, [[Self.a]], "(?<=a)"), Self.b])
        #expect(Self.parse("(?<!a)b") == [Self.group(.lookaround, [[Self.a]], "(?<!a)"), Self.b])
    }

    @Test("lookahead and atomic groups start their body right after the prefix")
    func lookaheadAndAtomic() {
        #expect(Self.parse("(?=ab)") == [Self.group(.lookaround, [[Self.a, Self.b]], "(?=ab)")])
        #expect(Self.parse("(?!ab)") == [Self.group(.lookaround, [[Self.a, Self.b]], "(?!ab)")])
        #expect(Self.parse("(?>ab)") == [Self.group(.atomic, [[Self.a, Self.b]], "(?>ab)")])
    }

    @Test("a comment is consumed whole and contributes nothing")
    func comment() {
        #expect(Self.parse("(?#xy)ab") == [Self.a, Self.b])
        #expect(Self.parse("(?#x)a") == [Self.a])
        #expect(Self.parse("(?#x") == nil)
    }

    @Test("inline flags alone are zero-width; with a colon they open a group")
    func inlineFlags() {
        #expect(Self.parse("(?i)ab") == [Self.item(.anchor, "(?i)"), Self.a, Self.b])
        #expect(Self.parse("(?-i)a") == [Self.item(.anchor, "(?-i)"), Self.a])
        #expect(Self.parse("(?im-s:ab)") == [Self.group(.nonCapturing, [[Self.a, Self.b]], "(?im-s:ab)")])
        #expect(Self.parse("(?i") == nil)
    }

    @Test("named groups in each spelling capture their body", arguments: [
        "(?<>a)", "(?<n>a)", "(?<abc>a)", "(?'n'a)", "(?P<>a)", "(?P<n>a)", "(?P'n'a)",
    ])
    func namedGroups(pattern: String) {
        #expect(Self.parse(pattern) == [Self.group(.capturing, [[Self.a]], pattern)])
    }

    @Test("a named group with no closing delimiter is malformed")
    func unterminatedName() {
        #expect(Self.parse("(?<na)") == nil)
    }

    // MARK: - Character classes

    @Test("a class is read to its matching bracket", arguments: [
        ("[a]b", "[a]"),
        ("[^a]b", "[^a]"),
        ("[^]]b", "[^]]"),
        ("[]a]b", "[]a]"),
        ("[]]b", "[]]"),
        (#"[\]]b"#, #"[\]]"#),
        ("[a[b]c]b", "[a[b]c]"),
    ])
    func classes(pattern: String, written: String) {
        #expect(Self.parse(pattern) == [Self.item(.characterClass(written), written), Self.b])
    }

    // MARK: - Escapes

    @Test("property escapes are classes, with or without braces")
    func propertyEscapes() {
        #expect(Self.parse(#"\p{L}a"#) == [Self.item(.characterClass(#"\p"#), #"\p{L}"#), Self.a])
        #expect(Self.parse(#"\pLa"#) == [Self.item(.characterClass(#"\p"#), #"\pL"#), Self.a])
    }

    @Test("back-references are opaque and take every digit")
    func backReferences() {
        #expect(Self.parse(#"\12a"#) == [Self.item(.opaque, #"\12"#), Self.a])
        #expect(Self.parse(#"\k<n>a"#) == [Self.item(.opaque, #"\k<n>"#), Self.a])
    }

    @Test("hex and unicode escapes consume their digits, clamped at the end")
    func hexEscapes() {
        #expect(Self.parse(#"\x41a"#) == [Self.item(.literal("x"), #"\x41"#), Self.a])
        #expect(Self.parse(#"\x{41}a"#) == [Self.item(.literal("x"), #"\x{41}"#), Self.a])
        #expect(Self.parse(#"\x4"#) == [Self.item(.literal("x"), #"\x4"#)])
        #expect(Self.parse(#"\u0041a"#) == [Self.item(.literal("u"), #"\u0041"#), Self.a])
        #expect(Self.parse(#"\u00"#) == [Self.item(.literal("u"), #"\u00"#)])
    }

    @Test("a quotation is literal to its \\E, and one character quantifies like an atom")
    func quotation() {
        #expect(Self.parse(#"\Qa\Eb"#) == [Self.item(.literal("a"), #"\Qa\E"#), Self.b])
        #expect(Self.parse(#"\Qab\Ea"#) == [
            Self.item(.literal("a"), ""), Self.item(.literal("b"), ""), Self.a,
        ])
        // A trailing backslash inside an unterminated quotation is read, not run past.
        #expect(Self.parse(#"\Qa\"#) == [Self.item(.literal("a"), ""), Self.item(.literal("\\"), "")])
    }

    @Test("an interpolation hole is one opaque atom")
    func opaque() {
        let hole = RegexStructure.opaqueAtom
        #expect(Self.parse("\(hole)a") == [Self.item(.opaque, String(hole)), Self.a])
    }

    @Test("a top-level alternation is read as one sequence")
    func topLevelAlternation() {
        #expect(Self.parse("a|b") == [Self.a, Self.b])
        #expect(Self.parse("ab") == [Self.a, Self.b])
    }

    // MARK: - Quantifiers

    @Test("each quantifier records its bounds and leaves the next atom alone", arguments: [
        ("a*b", "a*", 0, Int?.none, false),
        ("a+b", "a+", 1, Int?.none, false),
        ("a?b", "a?", 0, Int?.some(1), false),
        ("a+?b", "a+?", 1, Int?.none, false),
        ("a++b", "a++", 1, Int?.none, true),
        ("a{2}b", "a{2}", 2, Int?.some(2), false),
        ("a{2,}b", "a{2,}", 2, Int?.none, false),
        ("a{2,34}b", "a{2,34}", 2, Int?.some(34), false),
    ])
    func quantifiers(pattern: String, written: String, min: Int, max: Int?, possessive: Bool) {
        #expect(Self.parse(pattern) == [
            Self.item(.literal("a"), written, Self.bounds(min, max, possessive: possessive)), Self.b,
        ])
    }

    @Test("an unterminated brace is read as literals")
    func unterminatedBrace() {
        #expect(Self.parse("a{2") == [Self.a, Self.literal("{"), Self.literal("2")])
        #expect(Self.parse("a{") == [Self.a, Self.literal("{")])
    }

    // MARK: - Nesting limit

    @Test("63 nested groups are read; 64 are treated as malformed")
    func nestingLimit() {
        let inner = "(a+)+"
        let deepest = String(repeating: "(", count: 62) + inner + String(repeating: ")", count: 62)
        #expect(RegexStructure.catastrophicGroups(in: deepest)
            == [RegexStructure.Finding(shape: .nestedRepetition, group: inner)])
        let tooDeep = String(repeating: "(", count: 63) + inner + String(repeating: ")", count: 63)
        #expect(RegexStructure.catastrophicGroups(in: tooDeep).isEmpty)
    }

    // MARK: - Shapes

    @Test("a literal bounded to at least one is mandatory and clears nesting", arguments: [
        "(a+b{1})*", "(a+b{1,2})*",
    ])
    func boundedMandatoryLiteral(pattern: String) {
        #expect(RegexStructure.catastrophicGroups(in: pattern).isEmpty)
    }

    @Test("an optional literal is not mandatory")
    func optionalLiteral() {
        #expect(RegexStructure.catastrophicGroups(in: "(a+b?)*")
            == [RegexStructure.Finding(shape: .nestedRepetition, group: "(a+b?)*")])
    }

    @Test("two empty alternatives do not overlap")
    func emptyAlternatives() {
        #expect(RegexStructure.catastrophicGroups(in: "(|)*").isEmpty)
    }

    @Test("class pairs overlap only when they are the same class or \\w with \\d", arguments: [
        (#"(\p{L}|\p{N})*"#, true),
        (#"(\w|\s)*"#, false),
        (#"(\s|\d)*"#, false),
    ])
    func classPairs(pattern: String, overlaps: Bool) {
        #expect(RegexStructure.catastrophicGroups(in: pattern)
            == (overlaps ? [RegexStructure.Finding(shape: .overlappingAlternation, group: pattern)] : []))
    }

    @Test("\\w contains ASCII letters, digits and underscore, and nothing else", arguments: [
        (#"(\w|_)*"#, true),
        (#"(\w|a)*"#, true),
        (#"(\w|1)*"#, true),
        (#"(\w|-)*"#, false),
        (#"(\w|é)*"#, false),
    ])
    func wordClass(pattern: String, overlaps: Bool) {
        #expect(RegexStructure.catastrophicGroups(in: pattern)
            == (overlaps ? [RegexStructure.Finding(shape: .overlappingAlternation, group: pattern)] : []))
    }
}
