import Foundation

/// Incremental CRC-32 (IEEE 802.3, the one ZIP uses), slicing-by-8.
/// Fast enough (>1 GB/s in release builds) to never be the bottleneck over Wi‑Fi.
public struct CRC32 {
    private static let table: [UInt32] = {
        var t = [UInt32](repeating: 0, count: 256 * 8)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 { c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1) }
            t[i] = c
        }
        for i in 0..<256 {
            var c = t[i]
            for s in 1..<8 {
                c = t[Int(c & 0xFF)] ^ (c >> 8)
                t[s * 256 + i] = c
            }
        }
        return t
    }()

    private var state: UInt32 = 0xFFFF_FFFF

    public init() {}

    public var checksum: UInt32 { state ^ 0xFFFF_FFFF }

    public mutating func update(_ data: Data) {
        data.withUnsafeBytes { update($0) }
    }

    public mutating func update(_ buffer: UnsafeRawBufferPointer) {
        guard var p = buffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
        var n = buffer.count
        var c = state
        CRC32.table.withUnsafeBufferPointer { (t: UnsafeBufferPointer<UInt32>) in
            while n >= 8 {
                let lo0: UInt32 = UInt32(p[0]) | (UInt32(p[1]) << 8)
                let lo1: UInt32 = (UInt32(p[2]) << 16) | (UInt32(p[3]) << 24)
                let lo: UInt32 = c ^ (lo0 | lo1)
                let hi0: UInt32 = UInt32(p[4]) | (UInt32(p[5]) << 8)
                let hi1: UInt32 = (UInt32(p[6]) << 16) | (UInt32(p[7]) << 24)
                let hi: UInt32 = hi0 | hi1
                let a: UInt32 = t[7 * 256 + Int(lo & 0xFF)] ^ t[6 * 256 + Int((lo >> 8) & 0xFF)]
                let b: UInt32 = t[5 * 256 + Int((lo >> 16) & 0xFF)] ^ t[4 * 256 + Int(lo >> 24)]
                let d: UInt32 = t[3 * 256 + Int(hi & 0xFF)] ^ t[2 * 256 + Int((hi >> 8) & 0xFF)]
                let e: UInt32 = t[1 * 256 + Int((hi >> 16) & 0xFF)] ^ t[Int(hi >> 24)]
                c = (a ^ b) ^ (d ^ e)
                p += 8
                n -= 8
            }
            while n > 0 {
                c = t[Int((c ^ UInt32(p[0])) & 0xFF)] ^ (c >> 8)
                p += 1
                n -= 1
            }
        }
        state = c
    }

    public static func checksum(_ data: Data) -> UInt32 {
        var c = CRC32()
        c.update(data)
        return c.checksum
    }
}
