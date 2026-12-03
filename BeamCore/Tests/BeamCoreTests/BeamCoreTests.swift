import XCTest
@testable import BeamCore

final class CRC32Tests: XCTestCase {
    func testKnownVectors() {
        XCTAssertEqual(CRC32.checksum(Data()), 0)
        XCTAssertEqual(CRC32.checksum(Data("123456789".utf8)), 0xCBF4_3926)
        XCTAssertEqual(CRC32.checksum(Data("The quick brown fox jumps over the lazy dog".utf8)), 0x414F_A339)
    }

    func testIncrementalMatchesOneShot() {
        var bytes = [UInt8](repeating: 0, count: 100_003)
        var seed: UInt32 = 12345
        for i in bytes.indices { seed = seed &* 1_103_515_245 &+ 12345; bytes[i] = UInt8(truncatingIfNeeded: seed >> 16) }
        let data = Data(bytes)
        var inc = CRC32()
        var offset = 0
        for step in [1, 7, 8, 9, 4096, 13, 65536] where offset < data.count {
            let end = min(data.count, offset + step)
            inc.update(data[offset..<end])
            offset = end
        }
        inc.update(data[offset...])
        XCTAssertEqual(inc.checksum, CRC32.checksum(data))
    }
}

final class HTTPParserTests: XCTestCase {
    func testSimpleGet() throws {
        var p = HTTPRequestParser()
        p.feed(Data("GET /api/file?i=12&r=0&name=IMG%201.HEIC HTTP/1.1\r\nHost: 192.168.1.2\r\nUser-Agent: X\r\n\r\n".utf8))
        let r = try XCTUnwrap(p.next())
        XCTAssertEqual(r.method, "GET")
        XCTAssertEqual(r.path, "/api/file")
        XCTAssertEqual(r.query["i"], "12")
        XCTAssertEqual(r.query["name"], "IMG 1.HEIC")
        XCTAssertEqual(r.headers["host"], "192.168.1.2")
        XCTAssertTrue(r.keepAlive)
        XCTAssertNil(try p.next())
    }

    func testSplitDeliveryAndBodyAndPipelining() throws {
        var p = HTTPRequestParser()
        let raw = "POST /api/transferred HTTP/1.1\r\nContent-Length: 11\r\nConnection: close\r\n\r\nhello worldGET / HTTP/1.1\r\n\r\n"
        for b in Data(raw.utf8) {
            p.feed(Data([b]))
        }
        let r1 = try XCTUnwrap(p.next())
        XCTAssertEqual(r1.method, "POST")
        XCTAssertEqual(String(data: r1.body, encoding: .utf8), "hello world")
        XCTAssertFalse(r1.keepAlive)
        let r2 = try XCTUnwrap(p.next())
        XCTAssertEqual(r2.path, "/")
        XCTAssertNil(try p.next())
    }

    func testMalformed() {
        var p = HTTPRequestParser()
        p.feed(Data("NONSENSE\r\n\r\n".utf8))
        XCTAssertThrowsError(try p.next())
    }

    func testHeadersTooLarge() {
        var p = HTTPRequestParser()
        p.feed(Data(repeating: 65, count: HTTPRequestParser.maxHeaderBytes + 1))
        XCTAssertThrowsError(try p.next()) { XCTAssertEqual($0 as? HTTPParseError, .headersTooLarge) }
    }

    func testChunkedFraming() {
        XCTAssertEqual(String(data: Chunked.frame(Data("hello".utf8)), encoding: .utf8), "5\r\nhello\r\n")
        XCTAssertEqual(Chunked.frame(Data(repeating: 0x41, count: 255)).prefix(4), Data("ff\r\n".utf8))
    }

    func testUserAgent() {
        XCTAssertEqual(UserAgent.describe("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/142.0.0.0 Safari/537.36 Edg/142.0.0.0"), "Windows PC · Edge")
        XCTAssertEqual(UserAgent.describe("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/142.0.0.0 Safari/537.36"), "Windows PC · Chrome")
        XCTAssertEqual(UserAgent.describe(nil), "Computer")
    }
}

final class FilePlannerTests: XCTestCase {
    let utc = TimeZone(identifier: "UTC")!

    func date(_ s: String) -> Date {
        let f = ISO8601DateFormatter()
        return f.date(from: s)!
    }

    func testFoldersAndLivePhotoPairing() {
        let planner = FilePlanner(timeZone: utc)
        let items = planner.plan([
            AssetInput(creationDate: date("2026-03-05T10:00:00Z"), isVideo: false, resources: [
                ResourceInput(index: 0, kind: .photo, originalFilename: "IMG_1234.HEIC", size: 2_000_000),
                ResourceInput(index: 1, kind: .live, originalFilename: "IMG_1234.MOV", size: 3_000_000),
            ]),
            AssetInput(creationDate: nil, isVideo: true, resources: [
                ResourceInput(index: 0, kind: .video, originalFilename: "RPReplay.MP4", size: 10),
            ]),
        ])
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].f, "2026/03 March")
        XCTAssertEqual(items[0].files.map(\.n), ["IMG_1234.HEIC", "IMG_1234.MOV"])
        XCTAssertEqual(items[0].m, "p")
        XCTAssertEqual(items[1].f, "Undated")
        XCTAssertEqual(items[1].m, "v")
    }

    func testCollisionsAreCaseInsensitiveAndKeepPairsTogether() {
        let planner = FilePlanner(timeZone: utc)
        let d = date("2025-12-31T23:00:00Z")
        let items = planner.plan([
            AssetInput(creationDate: d, isVideo: false, resources: [
                ResourceInput(index: 0, kind: .photo, originalFilename: "IMG_0001.HEIC", size: 1),
            ]),
            AssetInput(creationDate: d, isVideo: false, resources: [
                ResourceInput(index: 0, kind: .photo, originalFilename: "img_0001.heic", size: 1),
                ResourceInput(index: 1, kind: .live, originalFilename: "img_0001.mov", size: 1),
            ]),
            AssetInput(creationDate: d, isVideo: false, resources: [
                ResourceInput(index: 0, kind: .photo, originalFilename: "IMG_0001.HEIC", size: 1),
            ]),
        ])
        XCTAssertEqual(items[0].files.map(\.n), ["IMG_0001.HEIC"])
        XCTAssertEqual(items[1].files.map(\.n), ["img_0001 (2).heic", "img_0001 (2).mov"])
        XCTAssertEqual(items[2].files.map(\.n), ["IMG_0001 (3).HEIC"])
    }

    func testEditedNamesAndDeterminism() {
        let planner = FilePlanner(timeZone: utc)
        let input = [
            AssetInput(creationDate: date("2024-07-01T00:00:00Z"), isVideo: false, resources: [
                ResourceInput(index: 0, kind: .photo, originalFilename: "IMG_5.HEIC", size: 1),
                ResourceInput(index: 2, kind: .photoEdited, originalFilename: "FullSizeRender.heic", size: 1),
                ResourceInput(index: 3, kind: .live, originalFilename: "IMG_5.MOV", size: 1),
                ResourceInput(index: 4, kind: .liveEdited, originalFilename: "FullSizeRender.mov", size: 1),
            ]),
        ]
        let a = planner.plan(input)
        XCTAssertEqual(a[0].files.map(\.n), ["IMG_5.HEIC", "IMG_5_edited.heic", "IMG_5.MOV", "IMG_5_edited.mov"])
        XCTAssertEqual(a[0].files.map(\.r), [0, 2, 3, 4])
        XCTAssertEqual(a, planner.plan(input))
    }

    func testSanitize() {
        XCTAssertEqual(FilePlanner.sanitize("a:b?c*.jpg"), "a_b_c_.jpg")
        XCTAssertEqual(FilePlanner.sanitize("CON.jpg"), "_CON.jpg")
        XCTAssertEqual(FilePlanner.sanitize("trailing. "), "trailing")
        XCTAssertEqual(FilePlanner.sanitize("Café 🎉.HEIC"), "Café 🎉.HEIC")
    }

    func testManifestJSONRoundTrip() throws {
        let m = Manifest(sid: "abc", device: "iPhone", items: FilePlanner(timeZone: utc).plan([
            AssetInput(creationDate: date("2024-07-01T00:00:00Z"), isVideo: false, resources: [
                ResourceInput(index: 0, kind: .photo, originalFilename: "IMG_5.HEIC", size: 42),
            ]),
        ]))
        let data = try JSONEncoder().encode(m)
        XCTAssertEqual(try JSONDecoder().decode(Manifest.self, from: data), m)
        let json = String(data: data, encoding: .utf8)!
        XCTAssertTrue(json.contains("\"k\":\"photo\""))
    }
}

final class ZipTests: XCTestCase {
    /// Writes a ZIP with the streaming writer, then validates it with external tools.
    func writeZip(_ files: [(String, Data)], to url: URL) throws -> UInt64 {
        let w = ZipStreamWriter()
        var out = Data()
        let mod = ISO8601DateFormatter().date(from: "2026-03-05T10:00:00Z")
        for (name, data) in files {
            out.append(w.beginEntry(path: name, modified: mod))
            // Feed in odd-sized chunks like a network stream would.
            var i = 0
            while i < data.count {
                let end = min(data.count, i + 7777)
                let chunk = data[i..<end]
                w.append(Data(chunk))
                out.append(chunk)
                i = end
            }
            out.append(w.endEntry())
        }
        out.append(w.finish())
        XCTAssertEqual(UInt64(out.count), w.bytesWritten)
        XCTAssertEqual(UInt64(out.count), ZipStreamWriter.predictedSize(entries: files.map { ($0.0, UInt64($0.1.count)) }))
        try out.write(to: url)
        return UInt64(out.count)
    }

    func run(_ args: [String]) throws -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        let out = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: out, encoding: .utf8) ?? "")
    }

    func testSmallArchiveValidatesWithPythonAndUnzip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("beamzip-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("t.zip")
        var big = Data(count: 300_000)
        for i in 0..<big.count { big[i] = UInt8(truncatingIfNeeded: i &* 31) }
        _ = try writeZip([
            ("2026/03 March/IMG_1.HEIC", Data("hello".utf8)),
            ("2026/03 March/Café 🎉.MOV", big),
            ("Undated/empty.jpg", Data()),
        ], to: url)

        let script = """
        import zipfile, sys, zlib
        z = zipfile.ZipFile(sys.argv[1])
        assert z.testzip() is None
        names = z.namelist()
        assert names == ['2026/03 March/IMG_1.HEIC', '2026/03 March/Caf\\u00e9 \\U0001f389.MOV', 'Undated/empty.jpg'], names
        assert z.read(names[0]) == b'hello'
        assert len(z.read(names[1])) == 300000
        assert z.getinfo(names[0]).date_time[:3] in ((2026,3,5),(2026,3,4),(2026,3,6))
        print('OK')
        """
        let (code, out) = try run(["python3", "-c", script, url.path])
        XCTAssertEqual(code, 0, out)
        if (try? run(["unzip", "-v"]))?.0 == 0 {
            let (c2, o2) = try run(["unzip", "-tq", url.path])
            XCTAssertEqual(c2, 0, o2)
        }
    }

    /// A >4 GiB entry forces ZIP64. Streams zeros through the writer (not to disk)
    /// except for the headers, then checks structure via a sparse file.
    func testZip64LargeEntry() throws {
        guard ProcessInfo.processInfo.environment["BEAM_SKIP_ZIP64"] == nil else { throw XCTSkip("skipped") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("beamzip64-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("big.zip")
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        let fh = try FileHandle(forWritingTo: url)
        let w = ZipStreamWriter()
        let size: UInt64 = 4 * 1024 * 1024 * 1024 + 12345
        let entries: [(String, UInt64)] = [("a.txt", 3), ("big/huge.mov", size), ("z.txt", 2)]

        fh.write(w.beginEntry(path: "a.txt", modified: nil)); fh.write(Data("abc".utf8)); w.append(Data("abc".utf8)); fh.write(w.endEntry())

        fh.write(w.beginEntry(path: "big/huge.mov", modified: nil))
        let chunk = Data(count: 8 * 1024 * 1024)
        var remaining = size
        while remaining > 0 {
            let n = Int(min(UInt64(chunk.count), remaining))
            let c = n == chunk.count ? chunk : chunk.prefix(n)
            w.append(c)
            // Keep the file sparse: seek instead of writing zeros.
            try fh.seek(toOffset: try fh.offset() + UInt64(n))
            remaining -= UInt64(n)
        }
        fh.write(w.endEntry())
        fh.write(w.beginEntry(path: "z.txt", modified: nil)); fh.write(Data("zz".utf8)); w.append(Data("zz".utf8)); fh.write(w.endEntry())
        fh.write(w.finish())
        try fh.close()

        XCTAssertEqual(w.bytesWritten, ZipStreamWriter.predictedSize(entries: entries))
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attrs[.size] as? NSNumber)?.uint64Value, w.bytesWritten)

        let script = """
        import zipfile, sys, zlib
        z = zipfile.ZipFile(sys.argv[1])
        i = z.getinfo('big/huge.mov')
        assert i.file_size == \(size), i.file_size
        assert z.read('a.txt') == b'abc'
        assert z.read('z.txt') == b'zz'
        # CRC of 4GiB+12345 zero bytes, computed incrementally
        c = 0
        block = bytes(8*1024*1024)
        rem = \(size)
        while rem > 0:
            n = min(len(block), rem)
            c = zlib.crc32(block[:n] if n < len(block) else block, c)
            rem -= n
        assert i.CRC == c, (hex(i.CRC), hex(c))
        print('OK')
        """
        let (code, out) = try run(["python3", "-c", script, url.path])
        XCTAssertEqual(code, 0, out)
    }

    func testPredictedSizeManyEntriesUsesZip64End() {
        let entries = (0..<70_000).map { ("f\($0).jpg", UInt64(1)) }
        let w = ZipStreamWriter()
        for (n, _) in entries {
            _ = w.beginEntry(path: n, modified: nil)
            w.append(Data([1]))
            _ = w.endEntry()
        }
        _ = w.finish()
        XCTAssertEqual(w.bytesWritten, ZipStreamWriter.predictedSize(entries: entries))
    }
}

final class DERCertificateTests: XCTestCase {
    func run(_ args: [String]) throws -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        let out = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: out, encoding: .utf8) ?? "")
    }

    func testSelfSignedCertVerifiesWithOpenSSL() throws {
        guard (try? run(["openssl", "version"]))?.0 == 0 else { throw XCTSkip("openssl unavailable") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("beamcert-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let keyPath = dir.appendingPathComponent("key.pem").path
        let pubHexScript = """
        import subprocess, sys
        subprocess.run(['openssl','ecparam','-name','prime256v1','-genkey','-noout','-out', sys.argv[1]], check=True)
        out = subprocess.check_output(['openssl','ec','-in', sys.argv[1],'-pubout','-outform','DER'], stderr=subprocess.DEVNULL)
        # Uncompressed P-256 point is the final 65 bytes of SubjectPublicKeyInfo DER
        assert len(out[-65:]) == 65 and out[-65] == 4
        print(out[-65:].hex())
        """
        let (c1, hexOut) = try run(["python3", "-c", pubHexScript, keyPath])
        XCTAssertEqual(c1, 0, hexOut)
        let hex = hexOut.trimmingCharacters(in: .whitespacesAndNewlines)
        var pubBytes: [UInt8] = []
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            pubBytes.append(UInt8(hex[idx..<next], radix: 16)!)
            idx = next
        }

        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let tbs = DERCertificate.buildTBSCertificate(
            commonName: "Beam Local (192.168.1.23)",
            sanIPv4s: ["192.168.1.23", "172.20.10.1"],
            sanDNSNames: ["beam.local"],
            publicKeyX963: Data(pubBytes),
            serialBytes: [0x91, 0xA2, 0xB3, 0xC4, 0xD5, 0xE6, 0x07, 0x18],
            notBefore: now.addingTimeInterval(-3600),
            notAfter: now.addingTimeInterval(86400 * 365)
        )
        let tbsFile = dir.appendingPathComponent("tbs.der")
        let sigFile = dir.appendingPathComponent("sig.der")
        let certFile = dir.appendingPathComponent("cert.pem")
        try tbs.write(to: tbsFile)

        let (c2, o2) = try run(["openssl", "dgst", "-sha256", "-sign", keyPath, "-out", sigFile.path, tbsFile.path])
        XCTAssertEqual(c2, 0, o2)
        let sigDER = try Data(contentsOf: sigFile)

        let certDER = DERCertificate.wrapCertificate(tbsCertificate: tbs, signatureDER: sigDER)
        try DERCertificate.pemEncode(certDER).write(to: certFile, atomically: true, encoding: .utf8)

        let (c3, textOut) = try run(["openssl", "x509", "-in", certFile.path, "-noout", "-text"])
        XCTAssertEqual(c3, 0, textOut)
        XCTAssertTrue(textOut.contains("IP Address:192.168.1.23"), textOut)
        XCTAssertTrue(textOut.contains("IP Address:172.20.10.1"), textOut)
        XCTAssertTrue(textOut.contains("DNS:beam.local"), textOut)
        XCTAssertTrue(textOut.contains("TLS Web Server Authentication"), textOut)

        let (c4, verifyOut) = try run(["openssl", "verify", "-CAfile", certFile.path, certFile.path])
        XCTAssertEqual(c4, 0, verifyOut)
    }
}

final class ControlConfigTests: XCTestCase {
    func testKillSwitchAndForceUpdateAndOptionalBanner() throws {
        var cfg = AppControlConfig(
            status: .active,
            minSupportedVersion: "1.0.0",
            latestVersion: "1.2.0",
            forceUpdate: false,
            downloadURL: "https://neurodevlabs.cloud/beam/",
            bannerMessage: "Beam 1.2 is out with ProRes optimizations."
        )

        // Optional update + banner when installed 1.0.0 >= minSupportedVersion 1.0.0
        XCTAssertEqual(
            AppControlEvaluator.evaluate(config: cfg, installedVersion: "1.0.0"),
            .allowed(updateAvailable: true, banner: "Beam 1.2 is out with ProRes optimizations.", downloadURL: "https://neurodevlabs.cloud/beam/", latestVersion: "1.2.0")
        )

        // Force update when minSupportedVersion is raised
        cfg.minSupportedVersion = "1.1.0"
        if case .blockedForceUpdate(let cur, let req, let latest, _, _) = AppControlEvaluator.evaluate(config: cfg, installedVersion: "1.0.0") {
            XCTAssertEqual(cur, "1.0.0")
            XCTAssertEqual(req, "1.1.0")
            XCTAssertEqual(latest, "1.2.0")
        } else {
            XCTFail("Expected blockedForceUpdate")
        }

        // Instant kill switch when status == .deactivated
        cfg.status = .deactivated
        cfg.deactivationTitle = "Session Revoked by ND Labs"
        cfg.deactivationMessage = "Please update at neurodevlabs.cloud/beam."
        XCTAssertEqual(
            AppControlEvaluator.evaluate(config: cfg, installedVersion: "2.0.0"),
            .blockedDeactivated(title: "Session Revoked by ND Labs", message: "Please update at neurodevlabs.cloud/beam.", actionURL: "https://neurodevlabs.cloud/beam/")
        )

        // JSON round-trip
        let encoded = try JSONEncoder().encode(cfg)
        let decoded = try JSONDecoder().decode(AppControlConfig.self, from: encoded)
        XCTAssertEqual(decoded, cfg)
    }
}

