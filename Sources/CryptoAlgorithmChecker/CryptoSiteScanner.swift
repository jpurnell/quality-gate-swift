import Foundation
import SwiftParser
import SwiftSyntax

/// One place in a source file where a flagged algorithm is written.
///
/// A site is a fact about the syntax alone. Whether it becomes a finding is decided afterwards,
/// against the inventory, so the scanner never needs to know what an exception is.
struct CryptoSite: Sendable, Equatable {
    /// The rule the site falls under — one of ``CryptoAlgorithmRule``'s ids.
    let rule: String
    /// What was written, as it should be quoted back: `P256.Signing`, `.x25519`, `2048`.
    let subject: String
    /// 1-based line of the site.
    let line: Int
    /// 1-based column of the site.
    let column: Int
}

/// Finds the flagged algorithms in one source file, by syntax.
enum CryptoSiteScanner {

    /// The smallest RSA modulus, in bits, that is not reported.
    static let minimumRSABits = 3072

    /// The hybrid key-exchange group, as swift-nio-ssl spells it on `NIOTLSCurve`.
    static let hybridGroup = "x25519_MLKEM768"

    /// SwiftSigning's signer for a counterparty that accepts only ES256.
    ///
    /// ## Why a type from another package is named here
    ///
    /// Every other name this scanner knows is swift-crypto's. A package that signs ES256 through
    /// SwiftSigning writes none of them: `P256.Signing` is inside the dependency, and the
    /// consumer's source says `DictatedES256Signer`. The curve is the same and the reason for an
    /// inventory entry is the same, so the fenced names are sites too. Otherwise moving a use
    /// behind the fence would also move it out of sight.
    static let fencedSigner = "DictatedES256Signer"

    /// The enum whose case names that algorithm.
    static let fencedAlgorithmType = "SignatureAlgorithm"

    /// The case: ECDSA over P-256 with SHA-256, raw value `ES256`.
    static let fencedAlgorithmCase = "ecdsaP256SHA256"

    /// The modules a file must import for a bare `.ecdsaP256SHA256` to be read as that case.
    static let fencedModules: Set<String> = ["SwiftSigning", "SwiftSigningCrypto"]

    /// Whether a site's subject is one of the fenced names rather than a swift-crypto one.
    static func isFenced(subject: String) -> Bool {
        subject == fencedSigner || subject.hasSuffix(".\(fencedAlgorithmCase)")
    }

    /// Every flagged site in `source`, in line then column order.
    ///
    /// - Parameter source: The text of one Swift file.
    /// - Returns: The sites found. Nothing here consults the inventory.
    static func scan(source: String) -> [CryptoSite] {
        let tree = Parser.parse(source: source)
        let imports = Set(tree.statements.compactMap { statement in
            statement.item.as(ImportDeclSyntax.self)?.path.first?.name.text
        })
        let visitor = CryptoSiteVisitor(
            converter: SourceLocationConverter(fileName: "", tree: tree),
            importsFencedPackage: !imports.isDisjoint(with: fencedModules))
        visitor.walk(tree)
        return visitor.sites.sorted { lhs, rhs in
            lhs.line != rhs.line ? lhs.line < rhs.line : lhs.column < rhs.column
        }
    }
}

/// Collects ``CryptoSite``s from one syntax tree.
final class CryptoSiteVisitor: SyntaxVisitor {

    /// Namespaces whose `Signing` and `KeyAgreement` members are classical 256-bit-class curves.
    private static let classicalCurves: Set<String> = ["P256", "Curve25519"]

    /// The members of those namespaces that are reported.
    private static let classicalUses: Set<String> = ["Signing", "KeyAgreement"]

    /// The namespace CryptoKit and swift-crypto keep broken primitives in.
    private static let insecureNamespace = "Insecure"

    /// Every group swift-nio-ssl's `NIOTLSCurve` names. A list is read as a TLS group list only
    /// when it names at least one of these.
    private static let knownGroups: Set<String> = [
        "secp256r1", "secp384r1", "secp521r1", "x25519", "x448", CryptoSiteScanner.hybridGroup,
    ]

    /// The groups with no post-quantum component and a 256-bit-class curve.
    private static let classicalGroups: Set<String> = ["x25519", "secp256r1"]

    /// The type a group may be written against explicitly.
    private static let groupType = "NIOTLSCurve"

    /// The property a group list is assigned to.
    private static let groupListProperty = "curves"

    /// swift-crypto's RSA namespace.
    private static let rsaNamespace = "_RSA"

    /// Argument labels that carry an RSA key size.
    private static let keySizeLabels: Set<String> = ["keySize", "unsafeKeySize"]

    /// The label of `KeySize.init(bitCount:)`.
    private static let bitCountLabel = "bitCount"

    /// The prefix of `KeySize`'s named sizes: `bits2048`, `bits3072`, `bits4096`.
    private static let namedSizePrefix = "bits"

    private let converter: SourceLocationConverter

    /// The sites found so far, in visit order.
    private(set) var sites: [CryptoSite] = []

    /// Whether the file imports `SwiftSigning` or `SwiftSigningCrypto`.
    private let importsFencedPackage: Bool

    init(converter: SourceLocationConverter, importsFencedPackage: Bool = false) {
        self.converter = converter
        self.importsFencedPackage = importsFencedPackage
        super.init(viewMode: .sourceAccurate)
    }

    // MARK: - Namespaces, in expression and in type position

    override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
        let member = node.declName.baseName.text
        if let base = node.base, let namespace = Self.lastComponent(of: base) {
            recordNamespaceUse(namespace: namespace, member: member, at: Syntax(node))
        }
        recordFencedMember(node, member: member)
        return .visitChildren
    }

    // MARK: - The fenced ES256

    /// `Module.DictatedES256Signer`, `SignatureAlgorithm.ecdsaP256SHA256`, and a bare
    /// `.ecdsaP256SHA256` where the file imports the package that defines it.
    ///
    /// The bare form is the one that needs the import. A case name resolves against whatever
    /// type the context expects, which the syntax does not say, and another library's enum may
    /// well have a case of this name. The qualified form and the signer type say what they are.
    private func recordFencedMember(_ node: MemberAccessExprSyntax, member: String) {
        if member == CryptoSiteScanner.fencedSigner, node.base != nil {
            record(CryptoAlgorithmRule.classicalCurve, subject: member, at: Syntax(node.declName))
        } else if member == CryptoSiteScanner.fencedAlgorithmCase {
            if let base = node.base {
                guard Self.lastComponent(of: base) == CryptoSiteScanner.fencedAlgorithmType else { return }
                record(
                    CryptoAlgorithmRule.classicalCurve,
                    subject: "\(CryptoSiteScanner.fencedAlgorithmType).\(member)", at: Syntax(node))
            } else if importsFencedPackage {
                record(CryptoAlgorithmRule.classicalCurve, subject: ".\(member)", at: Syntax(node))
            }
        }
    }

    /// The signer written on its own in an expression: an initializer call or a static member's base.
    override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
        // A member's own name is a `DeclReferenceExprSyntax` too, and `recordFencedMember` has it.
        if node.baseName.text == CryptoSiteScanner.fencedSigner,
           node.parent?.as(MemberAccessExprSyntax.self)?.declName.id != node.id {
            record(CryptoAlgorithmRule.classicalCurve, subject: node.baseName.text, at: Syntax(node))
        }
        return .visitChildren
    }

    /// The signer in type position: an annotation, a parameter, a generic argument.
    override func visit(_ node: IdentifierTypeSyntax) -> SyntaxVisitorContinueKind {
        if node.name.text == CryptoSiteScanner.fencedSigner {
            record(CryptoAlgorithmRule.classicalCurve, subject: node.name.text, at: Syntax(node))
        }
        return .visitChildren
    }

    override func visit(_ node: MemberTypeSyntax) -> SyntaxVisitorContinueKind {
        if node.name.text == CryptoSiteScanner.fencedSigner {
            record(CryptoAlgorithmRule.classicalCurve, subject: node.name.text, at: Syntax(node.name))
        }
        let namespace: String?
        if let identifier = node.baseType.as(IdentifierTypeSyntax.self) {
            namespace = identifier.name.text
        } else {
            namespace = node.baseType.as(MemberTypeSyntax.self)?.name.text
        }
        if let namespace {
            recordNamespaceUse(namespace: namespace, member: node.name.text, at: Syntax(node))
        }
        return .visitChildren
    }

    /// Records `namespace.member` when it is a classical curve use or an insecure primitive.
    private func recordNamespaceUse(namespace: String, member: String, at node: Syntax) {
        if Self.classicalCurves.contains(namespace), Self.classicalUses.contains(member) {
            record(CryptoAlgorithmRule.classicalCurve, subject: "\(namespace).\(member)", at: node)
        } else if namespace == Self.insecureNamespace, member != "self" {
            record(CryptoAlgorithmRule.insecurePrimitive, subject: "\(namespace).\(member)", at: node)
        }
    }

    // MARK: - TLS group lists

    override func visit(_ node: SequenceExprSyntax) -> SyntaxVisitorContinueKind {
        let elements = Array(node.elements)
        guard elements.count == 3, elements[1].is(AssignmentExprSyntax.self),
              Self.lastComponent(of: elements[0]) == Self.groupListProperty,
              let list = elements[2].as(ArrayExprSyntax.self) else {
            return .visitChildren
        }
        // Every element has to be readable as a group, or the list is not judged at all: a
        // list with one name the syntax cannot resolve might hold the hybrid behind it.
        var groups: [(name: String, node: Syntax)] = []
        for element in list.elements {
            guard let member = element.expression.as(MemberAccessExprSyntax.self) else { return .visitChildren }
            if let base = member.base, Self.lastComponent(of: base) != Self.groupType { return .visitChildren }
            groups.append((member.declName.baseName.text, Syntax(member)))
        }
        guard groups.contains(where: { Self.knownGroups.contains($0.name) }) else { return .visitChildren }

        for group in groups where Self.classicalGroups.contains(group.name) {
            record(CryptoAlgorithmRule.tlsClassicalGroup, subject: ".\(group.name)", at: group.node)
        }
        if !groups.contains(where: { $0.name == CryptoSiteScanner.hybridGroup }) {
            record(
                CryptoAlgorithmRule.tlsHybridMissing, subject: ".\(CryptoSiteScanner.hybridGroup)", at: Syntax(list))
        }
        return .visitChildren
    }

    // MARK: - RSA key sizes

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        guard Self.components(of: node.calledExpression).contains(Self.rsaNamespace) else {
            return .visitChildren
        }
        // `_RSA.Signing.KeySize(bitCount: 2048)`, wherever it appears.
        if let bits = Self.literalBitCount(of: node) {
            recordIfSmall(bits, at: Syntax(node))
            return .visitChildren
        }
        // `_RSA.Signing.PrivateKey(keySize: …)`, when the size is written at the call.
        for argument in node.arguments {
            guard let label = argument.label?.text, Self.keySizeLabels.contains(label) else { continue }
            if let member = argument.expression.as(MemberAccessExprSyntax.self),
               let bits = Self.namedSize(member.declName.baseName.text) {
                recordIfSmall(bits, at: Syntax(node))
            } else if let call = argument.expression.as(FunctionCallExprSyntax.self),
                      !Self.components(of: call.calledExpression).contains(Self.rsaNamespace),
                      let bits = Self.literalBitCount(of: call) {
                // An `_RSA`-qualified size is its own call and is recorded when it is visited.
                recordIfSmall(bits, at: Syntax(node))
            }
        }
        return .visitChildren
    }

    private func recordIfSmall(_ bits: Int, at node: Syntax) {
        guard bits < CryptoSiteScanner.minimumRSABits else { return }
        record(CryptoAlgorithmRule.rsaKeySize, subject: String(bits), at: node)
    }

    /// The value of a call's `bitCount:` argument, when it is an integer literal.
    private static func literalBitCount(of call: FunctionCallExprSyntax) -> Int? {
        guard let argument = call.arguments.first(where: { $0.label?.text == bitCountLabel }),
              let literal = argument.expression.as(IntegerLiteralExprSyntax.self) else { return nil }
        return integerValue(literal.literal.text)
    }

    /// The bit count a named size such as `bits2048` states.
    private static func namedSize(_ name: String) -> Int? {
        guard name.hasPrefix(namedSizePrefix) else { return nil }
        return Int(name.dropFirst(namedSizePrefix.count))
    }

    /// An integer literal's value: decimal, hex, octal or binary, with `_` separators.
    private static func integerValue(_ text: String) -> Int? {
        let digits = text.replacingOccurrences(of: "_", with: "")
        for (prefix, radix) in [("0x", 16), ("0o", 8), ("0b", 2)] where digits.hasPrefix(prefix) {
            return Int(digits.dropFirst(prefix.count), radix: radix)
        }
        return Int(digits)
    }

    // MARK: - Helpers

    /// The last name of a reference: `P256` for `P256` and for `CryptoKit.P256`.
    private static func lastComponent(of expression: ExprSyntax) -> String? {
        if let reference = expression.as(DeclReferenceExprSyntax.self) {
            return reference.baseName.text
        }
        return expression.as(MemberAccessExprSyntax.self)?.declName.baseName.text
    }

    /// Every name in a dotted reference: `["_RSA", "Signing", "PrivateKey"]`.
    private static func components(of expression: ExprSyntax) -> [String] {
        var names: [String] = []
        var current: ExprSyntax? = expression
        while let expression = current {
            if let reference = expression.as(DeclReferenceExprSyntax.self) {
                names.append(reference.baseName.text)
                current = nil
            } else if let member = expression.as(MemberAccessExprSyntax.self) {
                names.append(member.declName.baseName.text)
                current = member.base
            } else {
                current = nil
            }
        }
        return names.reversed()
    }

    private func record(_ rule: String, subject: String, at node: Syntax) {
        let location = converter.location(for: node.positionAfterSkippingLeadingTrivia)
        sites.append(CryptoSite(rule: rule, subject: subject, line: location.line, column: location.column))
    }
}
