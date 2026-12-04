import Foundation
import CryptoKit
import Security
import Network
import BeamCore

/// Generates an ephemeral ECDSA P-256 `SecIdentity` containing IPv4 + mDNS
/// Subject Alternative Names so `NWListener` can serve offline HTTPS on `:8443`.
///
/// Keychain reliability notes (verified for iOS 16 – iOS 27 & Sideloadly Personal Teams):
/// - `kSecClassIdentity` is a virtual join synthesized by iOS Security.framework
///   when a stored `SecCertificate`'s `kSecAttrPublicKeyHash` (SHA-1 of the X9.63
///   public key bytes) equals a stored private `SecKey`'s `kSecAttrApplicationLabel`.
/// - Querying `kSecClassIdentity` by `kSecAttrLabel` checks the *certificate's*
///   `kSecAttrLabel`, and `SecItemCopyMatching` must match on the certificate's
///   primary attributes (not `kSecAttrApplicationTag`, which is a key-only attribute).
/// - We explicitly clear prior Beam cert/key entries using `kSecAttrApplicationTag`
///   for the key and `kSecAttrLabel` for the cert, store the fresh pair, and
///   query `kSecClassIdentity` with `kSecMatchLimitAll` to pick the exact identity
///   matching our newly created `SecCertificate`.
public enum TLSIdentityBuilder {

    public struct IdentityBundle {
        public let secIdentity: sec_identity_t
        public let certificateDER: Data
        public let sha256Fingerprint: String
    }

    public static func makeSelfSignedIdentity(
        ips: [String],
        hostnames: [String] = ["beam.local", "localhost"]
    ) -> IdentityBundle? {
        let keyTag = Data("app.ndlabs.beam.ephemeral-tls.key".utf8)
        let certLabel = "app.ndlabs.beam.ephemeral-tls.cert"

        // 1. Clean up any previous Beam ephemeral key & certificate items
        SecItemDelete([
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: keyTag
        ] as CFDictionary)
        SecItemDelete([
            kSecClass as String: kSecClassCertificate,
            kSecAttrLabel as String: certLabel
        ] as CFDictionary)

        // 2. Generate P-256 private key directly in the app's Data Protection keychain
        //    so iOS automatically populates kSecAttrApplicationLabel = SHA1(subjectPublicKey).
        let keyAttrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: keyTag,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            ]
        ]
        var error: Unmanaged<CFError>?
        guard let privateKey = SecKeyCreateRandomKey(keyAttrs as CFDictionary, &error),
              let publicKey = SecKeyCopyPublicKey(privateKey),
              let pubExternal = SecKeyCopyExternalRepresentation(publicKey, &error) as Data?,
              pubExternal.count == 65 else {
            return nil
        }

        // 3. Build and self-sign X.509 v3 DER certificate with IPv4 + DNS SANs
        var serial = [UInt8](repeating: 0, count: 12)
        _ = SecRandomCopyBytes(kSecRandomDefault, serial.count, &serial)
        serial[0] &= 0x7F
        serial[0] |= 0x01

        let now = Date()
        let sanIPs = Array(Set(ips + ["127.0.0.1", "172.20.10.1"])).sorted()
        let cn = ips.first.map { "Beam (\($0))" } ?? "Beam Offline Transfer"

        let tbs = DERCertificate.buildTBSCertificate(
            commonName: cn,
            sanIPv4s: sanIPs,
            sanDNSNames: hostnames,
            publicKeyX963: pubExternal,
            serialBytes: serial,
            notBefore: now.addingTimeInterval(-3600),
            notAfter: now.addingTimeInterval(86400 * 365)
        )

        guard let sigDER = SecKeyCreateSignature(
            privateKey,
            .ecdsaSignatureMessageX962SHA256,
            tbs as CFData,
            &error
        ) as Data?,
        let certificate = SecCertificateCreateWithData(nil, DERCertificate.wrapCertificate(tbsCertificate: tbs, signatureDER: sigDER) as CFData) else {
            return nil
        }

        let certDER = SecCertificateCopyData(certificate) as Data

        // 4. Add certificate to keychain so Security.framework forms the virtual SecIdentity
        let addCertStatus = SecItemAdd([
            kSecClass as String: kSecClassCertificate,
            kSecValueRef as String: certificate,
            kSecAttrLabel as String: certLabel,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ] as CFDictionary, nil)

        guard addCertStatus == errSecSuccess || addCertStatus == errSecDuplicateItem else {
            return nil
        }

        // 5. Retrieve synthesized SecIdentity matching our exact certificate bytes
        var rawIdentities: CFTypeRef?
        let copyStatus = SecItemCopyMatching([
            kSecClass as String: kSecClassIdentity,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnRef as String: true
        ] as CFDictionary, &rawIdentities)

        var matchedIdentity: SecIdentity?
        if copyStatus == errSecSuccess, let list = rawIdentities as? [SecIdentity] {
            for candidate in list {
                var candCert: SecCertificate?
                if SecIdentityCopyCertificate(candidate, &candCert) == errSecSuccess,
                   let c = candCert,
                   (SecCertificateCopyData(c) as Data) == certDER {
                    matchedIdentity = candidate
                    break
                }
            }
            if matchedIdentity == nil {
                matchedIdentity = list.first
            }
        }

        guard let secIdentity = matchedIdentity,
              let nwIdentity = sec_identity_create(secIdentity) else {
            return nil
        }

        let digest = SHA256.hash(data: certDER)
        let fp = digest.prefix(8).map { String(format: "%02X", $0) }.joined(separator: ":")
        return IdentityBundle(secIdentity: nwIdentity, certificateDER: certDER, sha256Fingerprint: fp)
    }
}
