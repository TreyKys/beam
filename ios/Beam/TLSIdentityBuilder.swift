import Foundation
import CryptoKit
import Security
import Network
import BeamCore

/// Generates an ephemeral ECDSA P-256 `SecIdentity` in memory (stored transiently
/// in the app's keychain with a unique label) containing IPv4 + mDNS Subject
/// Alternative Names so `NWListener` can serve offline HTTPS on port 8443.
public enum TLSIdentityBuilder {

    public struct IdentityBundle {
        public let secIdentity: sec_identity_t
        public let certificateDER: Data
        public let sha256Fingerprint: String
    }

    public static func makeSelfSignedIdentity(ips: [String], hostnames: [String] = ["beam.local", "localhost"]) -> IdentityBundle? {
        let keyAttrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecAttrIsPermanent as String: false
        ]
        var error: Unmanaged<CFError>?
        guard let privateKey = SecKeyCreateRandomKey(keyAttrs as CFDictionary, &error) else {
            return nil
        }
        guard let publicKey = SecKeyCopyPublicKey(privateKey),
              let pubExternal = SecKeyCopyExternalRepresentation(publicKey, &error) as Data?,
              pubExternal.count == 65 else {
            return nil
        }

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
        ) as Data? else {
            return nil
        }

        let certDER = DERCertificate.wrapCertificate(tbsCertificate: tbs, signatureDER: sigDER)
        guard let certificate = SecCertificateCreateWithData(nil, certDER as CFData) else {
            return nil
        }

        // Clean up previous ephemeral Beam identity items and store current pair to obtain a `SecIdentity`.
        let label = "app.beam.transfer.ephemeral-tls"
        SecItemDelete([
            kSecClass as String: kSecClassCertificate,
            kSecAttrLabel as String: label
        ] as CFDictionary)
        SecItemDelete([
            kSecClass as String: kSecClassKey,
            kSecAttrLabel as String: label
        ] as CFDictionary)

        let addKeyStatus = SecItemAdd([
            kSecClass as String: kSecClassKey,
            kSecValueRef as String: privateKey,
            kSecAttrLabel as String: label,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ] as CFDictionary, nil)

        let addCertStatus = SecItemAdd([
            kSecClass as String: kSecClassCertificate,
            kSecValueRef as String: certificate,
            kSecAttrLabel as String: label,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ] as CFDictionary, nil)

        guard addKeyStatus == errSecSuccess || addKeyStatus == errSecDuplicateItem,
              addCertStatus == errSecSuccess || addCertStatus == errSecDuplicateItem else {
            return nil
        }

        var identityRef: CFTypeRef?
        let copyStatus = SecItemCopyMatching([
            kSecClass as String: kSecClassIdentity,
            kSecAttrLabel as String: label,
            kSecReturnRef as String: true
        ] as CFDictionary, &identityRef)

        guard copyStatus == errSecSuccess,
              let cfIdentity = identityRef,
              CFGetTypeID(cfIdentity) == SecIdentityGetTypeID() else {
            return nil
        }
        let secIdentity = (cfIdentity as! SecIdentity)
        guard let nwIdentity = sec_identity_create(secIdentity) else { return nil }

        let digest = SHA256.hash(data: certDER)
        let fp = digest.prefix(8).map { String(format: "%02X", $0) }.joined(separator: ":")
        return IdentityBundle(secIdentity: nwIdentity, certificateDER: certDER, sha256Fingerprint: fp)
    }
}
