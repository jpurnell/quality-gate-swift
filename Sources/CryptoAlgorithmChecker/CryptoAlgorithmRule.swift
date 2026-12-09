import Foundation

/// The rule ids `crypto-algorithm` reports under.
///
/// Held in one place so the checker, its tests and `rule-registry.json` name the same strings.
enum CryptoAlgorithmRule {

    /// `P256.Signing`, `P256.KeyAgreement`, `Curve25519.Signing` or `Curve25519.KeyAgreement`;
    /// or SwiftSigning's fenced ES256, `DictatedES256Signer` and `SignatureAlgorithm.ecdsaP256SHA256`.
    static let classicalCurve = "crypto-algorithm.classical-curve"

    /// Any member of CryptoKit / swift-crypto's `Insecure` namespace.
    static let insecurePrimitive = "crypto-algorithm.insecure-primitive"

    /// A TLS `curves` list naming `.x25519` or `.secp256r1`.
    static let tlsClassicalGroup = "crypto-algorithm.tls-classical-group"

    /// A TLS `curves` list that does not name the hybrid group.
    static let tlsHybridMissing = "crypto-algorithm.tls-hybrid-missing"

    /// An `_RSA` key size, written as a literal, below the minimum.
    static let rsaKeySize = "crypto-algorithm.rsa-key-size"

    /// `cryptography-inventory.json` exists and could not be used.
    static let inventoryMalformed = "crypto-algorithm.inventory-malformed"

    /// What the run examined, reported and found covered.
    static let coverage = "crypto-algorithm.coverage"
}
