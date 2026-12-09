import Foundation
import Testing
@testable import CryptoAlgorithmChecker

/// What the scanner recognises in source, before any inventory is consulted.
@Suite("CryptoSiteScanner")
struct CryptoSiteScannerTests {

    private func sites(_ source: String, rule: String? = nil) -> [CryptoSite] {
        let all = CryptoSiteScanner.scan(source: source)
        guard let rule else { return all }
        return all.filter { $0.rule == rule }
    }

    // MARK: - Classical curves

    @Test("each of the four classical namespaces is a site", arguments: [
        ("P256.Signing", "let key = P256.Signing.PrivateKey()"),
        ("P256.KeyAgreement", "let key = P256.KeyAgreement.PrivateKey()"),
        ("Curve25519.Signing", "let key = Curve25519.Signing.PrivateKey()"),
        ("Curve25519.KeyAgreement", "let key = Curve25519.KeyAgreement.PrivateKey()"),
    ])
    func classicalNamespaces(subject: String, source: String) throws {
        let found = sites(source)
        #expect(found.count == 1)
        let site = try #require(found.first)
        #expect(site.rule == CryptoAlgorithmRule.classicalCurve)
        #expect(site.subject == subject)
        #expect(site.line == 1)
        #expect(site.column == 11)
    }

    @Test("a chained use is one site, not one per member")
    func chainedUseIsOneSite() {
        let found = sites("let raw = P256.Signing.PrivateKey().publicKey.rawRepresentation")
        #expect(found.count == 1)
    }

    @Test("a type annotation is a site")
    func typeAnnotation() throws {
        let found = sites("""
        func verify(
            with key: Curve25519.Signing.PublicKey
        ) {}
        """)
        #expect(found.count == 1)
        let site = try #require(found.first)
        #expect(site.subject == "Curve25519.Signing")
        #expect(site.line == 2)
    }

    @Test("an extension of a classical type is a site")
    func extensionOfClassicalType() {
        #expect(sites("extension P256.Signing.PublicKey {}").count == 1)
    }

    @Test("a module-qualified or Secure Enclave spelling is a site", arguments: [
        "let key = CryptoKit.P256.Signing.PrivateKey()",
        "let key = Crypto.Curve25519.KeyAgreement.PrivateKey()",
        "let key = try SecureEnclave.P256.Signing.PrivateKey()",
    ])
    func qualifiedSpelling(source: String) {
        #expect(sites(source, rule: CryptoAlgorithmRule.classicalCurve).count == 1)
    }

    @Test("larger curves and unrelated names are not sites", arguments: [
        "let key = P384.Signing.PrivateKey()",
        "let key = P521.Signing.PrivateKey()",
        "let key = P384.KeyAgreement.PrivateKey()",
        "let key = P521.KeyAgreement.PrivateKey()",
        "let curve = P256.self",
        "let mode = Document.Signing.detached",
        "let name = \"P256.Signing\"",
        "// P256.Signing.PrivateKey() was here",
        "let key = MLDSA87.PrivateKey()",
    ])
    func notClassical(source: String) {
        #expect(sites(source).isEmpty)
    }

    // MARK: - The fenced ES256 of SwiftSigning

    @Test("the dictated-counterparty signer is a site wherever it is referred to", arguments: [
        ("let signer = try DictatedES256Signer(pemRepresentation: issued)", 18),
        ("let signer: DictatedES256Signer = try make()", 13),
        ("let kind = DictatedES256Signer.algorithm", 12),
        ("let signer = try SwiftSigningCrypto.DictatedES256Signer(pemRepresentation: issued)", 37),
        ("func sign(with signer: SwiftSigningCrypto.DictatedES256Signer) {}", 43),
        ("let signers: [DictatedES256Signer] = []", 15),
    ])
    func dictatedSigner(source: String, column: Int) throws {
        let found = sites(source)
        #expect(found.count == 1)
        let site = try #require(found.first)
        #expect(site.rule == CryptoAlgorithmRule.classicalCurve)
        #expect(site.subject == "DictatedES256Signer")
        #expect(site.line == 1)
        #expect(site.column == column)
    }

    @Test("the qualified algorithm case is a site with or without an import")
    func qualifiedAlgorithmCase() throws {
        let found = sites("let algorithm = SignatureAlgorithm.ecdsaP256SHA256")
        #expect(found.count == 1)
        let site = try #require(found.first)
        #expect(site.rule == CryptoAlgorithmRule.classicalCurve)
        #expect(site.subject == "SignatureAlgorithm.ecdsaP256SHA256")
        #expect(sites("let algorithm = SwiftSigning.SignatureAlgorithm.ecdsaP256SHA256").count == 1)
    }

    @Test("a bare .ecdsaP256SHA256 is a site only in a file that imports the package", arguments: [
        "import SwiftSigning", "import SwiftSigningCrypto", "@testable import SwiftSigning",
        "import enum SwiftSigning.SignatureAlgorithm",
    ])
    func bareCaseWithImport(importLine: String) throws {
        let found = sites("""
        \(importLine)
        let policy = Policy(algorithm: .ecdsaP256SHA256)
        """)
        #expect(found.count == 1)
        let site = try #require(found.first)
        #expect(site.rule == CryptoAlgorithmRule.classicalCurve)
        #expect(site.subject == ".ecdsaP256SHA256")
        #expect(site.line == 2)
    }

    @Test("a bare case in a switch pattern is a site too")
    func bareCaseInAPattern() {
        #expect(sites("""
        import SwiftSigning
        switch algorithm {
        case .ecdsaP256SHA256: break
        default: break
        }
        """).count == 1)
    }

    @Test("without the import a bare .ecdsaP256SHA256 could be anyone's enum, and is not a site", arguments: [
        "let policy = Policy(algorithm: .ecdsaP256SHA256)",
        "import Foundation\nimport SwiftSigningExtras\nlet policy = Policy(algorithm: .ecdsaP256SHA256)",
        "let algorithm = Other.ecdsaP256SHA256",
    ])
    func bareCaseWithoutImport(source: String) {
        #expect(sites(source).isEmpty)
    }

    @Test("a name that is only mentioned, or only resembles these, is not a site", arguments: [
        "// DictatedES256Signer and SignatureAlgorithm.ecdsaP256SHA256 are fenced",
        "let name = \"DictatedES256Signer uses SignatureAlgorithm.ecdsaP256SHA256\"",
        "/// Use ``DictatedES256Signer``.\nfunc documented() {}",
        "let signer = DictatedES256SignerMock()",
        "let signer: MyDictatedES256Signer = make()",
        "let algorithm = SignatureAlgorithm.ecdsaP384SHA384",
        "import SwiftSigning\nlet algorithm: SignatureAlgorithm = .ecdsaP384SHA384",
        "let signer = factory.dictatedES256Signer",
    ])
    func mentionsAndLookalikes(source: String) {
        #expect(sites(source).isEmpty)
    }

    @Test("declaring the type is not using it; referring to it inside its own package is")
    func declarationIsNotAUse() {
        #expect(sites("public struct DictatedES256Signer {}").isEmpty)
        #expect(sites("public struct DictatedES256Signer { static let one = DictatedES256Signer() }").count == 1)
    }

    // MARK: - Insecure primitives

    @Test("a member of Insecure is a site, named in full", arguments: [
        ("Insecure.MD5", "let digest = Insecure.MD5.hash(data: data)"),
        ("Insecure.SHA1", "var hasher = Insecure.SHA1()"),
        ("Insecure.SHA1", "let digest = CryptoKit.Insecure.SHA1.hash(data: data)"),
        ("Insecure.MD5Digest", "func hex(_ digest: Insecure.MD5Digest) -> String { \"\" }"),
    ])
    func insecureMember(subject: String, source: String) throws {
        let found = sites(source)
        #expect(found.count == 1)
        let site = try #require(found.first)
        #expect(site.rule == CryptoAlgorithmRule.insecurePrimitive)
        #expect(site.subject == subject)
    }

    @Test("SHA-2 and a lower-case name are not sites", arguments: [
        "let digest = SHA256.hash(data: data)",
        "let flag = insecure.allowed",
        "let space = Insecure.self",
    ])
    func notInsecure(source: String) {
        #expect(sites(source).isEmpty)
    }

    // MARK: - TLS curves

    @Test("a curves list of classical groups reports each group and the missing hybrid")
    func classicalCurvesList() {
        let found = sites("""
        var configuration = TLSConfiguration.makeClientConfiguration()
        configuration.curves = [.x25519, .secp256r1]
        """)
        let classical = found.filter { $0.rule == CryptoAlgorithmRule.tlsClassicalGroup }
        #expect(classical.map(\.subject) == [".x25519", ".secp256r1"])
        #expect(classical.allSatisfy { $0.line == 2 })
        #expect(found.filter { $0.rule == CryptoAlgorithmRule.tlsHybridMissing }.count == 1)
        #expect(found.count == 3)
    }

    @Test("a classical group beside the hybrid is still reported, the hybrid is not missing")
    func hybridWithClassicalFallback() {
        let found = sites("configuration.curves = [.x25519_MLKEM768, .x25519]")
        #expect(found.map(\.rule) == [CryptoAlgorithmRule.tlsClassicalGroup])
        #expect(found.map(\.subject) == [".x25519"])
    }

    @Test("the hybrid with secp384r1 is not a site")
    func hybridWithLargerCurve() {
        #expect(sites("configuration.curves = [.x25519_MLKEM768, .secp384r1]").isEmpty)
    }

    @Test("a list of larger curves alone reports only the missing hybrid")
    func largerCurvesWithoutHybrid() {
        let found = sites("self.tls.configuration.curves = [.secp384r1, .secp521r1]")
        #expect(found.map(\.rule) == [CryptoAlgorithmRule.tlsHybridMissing])
    }

    @Test("an explicitly typed element is read like an implicit one")
    func explicitlyTypedElement() {
        let found = sites("configuration.curves = [NIOTLSCurve.secp256r1, NIOTLSCurve.x25519_MLKEM768]")
        #expect(found.map(\.rule) == [CryptoAlgorithmRule.tlsClassicalGroup])
        #expect(found.map(\.subject) == [".secp256r1"])
    }

    @Test("an assignment the syntax cannot read as a TLS group list is not judged", arguments: [
        "shape.curves = [.bezier, .arc]",
        "configuration.curves = nil",
        "configuration.curves = preferredCurves",
        "configuration.curves = []",
        "configuration.curves = [first, second]",
        "let curves = configuration.curves",
        "configuration.cipherSuites = [.x25519]",
    ])
    func notATLSGroupList(source: String) {
        #expect(sites(source).isEmpty)
    }

    // MARK: - RSA key size

    @Test("an _RSA key size below 3072 written as a literal is a site", arguments: [
        ("2048", "let key = try _RSA.Signing.PrivateKey(keySize: .bits2048)"),
        ("2048", "let key = try _RSA.Encryption.PrivateKey(keySize: .bits2048)"),
        ("1024", "let key = try _RSA.Signing.PrivateKey(unsafeKeySize: .init(bitCount: 1024))"),
        ("2048", "let size = _RSA.Signing.KeySize(bitCount: 2_048)"),
        ("2048", "let key = try _RSA.Signing.PrivateKey(keySize: _RSA.Signing.KeySize(bitCount: 2048))"),
        ("2048", "let key = try _RSA.Signing.PrivateKey(keySize: _RSA.Signing.KeySize.bits2048)"),
        ("1024", "let key = try _RSA.Signing.PrivateKey(keySize: KeySize(bitCount: 0x400))"),
    ])
    func smallRSAKey(bits: String, source: String) throws {
        let found = sites(source)
        #expect(found.count == 1)
        let site = try #require(found.first)
        #expect(site.rule == CryptoAlgorithmRule.rsaKeySize)
        #expect(site.subject == bits)
    }

    @Test("3072, 4096 and sizes the syntax cannot see are not sites", arguments: [
        "let key = try _RSA.Signing.PrivateKey(keySize: .bits3072)",
        "let key = try _RSA.Signing.PrivateKey(keySize: .bits4096)",
        "let key = try _RSA.Encryption.PrivateKey(keySize: .bits3072)",
        "let size = _RSA.Signing.KeySize(bitCount: 3072)",
        "let size = _RSA.Signing.KeySize(bitCount: 4096)",
        "let key = try _RSA.Signing.PrivateKey(keySize: .init(bitCount: 4096))",
        "let key = try _RSA.Signing.PrivateKey(keySize: configuredSize)",
        "let size = _RSA.Signing.KeySize(bitCount: configuredBits)",
        "let key = try _RSA.Signing.PrivateKey(pemRepresentation: pem)",
        "let buffer = Buffer(keySize: .bits2048)",
        "let other = Widget(bitCount: 8)",
    ])
    func notASmallRSAKey(source: String) {
        #expect(sites(source).isEmpty)
    }

    // MARK: - Order

    @Test("sites come back in line then column order")
    func ordered() {
        let found = sites("""
        let digest = Insecure.MD5.hash(data: data)
        let pair = (P256.Signing.PrivateKey(), Curve25519.Signing.PrivateKey())
        """)
        #expect(found.map(\.subject) == ["Insecure.MD5", "P256.Signing", "Curve25519.Signing"])
        #expect(found.map(\.line) == [1, 2, 2])
    }
}
