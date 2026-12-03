import Foundation

/// A streaming, store-only (no compression) ZIP writer with ZIP64 support.
///
/// It never buffers file contents: callers emit the bytes returned from
/// `beginEntry`, then the raw file bytes (passing each chunk to `append`), then
/// the bytes returned from `endEntry`, and finally the bytes from `finish()`.
/// Photos and videos are already compressed, so "store" costs nothing in size
/// and keeps the phone's CPU idle.
///
/// The layout mirrors Go's `archive/zip` (general purpose bit 3 data
/// descriptors, ZIP64 extra fields in the central directory only), which is
/// widely compatible with Windows Explorer, 7-Zip, macOS and Info-ZIP.
public final class ZipStreamWriter {
    private struct Entry {
        let name: [UInt8]
        let dosTime: UInt16
        let dosDate: UInt16
        let offset: UInt64
        var crc: UInt32 = 0
        var size: UInt64 = 0
        var isZip64: Bool { size >= 0xFFFF_FFFF }
    }

    private var entries: [Entry] = []
    private var current: Entry?
    private var crc = CRC32()
    /// Total bytes produced so far (headers + data).
    public private(set) var bytesWritten: UInt64 = 0
    private var finished = false

    public init() {}

    /// Starts a new entry. Returns the local file header to send.
    public func beginEntry(path: String, modified: Date?) -> Data {
        precondition(current == nil, "endEntry() must be called before starting another entry")
        precondition(!finished, "writer already finished")
        let name = Array(path.utf8)
        let (time, date) = ZipStreamWriter.dosDateTime(modified ?? Date(timeIntervalSince1970: 315_532_800))
        let entry = Entry(name: name, dosTime: time, dosDate: date, offset: bytesWritten)
        var h = ByteWriter()
        h.u32(0x0403_4B50)       // local file header signature
        h.u16(20)                // version needed to extract
        h.u16(0x0808)            // flags: data descriptor + UTF-8 names
        h.u16(0)                 // method: store
        h.u16(time)
        h.u16(date)
        h.u32(0)                 // crc (in data descriptor)
        h.u32(0)                 // compressed size (in data descriptor)
        h.u32(0)                 // uncompressed size (in data descriptor)
        h.u16(UInt16(name.count))
        h.u16(0)                 // extra length
        h.bytes(name)
        current = entry
        crc = CRC32()
        bytesWritten += UInt64(h.data.count)
        return h.data
    }

    /// Feeds file content for the current entry. The caller sends `chunk` itself.
    public func append(_ chunk: Data) {
        precondition(current != nil, "beginEntry() must be called first")
        crc.update(chunk)
        current!.size += UInt64(chunk.count)
        bytesWritten += UInt64(chunk.count)
    }

    /// Finishes the current entry. Returns the data descriptor to send.
    public func endEntry() -> Data {
        guard var e = current else { preconditionFailure("no open entry") }
        e.crc = crc.checksum
        var d = ByteWriter()
        d.u32(0x0807_4B50)
        d.u32(e.crc)
        if e.isZip64 {
            d.u64(e.size)
            d.u64(e.size)
        } else {
            d.u32(UInt32(e.size))
            d.u32(UInt32(e.size))
        }
        entries.append(e)
        current = nil
        bytesWritten += UInt64(d.data.count)
        return d.data
    }

    /// Writes the central directory and end records. Returns the bytes to send.
    public func finish() -> Data {
        precondition(current == nil, "endEntry() must be called before finish()")
        precondition(!finished, "already finished")
        finished = true
        let cdStart = bytesWritten
        var w = ByteWriter()
        for e in entries {
            let needsZip64 = e.isZip64 || e.offset >= 0xFFFF_FFFF
            w.u32(0x0201_4B50)               // central directory header signature
            w.u16(needsZip64 ? 45 : 20)      // version made by (MS-DOS / FAT attributes)
            w.u16(needsZip64 ? 45 : 20)      // version needed
            w.u16(0x0808)
            w.u16(0)
            w.u16(e.dosTime)
            w.u16(e.dosDate)
            w.u32(e.crc)
            if needsZip64 {
                w.u32(0xFFFF_FFFF)
                w.u32(0xFFFF_FFFF)
            } else {
                w.u32(UInt32(e.size))
                w.u32(UInt32(e.size))
            }
            w.u16(UInt16(e.name.count))
            w.u16(needsZip64 ? 28 : 0)       // extra length
            w.u16(0)                         // comment length
            w.u16(0)                         // disk number start
            w.u16(0)                         // internal attributes
            w.u32(0)                         // external attributes
            w.u32(needsZip64 ? 0xFFFF_FFFF : UInt32(e.offset))
            w.bytes(e.name)
            if needsZip64 {
                w.u16(0x0001)                // ZIP64 extra field
                w.u16(24)
                w.u64(e.size)
                w.u64(e.size)
                w.u64(e.offset)
            }
        }
        let cdSize = UInt64(w.data.count)
        let cdEnd = cdStart + cdSize
        let count = UInt64(entries.count)
        if count >= 0xFFFF || cdSize >= 0xFFFF_FFFF || cdStart >= 0xFFFF_FFFF {
            // ZIP64 end of central directory record
            w.u32(0x0606_4B50)
            w.u64(44)
            w.u16(45)
            w.u16(45)
            w.u32(0)
            w.u32(0)
            w.u64(count)
            w.u64(count)
            w.u64(cdSize)
            w.u64(cdStart)
            // ZIP64 end of central directory locator
            w.u32(0x0706_4B50)
            w.u32(0)
            w.u64(cdEnd)
            w.u32(1)
        }
        w.u32(0x0605_4B50)                   // end of central directory
        w.u16(0)
        w.u16(0)
        w.u16(UInt16(min(count, 0xFFFF)))
        w.u16(UInt16(min(count, 0xFFFF)))
        w.u32(UInt32(min(cdSize, 0xFFFF_FFFF)))
        w.u32(UInt32(min(cdStart, 0xFFFF_FFFF)))
        w.u16(0)
        bytesWritten += UInt64(w.data.count)
        return w.data
    }

    /// Computes the exact size of the archive this writer will produce for
    /// entries with the given UTF-8 path lengths and file sizes (in order).
    /// Lets the server send a correct `Content-Length` so browsers show progress.
    public static func predictedSize(entries: [(path: String, size: UInt64)]) -> UInt64 {
        var offset: UInt64 = 0
        var central: UInt64 = 0
        for e in entries {
            let nameLen = UInt64(e.path.utf8.count)
            let entryOffset = offset
            offset += 30 + nameLen + e.size
            let zip64 = e.size >= 0xFFFF_FFFF
            offset += zip64 ? 24 : 16
            let needsZip64 = zip64 || entryOffset >= 0xFFFF_FFFF
            central += 46 + nameLen + (needsZip64 ? 28 : 0)
        }
        var total = offset + central + 22
        if entries.count >= 0xFFFF || central >= 0xFFFF_FFFF || offset >= 0xFFFF_FFFF {
            total += 56 + 20
        }
        return total
    }

    static func dosDateTime(_ date: Date) -> (time: UInt16, date: UInt16) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone.current
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = max(1980, min(2107, c.year ?? 1980))
        let hour = c.hour ?? 0
        let minute = c.minute ?? 0
        let second = (c.second ?? 0) / 2
        let month = c.month ?? 1
        let day = c.day ?? 1
        let time = UInt16((hour << 11) | (minute << 5) | second)
        let d = UInt16(((year - 1980) << 9) | (month << 5) | day)
        return (time, d)
    }
}

struct ByteWriter {
    var data = Data()
    mutating func u16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
    mutating func u32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
    mutating func u64(_ v: UInt64) { var x = v.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
    mutating func bytes(_ b: [UInt8]) { data.append(contentsOf: b) }
}
