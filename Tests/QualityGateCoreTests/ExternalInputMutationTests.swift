import Foundation
import Testing
@testable import QualityGateCore

/// Boundaries of the external-input model that the mutation run found unpinned: the depth and
/// hop limits as numbers, the exact method-and-label pairs that read bytes, what makes a
/// parameter an HTTP request or an MCP argument dictionary, and how a written type is
/// normalised.
///
/// Each negative case here is a spelling one operator away from a recognised source. The model
/// must say "not external" for it, because a looser reading reports ordinary calls as input.
@Suite("ExternalInput boundaries")
struct ExternalInputMutationTests {

    typealias E = ExternalInput.Expression

    private static func call(_ callee: E, _ arguments: ExternalInput.Argument...) -> E {
        .call(callee, arguments)
    }

    private static func arg(_ value: E, _ label: String? = nil) -> ExternalInput.Argument {
        ExternalInput.Argument(label: label, value: value)
    }

    private static func method(_ receiver: String, _ name: String, _ labels: String?...) -> E {
        .call(.member(.name(receiver), name), labels.map { arg(.literal, $0) })
    }

    /// `levels` applications of `wrap` around `innermost`.
    private static func nested(_ levels: Int, _ innermost: E, _ wrap: (E) -> E) -> E {
        var expression = innermost
        for _ in 0..<levels { expression = wrap(expression) }
        return expression
    }

    private static let getenv: E = .call(.name("getenv"), [])
    private static let environmentTrace = ExternalInput.Trace(
        kind: .environment, evidence: "getenv", path: [], isDirect: true)

    // MARK: - The limits, as numbers

    @Test("the limits are eight hops and sixty-four levels")
    func limitValues() {
        #expect(ExternalInput.maximumHops == 8)
        #expect(ExternalInput.maximumDepth == 64)
    }

    @Test("a source sixty-three subscripts deep is traced; sixty-four deep is not")
    func deriveDepthBoundary() {
        let wrap: (E) -> E = { .subscripted($0, [Self.arg(.literal)]) }
        let reached = ExternalInput.trace(of: Self.nested(63, Self.getenv, wrap), in: .init())
        #expect(reached == Self.environmentTrace)
        #expect(ExternalInput.trace(of: Self.nested(64, Self.getenv, wrap), in: .init()) == nil)
    }

    @Test("eight bindings are followed to a source, nine are not")
    func hopBoundary() {
        var bindings: [String: E] = ["v0": Self.getenv]
        for index in 1...8 { bindings["v\(index)"] = .name("v\(index - 1)") }
        let scope = ExternalInput.Scope(bindings: bindings)
        let trace = ExternalInput.trace(of: .name("v7"), in: scope)
        #expect(trace == ExternalInput.Trace(
            kind: .environment, evidence: "getenv",
            path: ["v7", "v6", "v5", "v4", "v3", "v2", "v1", "v0"], isDirect: true))
        #expect(ExternalInput.trace(of: .name("v8"), in: scope) == nil)
    }

    // MARK: - Rendering depth

    @Test("render writes sixty-three nested members in full and elides the sixty-fourth level")
    func renderMemberDepth() {
        let wrap: (E) -> E = { .member($0, "m") }
        let suffix63 = String(repeating: ".m", count: 63)
        #expect(ExternalInput.render(Self.nested(63, .name("x"), wrap)) == "x" + suffix63)
        #expect(ExternalInput.render(Self.nested(64, .name("x"), wrap)) == "…" + suffix63 + ".m")
    }

    @Test("render writes sixty-three nested calls in full and elides the sixty-fourth level")
    func renderCallDepth() {
        let wrap: (E) -> E = { .call($0, []) }
        let suffix63 = String(repeating: "()", count: 63)
        #expect(ExternalInput.render(Self.nested(63, .name("f"), wrap)) == "f" + suffix63)
        #expect(ExternalInput.render(Self.nested(64, .name("f"), wrap)) == "…" + suffix63 + "()")
    }

    @Test("render writes sixty-three nested subscripts in full and elides the sixty-fourth level")
    func renderSubscriptDepth() {
        let wrap: (E) -> E = { .subscripted($0, []) }
        let suffix63 = String(repeating: "[…]", count: 63)
        #expect(ExternalInput.render(Self.nested(63, .name("a"), wrap)) == "a" + suffix63)
        #expect(ExternalInput.render(Self.nested(64, .name("a"), wrap)) == "…" + suffix63 + "[…]")
    }

    // MARK: - File and network reads: method and label together

    @Test("readData(ofLength:) is a file read")
    func readDataOfLength() {
        #expect(ExternalInput.trace(of: Self.method("handle", "readData", "ofLength"), in: .init())
            == ExternalInput.Trace(kind: .fileBytes, evidence: "readData(ofLength:)", path: [], isDirect: true))
    }

    @Test("readData(length:) is a network read")
    func readDataLength() {
        #expect(ExternalInput.trace(of: Self.method("channel", "readData", "length"), in: .init())
            == ExternalInput.Trace(kind: .networkBytes, evidence: "readData", path: [], isDirect: true))
    }

    /// Each of these shares a method name or a label with a read and is not one.
    @Test("a read's method without its label, or its label on another method, is not a source",
          arguments: [
              ("readData", [String?]()),
              ("readData", ["count"]),
              ("peek", ["ofLength"]),
              ("peek", ["length"]),
              ("read", [String?]()),
              ("peek", ["upToCount"]),
              ("contents", [String?]()),
              ("lookup", ["atPath"]),
          ])
    func nearMissReads(method: String, labels: [String?]) {
        let expression = E.call(.member(.name("handle"), method), labels.map { Self.arg(.literal, $0) })
        #expect(ExternalInput.derivation(of: expression, in: .init()) == nil)
    }

    // MARK: - What makes a parameter a request

    private static func requestQuery(_ parameter: ExternalInput.Parameter, imports: Set<String>) -> ExternalInput.Trace? {
        ExternalInput.trace(
            of: .member(.name(parameter.name), "query"),
            in: ExternalInput.Scope(parameters: [parameter], imports: imports))
    }

    @Test("an untyped closure parameter named req or request is a request in a Vapor file; another name is not")
    func untypedRequestNames() {
        let req = ExternalInput.Parameter(name: "req", type: nil, index: 0)
        let request = ExternalInput.Parameter(name: "request", type: nil, index: 0)
        let handler = ExternalInput.Parameter(name: "handler", type: nil, index: 0)
        #expect(Self.requestQuery(req, imports: ["Vapor"])
            == ExternalInput.Trace(kind: .requestContent, evidence: "req.query", path: [], isDirect: true))
        #expect(Self.requestQuery(request, imports: ["Vapor"])
            == ExternalInput.Trace(kind: .requestContent, evidence: "request.query", path: [], isDirect: true))
        #expect(Self.requestQuery(handler, imports: ["Vapor"]) == nil)
        #expect(Self.requestQuery(req, imports: []) == nil)
    }

    @Test("Vapor.Request is a request anywhere; a bare Request only in a server-framework file")
    func typedRequest() {
        let qualified = ExternalInput.Parameter(name: "r", type: "Vapor.Request", index: 0)
        let bare = ExternalInput.Parameter(name: "r", type: "Request", index: 0)
        let other = ExternalInput.Parameter(name: "r", type: "URLRequest", index: 0)
        #expect(Self.requestQuery(qualified, imports: [])
            == ExternalInput.Trace(kind: .requestContent, evidence: "r.query", path: [], isDirect: true))
        #expect(Self.requestQuery(bare, imports: []) == nil)
        #expect(Self.requestQuery(bare, imports: ["Hummingbird"])
            == ExternalInput.Trace(kind: .requestContent, evidence: "r.query", path: [], isDirect: true))
        #expect(Self.requestQuery(other, imports: ["Vapor"]) == nil)
    }

    // MARK: - An MCP argument dictionary

    @Test("[String: Value] is an MCP argument dictionary when either MCP module is imported, and not otherwise",
          arguments: [(Set(["MCP"]), true), (Set(["SwiftMCPServer"]), true), (Set<String>(), false)])
    func valueDictionaryNeedsAnMCPModule(imports: Set<String>, isArgument: Bool) {
        let parameter = ExternalInput.Parameter(name: "args", type: "[String: Value]", index: 0)
        let derivation = ExternalInput.derivation(
            of: .name("args"), in: ExternalInput.Scope(parameters: [parameter], imports: imports))
        let expected: ExternalInput.Derivation = isArgument
            ? .external(.init(kind: .mcpArgument, evidence: "args: [String: Value]", path: [], isDirect: true))
            : .parameter(parameter, path: [])
        #expect(derivation == expected)
    }

    // MARK: - Normalising a written type

    @Test("normalising drops attributes and ownership words, each on its own")
    func normalisedDropsEachKind() {
        #expect(ExternalInput.Walker.normalised("inout Request") == "Request")
        #expect(ExternalInput.Walker.normalised("@escaping Request") == "Request")
        #expect(ExternalInput.Walker.normalised("sending [String: Value]?") == "[String:Value]")
        #expect(ExternalInput.Walker.normalised("Request") == "Request")
    }
}
