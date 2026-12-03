import Foundation

/// Pure-Swift ASN.1 DER encoder and runtime self-signed X.509 v3 ECDSA P-256
/// certificate builder.
///
/// Why this exists:
/// Windows Edge/Chrome require a "Secure Context" (`https://`) to unlock the
/// File System Access API (`window.showDirectoryPicker`), which lets the laptop
/// write 78 GB of photos/videos directly into a folder on disk with resume and
/// zero internet connection.
///
/// By generating a fresh ECDSA P-256 keypair and a valid X.509 v3 certificate
/// containing IP + DNS Subject Alternative Names (SANs) right on the iPhone,
/// Beam serves both `http://` (instant preview + streaming ZIP64) and `https://`
/// (direct folder write, completely offline — works over iPhone Personal Hotspot
/// in the middle of nowhere with zero internet).
public enum DERCertificate {

    /// Builds a self-signed X.509 v3 TBS (To-Be-Signed) DER structure.
    /// - Parameters:
    ///   - commonName: Subject & Issuer Common Name (e.g. "Beam Local Transfer")
    ///   - sanIPv4s: IPv4 strings (e.g. ["192.168.1.23", "172.20.10.1"]) encoded as iPAddress SANs
    ///   - sanDNSNames: DNS names (e.g. ["beam.local"]) encoded as dNSName SANs
    ///   - publicKeyX963: Uncompressed 65-byte ANSI X9.63 P-256 public key (`0x04 || X || Y`)
    ///   - serialBytes: Positive random serial bytes (up to 16 bytes)
    ///   - notBefore: Certificate validity start
    ///   - notAfter: Certificate validity end
    public static func buildTBSCertificate(
        commonName: String,
        sanIPv4s: [String],
        sanDNSNames: [String],
        publicKeyX963: Data,
        serialBytes: [UInt8],
        notBefore: Date,
        notAfter: Date
    ) -> Data {
        precondition(publicKeyX963.count == 65 && publicKeyX963.first == 0x04, "Expected uncompressed P-256 X9.63 key")

        // version [0] EXPLICIT INTEGER (v3 = 2)
        let version = DER.contextExplicit(0, DER.integer([0x02]))

        // serialNumber INTEGER (positive)
        let serial = DER.positiveInteger(serialBytes.isEmpty ? [0x01] : serialBytes)

        // signature AlgorithmIdentifier: ecdsa-with-SHA256 (1.2.840.10045.4.3.2)
        let sigAlg = DER.sequence([
            DER.oid([1, 2, 840, 10045, 4, 3, 2])
        ])

        // issuer & subject Name: CN=<commonName>, O=Beam
        let name = DER.sequence([
            DER.set([
                DER.sequence([
                    DER.oid([2, 5, 4, 10]), // organizationName
                    DER.utf8String("Beam Offline Transfer")
                ])
            ]),
            DER.set([
                DER.sequence([
                    DER.oid([2, 5, 4, 3]),  // commonName
                    DER.utf8String(commonName)
                ])
            ])
        ])

        // validity Validity { notBefore, notAfter }
        let validity = DER.sequence([
            DER.utcOrGeneralizedTime(notBefore),
            DER.utcOrGeneralizedTime(notAfter)
        ])

        // subjectPublicKeyInfo SubjectPublicKeyInfo (id-ecPublicKey + prime256v1)
        let spki = DER.sequence([
            DER.sequence([
                DER.oid([1, 2, 840, 10045, 2, 1]),       // id-ecPublicKey
                DER.oid([1, 2, 840, 10045, 3, 1, 7])     // secp256r1 / prime256v1
            ]),
            DER.bitString([UInt8](publicKeyX963))
        ])

        // X.509 v3 Extensions
        var extList: [Data] = []

        // 1. BasicConstraints (2.5.29.19), critical = true, CA = false
        extList.append(DER.sequence([
            DER.oid([2, 5, 29, 19]),
            DER.boolean(true),
            DER.octetString(DER.sequence([]))
        ]))

        // 2. KeyUsage (2.5.29.15), critical = true, digitalSignature (bit 0)
        // Named bit 0 -> 7 unused bits, byte 0x80
        extList.append(DER.sequence([
            DER.oid([2, 5, 29, 15]),
            DER.boolean(true),
            DER.octetString(DER.bitStringRaw(unusedBits: 7, bytes: [0x80]))
        ]))

        // 3. ExtendedKeyUsage (2.5.29.37): serverAuth (1.3.6.1.5.5.7.3.1)
        extList.append(DER.sequence([
            DER.oid([2, 5, 29, 37]),
            DER.octetString(DER.sequence([
                DER.oid([1, 3, 6, 1, 5, 5, 7, 3, 1])
            ]))
        ]))

        // 4. SubjectAltName (2.5.29.17) — required by modern Chrome/Edge!
        var generalNames: [Data] = []
        for dns in sanDNSNames where !dns.isEmpty {
            // dNSName [2] IMPLICIT IA5String
            generalNames.append(DER.raw(tag: 0x82, content: Array(dns.utf8)))
        }
        for ip in sanIPv4s {
            if let octets = parseIPv4(ip) {
                // iPAddress [7] IMPLICIT OCTET STRING (4 bytes for IPv4)
                generalNames.append(DER.raw(tag: 0x87, content: octets))
            }
        }
        if !generalNames.isEmpty {
            extList.append(DER.sequence([
                DER.oid([2, 5, 29, 17]),
                DER.octetString(DER.sequence(generalNames))
            ]))
        }

        let extensions = DER.contextExplicit(3, DER.sequence(extList))

        return DER.sequence([
            version,
            serial,
            sigAlg,
            name,
            validity,
            name,
            spki,
            extensions
        ])
    }

    /// Wraps a signed `tbsCertificate` and its DER-encoded ECDSA signature into a complete X.509 DER Certificate.
    public static func wrapCertificate(tbsCertificate: Data, signatureDER: Data) -> Data {
        let sigAlg = DER.sequence([
            DER.oid([1, 2, 840, 10045, 4, 3, 2])
        ])
        return DER.sequence([
            tbsCertificate,
            sigAlg,
            DER.bitString([UInt8](signatureDER))
        ])
    }

    /// Encodes DER bytes as PEM with the given header label (e.g. "CERTIFICATE").
    public static func pemEncode(_ der: Data, label: String = "CERTIFICATE") -> String {
        let b64 = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN \(label)-----\n\(b64)\n-----END \(label)-----\n"
    }

    public static func parseIPv4(_ s: String) -> [UInt8]? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var out: [UInt8] = []
        for p in parts {
            guard let b = UInt8(p) else { return nil }
            out.append(b)
        }
        return out
    }
}

/// Minimal ASN.1 DER primitive builders.
public enum DER {
    public static func raw(tag: UInt8, content: [UInt8]) -> Data {
        var out = Data([tag])
        out.append(contentsOf: encodeLength(content.count))
        out.append(contentsOf: content)
        return out
    }

    public static func encodeLength(_ len: Int) -> [UInt8] {
        if len < 0x80 {
            return [UInt8(len)]
        }
        var bytes: [UInt8] = []
        var v = len
        while v > 0 {
            bytes.insert(UInt8(v & 0xFF), at: 0)
            v >>= 8
        }
        return [0x80 | UInt8(bytes.count)] + bytes
    }

    public static func sequence(_ items: [Data]) -> Data {
        var body: [UInt8] = []
        for item in items { body.append(contentsOf: item) }
        return raw(tag: 0x30, content: body)
    }

    public static func set(_ items: [Data]) -> Data {
        var body: [UInt8] = []
        for item in items { body.append(contentsOf: item) }
        return raw(tag: 0x31, content: body)
    }

    public static func contextExplicit(_ tagNumber: UInt8, _ inner: Data) -> Data {
        raw(tag: 0xA0 | (tagNumber & 0x1F), content: [UInt8](inner))
    }

    public static func boolean(_ value: Bool) -> Data {
        raw(tag: 0x01, content: [value ? 0xFF : 0x00])
    }

    public static func integer(_ bytes: [UInt8]) -> Data {
        raw(tag: 0x02, content: bytes)
    }

    public static func positiveInteger(_ rawBytes: [UInt8]) -> Data {
        var b = Array(rawBytes.drop(while: { $0 == 0 }))
        if b.isEmpty { b = [0x01] }
        if (b[0] & 0x80) != 0 { b.insert(0x00, at: 0) }
        return integer(b)
    }

    public static func bitString(_ bytes: [UInt8]) -> Data {
        bitStringRaw(unusedBits: 0, bytes: bytes)
    }

    public static func bitStringRaw(unusedBits: UInt8, bytes: [UInt8]) -> Data {
        raw(tag: 0x03, content: [unusedBits] + bytes)
    }

    public static func octetString(_ inner: Data) -> Data {
        raw(tag: 0x04, content: [UInt8](inner))
    }

    public static func utf8String(_ s: String) -> Data {
        raw(tag: 0x0C, content: Array(s.utf8))
    }

    public static func oid(_ arcs: [UInt64]) -> Data {
        precondition(arcs.count >= 2)
        var body: [UInt8] = [UInt8(arcs[0] * 40 + arcs[1])]
        for arc in arcs.dropFirst(2) {
            if arc == 0 {
                body.append(0)
            } else {
                var sub: [UInt8] = []
                var v = arc
                while v > 0 {
                    sub.insert(UInt8(v & 0x7F), at: 0)
                    v >>= 7
                }
                for i in 0..<(sub.count - 1) {
                    sub[i] |= 0x80
                }
                body.append(contentsOf: sub)
            }
        }
        return raw(tag: 0x06, content: body)
    }

    public static func utcOrGeneralizedTime(_ date: Date) -> Data {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let y = c.year ?? 2026
        let m = c.month ?? 1
        let d = c.day ?? 1
        let hh = c.hour ?? 0
        let mm = c.minute ?? 0
        let ss = c.second ?? 0
        if (1950...2049).contains(y) {
            let s = String(format: "%02d%02d%02d%02d%02d%02dZ", y % 100, m, d, hh, mm, ss)
            return raw(tag: 0x17, content: Array(s.utf8)) // UTCTime
        } else {
            let s = String(format: "%04d%02d%02d%02d%02d%02dZ", y, m, d, hh, mm, ss)
            return raw(tag: 0x18, content: Array(s.utf8)) // GeneralizedTime
        }
    }
}
