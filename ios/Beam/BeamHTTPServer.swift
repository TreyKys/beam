import Foundation
import Network
import Photos
import BeamCore

/// Dual-listener zero-internet LAN/Hotspot transfer server running on the iPhone.
///
/// - Port 8080 (`http://`): zero-warning instant browser access, thumbnails,
///   manifest, and streaming store-only ZIP64 downloads (even >78 GB).
/// - Port 8443 (`https://` with runtime self-signed ECDSA P-256 SAN cert):
///   offline Secure Context for Chrome/Edge's `showDirectoryPicker()`, writing
///   every photo & video directly into `YYYY/MM Month/` folders on Windows with
///   instant skip-existing resume and zero internet required.
public final class BeamHTTPServer: @unchecked Sendable {

    public struct LiveMetrics: Equatable, Sendable {
        public var isRunning: Bool = false
        public var httpPort: UInt16 = 8080
        public var httpsPort: UInt16 = 8443
        public var tlsAvailable: Bool = false
        public var tlsFingerprint: String = ""
        public var connectedClient: String? = nil
        public var activeStreams: Int = 0
        public var bytesSentSession: Int64 = 0
        public var filesSentSession: Int = 0
        public var throughputBytesPerSec: Double = 0
    }

    private let vault: PhotoVault
    private let remoteControl: RemoteControlManager
    private let queue = DispatchQueue(label: "app.beam.server", qos: .userInitiated)
    private var httpListener: NWListener?
    private var httpsListener: NWListener?
    private var pairingPIN: String = ""
    private var allowCloudOriginals: Bool = false
    private var cleanupEnabled: Bool = false

    private var metrics = LiveMetrics()
    private var speedWindow: [(TimeInterval, Int64)] = []
    private var speedTimer: DispatchSourceTimer?

    public var onMetricsUpdate: ((LiveMetrics) -> Void)?
    public var onCleanupModeChanged: ((Bool) -> Void)?

    public init(vault: PhotoVault, remoteControl: RemoteControlManager) {
        self.vault = vault
        self.remoteControl = remoteControl
    }

    public func setAllowCloudOriginals(_ allow: Bool) {
        queue.async { self.allowCloudOriginals = allow }
    }

    public func setCleanupEnabled(_ enabled: Bool) {
        queue.async {
            self.cleanupEnabled = enabled
            if !enabled {
                self.vault.clearVerified()
            }
            self.publishMetrics()
        }
    }

    public func regeneratePIN() -> String {
        let pin = String(format: "%04d", Int.random(in: 1000...9999))
        queue.async { self.pairingPIN = pin }
        return pin
    }

    public func start(ips: [String], pin: String, httpPort: UInt16 = 8080, httpsPort: UInt16 = 8443) {
        queue.async {
            self.stopLocked()
            self.pairingPIN = pin

            // 1. Plain HTTP listener (port 8080) + Bonjour `_http._tcp` (`beam.local`)
            let tcpPlain = NWProtocolTCP.Options()
            tcpPlain.enableKeepalive = true
            tcpPlain.noDelay = true
            let plainParams = NWParameters(tls: nil, tcp: tcpPlain)
            plainParams.allowLocalEndpointReuse = true

            if let listener = try? NWListener(using: plainParams, on: NWEndpoint.Port(rawValue: httpPort)!) {
                listener.service = NWListener.Service(name: "Beam", type: "_http._tcp")
                listener.newConnectionHandler = { [weak self] conn in
                    self?.accept(conn)
                }
                listener.stateUpdateHandler = { [weak self] state in
                    if case .ready = state, let actual = listener.port?.rawValue {
                        self?.metrics.httpPort = actual
                        self?.metrics.isRunning = true
                        self?.publishMetrics()
                    }
                }
                listener.start(queue: self.queue)
                self.httpListener = listener
            }

            // 2. Offline HTTPS listener (port 8443) with runtime ECDSA P-256 SAN cert
            if let identity = TLSIdentityBuilder.makeSelfSignedIdentity(ips: ips) {
                let tlsOpts = NWProtocolTLS.Options()
                sec_protocol_options_set_local_identity(tlsOpts.securityProtocolOptions, identity.secIdentity)
                sec_protocol_options_set_min_tls_protocol_version(tlsOpts.securityProtocolOptions, .TLSv12)

                let tcpTLS = NWProtocolTCP.Options()
                tcpTLS.enableKeepalive = true
                tcpTLS.noDelay = true
                let tlsParams = NWParameters(tls: tlsOpts, tcp: tcpTLS)
                tlsParams.allowLocalEndpointReuse = true

                if let secureListener = try? NWListener(using: tlsParams, on: NWEndpoint.Port(rawValue: httpsPort)!) {
                    secureListener.newConnectionHandler = { [weak self] conn in
                        self?.accept(conn)
                    }
                    secureListener.stateUpdateHandler = { [weak self] state in
                        if case .ready = state, let actual = secureListener.port?.rawValue {
                            self?.metrics.httpsPort = actual
                            self?.metrics.tlsAvailable = true
                            self?.metrics.tlsFingerprint = identity.sha256Fingerprint
                            self?.publishMetrics()
                        }
                    }
                    secureListener.start(queue: self.queue)
                    self.httpsListener = secureListener
                }
            }

            self.startSpeedSamplerLocked()
            self.metrics.isRunning = true
            self.publishMetrics()
        }
    }

    public func stop() {
        queue.async {
            self.stopLocked()
            self.publishMetrics()
        }
    }

    private func stopLocked() {
        speedTimer?.cancel()
        speedTimer = nil
        httpListener?.cancel()
        httpsListener?.cancel()
        httpListener = nil
        httpsListener = nil
        metrics.isRunning = false
        metrics.tlsAvailable = false
        metrics.activeStreams = 0
        metrics.throughputBytesPerSec = 0
    }

    private func startSpeedSamplerLocked() {
        speedTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.5, repeating: 0.5)
        t.setEventHandler { [weak self] in
            guard let self = self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            self.speedWindow.removeAll { now - $0.0 > 2.5 }
            let bytes = self.speedWindow.reduce(Int64(0)) { $0 + $1.1 }
            let span: Double
            if let oldest = self.speedWindow.first?.0 {
                span = max(0.5, now - oldest)
            } else {
                span = 1.0
            }
            let rate = self.speedWindow.isEmpty ? 0 : Double(bytes) / span
            if abs(rate - self.metrics.throughputBytesPerSec) > 1024 || (rate == 0 && self.metrics.throughputBytesPerSec != 0) {
                self.metrics.throughputBytesPerSec = rate
                self.publishMetrics()
            }
        }
        t.resume()
        speedTimer = t
    }

    fileprivate func recordBytesSent(_ count: Int) {
        guard count > 0 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        metrics.bytesSentSession += Int64(count)
        speedWindow.append((now, Int64(count)))
    }

    fileprivate func recordClient(_ ua: String?) {
        let desc = UserAgent.describe(ua)
        if metrics.connectedClient != desc {
            metrics.connectedClient = desc
            publishMetrics()
        }
    }

    fileprivate func adjustActiveStreams(_ delta: Int, completedFile: Bool = false) {
        metrics.activeStreams = max(0, metrics.activeStreams + delta)
        if completedFile { metrics.filesSentSession += 1 }
        publishMetrics()
    }

    private func publishMetrics() {
        let snap = metrics
        if let cb = onMetricsUpdate {
            DispatchQueue.main.async { cb(snap) }
        }
    }

    // MARK: - Connection lifecycle

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        var parser = HTTPRequestParser()
        var peerClosed = false

        func drainNextRequest() {
            do {
                if let req = try parser.next() {
                    self.handle(req, on: conn) { keepOpen in
                        self.queue.async {
                            if keepOpen && !peerClosed {
                                drainNextRequest()
                            } else {
                                conn.cancel()
                            }
                        }
                    }
                    return
                }
            } catch {
                conn.cancel()
                return
            }

            if peerClosed {
                conn.cancel()
                return
            }

            conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
                guard let self = self else { conn.cancel(); return }
                if let data = data, !data.isEmpty {
                    parser.feed(data)
                }
                if isComplete || error != nil {
                    peerClosed = true
                }
                if error != nil && (data == nil || data!.isEmpty) {
                    conn.cancel()
                    return
                }
                drainNextRequest()
            }
        }

        drainNextRequest()
    }

    // MARK: - Routing & CORS / Chrome LNA headers

    private static func commonHeaders(keepAlive: Bool) -> [(String, String)] {
        [
            ("Access-Control-Allow-Origin", "*"),
            ("Access-Control-Allow-Methods", "GET, POST, OPTIONS"),
            ("Access-Control-Allow-Headers", "Content-Type, X-Beam-Pin"),
            ("Access-Control-Allow-Private-Network", "true"),
            ("Cache-Control", "no-store"),
            ("Connection", keepAlive ? "keep-alive" : "close")
        ]
    }

    private func checkPIN(_ req: HTTPRequest) -> Bool {
        if pairingPIN.isEmpty { return true }
        let supplied = req.query["pin"] ?? req.headers["x-beam-pin"] ?? ""
        return supplied == pairingPIN
    }

    private static let faviconSVG = Data(
        "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 36 36\"><rect width=\"36\" height=\"36\" rx=\"8\" fill=\"#39FF14\"/><polygon points=\"19.5 5 7.5 20 18 20 16.5 31 28.5 16 18 16 19.5 5\" fill=\"#09090B\"/></svg>".utf8
    )

    private func handle(_ req: HTTPRequest, on conn: NWConnection, done: @escaping (Bool) -> Void) {
        recordClient(req.headers["user-agent"])

        if req.method == "OPTIONS" {
            sendSimple(conn: conn, status: 204, contentType: "text/plain", body: Data(), keepAlive: req.keepAlive, done: done)
            return
        }

        switch req.path {
        case "/", "/index.html":
            let html = Self.loadWebAsset(named: "index", ext: "html")
            sendSimple(conn: conn, status: 200, contentType: "text/html; charset=utf-8", body: html, keepAlive: req.keepAlive, done: done)

        case "/favicon.ico", "/favicon.svg":
            sendSimple(conn: conn, status: 200, contentType: "image/svg+xml", body: Self.faviconSVG, keepAlive: req.keepAlive, done: done)

        case "/api/ping":
            let sum = vault.currentSummary()
            let (eval, cfg) = remoteControl.currentSnapshot()
            let blocked: Bool
            var blockReason = ""
            switch eval {
            case .allowed:
                blocked = false
            case .blockedDeactivated(let title, let msg, _):
                blocked = true
                blockReason = "\(title) — \(msg)"
            case .blockedForceUpdate(_, let reqVer, _, _, _):
                blocked = true
                blockReason = "Update required (minimum v\(reqVer))"
            }
            let info: [String: Any] = [
                "ok": !blocked,
                "blocked": blocked,
                "blockReason": blockReason,
                "publisher": "Product of ND Labs",
                "appVersion": remoteControl.versionString,
                "latestVersion": cfg.latestVersion,
                "downloadURL": cfg.downloadURL,
                "bannerMessage": cfg.bannerMessage ?? "",
                "sid": sum.sessionID,
                "photos": sum.photoCount,
                "videos": sum.videoCount,
                "files": sum.totalFiles,
                "bytes": sum.totalBytes,
                "httpPort": metrics.httpPort,
                "httpsPort": metrics.httpsPort,
                "tls": metrics.tlsAvailable,
                "pinRequired": !pairingPIN.isEmpty,
                "cleanupEnabled": cleanupEnabled,
                "verified": cleanupEnabled ? vault.verifiedCount() : 0
            ]
            let body = (try? JSONSerialization.data(withJSONObject: info)) ?? Data("{}".utf8)
            sendSimple(conn: conn, status: 200, contentType: "application/json", body: body, keepAlive: req.keepAlive, done: done)

        case "/api/control-sync":
            guard req.method == "POST" else {
                sendSimple(conn: conn, status: 405, contentType: "application/json", body: Data("{\"error\":\"method_not_allowed\"}".utf8), keepAlive: req.keepAlive, done: done)
                return
            }
            let accepted = remoteControl.applyIncomingJSON(req.body)
            let resp = Data("{\"accepted\":\(accepted)}".utf8)
            sendSimple(conn: conn, status: accepted ? 200 : 400, contentType: "application/json", body: resp, keepAlive: req.keepAlive, done: done)

        case "/api/manifest":
            if case .allowed = remoteControl.currentSnapshot().0 {} else {
                sendSimple(conn: conn, status: 410, contentType: "application/json", body: Data("{\"error\":\"app_deactivated_or_outdated\"}".utf8), keepAlive: false, done: done)
                return
            }
            guard checkPIN(req) else {
                sendSimple(conn: conn, status: 403, contentType: "application/json", body: Data("{\"error\":\"invalid_pin\"}".utf8), keepAlive: req.keepAlive, done: done)
                return
            }
            let data = vault.currentManifestJSON()
            sendSimple(conn: conn, status: 200, contentType: "application/json", body: data, keepAlive: req.keepAlive, done: done)

        case "/api/thumb":
            let keepOpen = req.keepAlive
            guard checkPIN(req), let idx = Int(req.query["i"] ?? "") else {
                sendSimple(conn: conn, status: 403, contentType: "text/plain", body: Data("Forbidden".utf8), keepAlive: keepOpen, done: done)
                return
            }
            Task {
                if let jpg = await self.vault.thumbnailJPEG(itemIndex: idx) {
                    self.queue.async {
                        self.sendSimple(conn: conn, status: 200, contentType: "image/jpeg", body: jpg, keepAlive: keepOpen, done: done)
                    }
                } else {
                    self.queue.async {
                        self.sendSimple(conn: conn, status: 404, contentType: "text/plain", body: Data("No thumbnail".utf8), keepAlive: keepOpen, done: done)
                    }
                }
            }

        case "/api/file":
            if case .allowed = remoteControl.currentSnapshot().0 {} else {
                sendSimple(conn: conn, status: 410, contentType: "application/json", body: Data("{\"error\":\"app_deactivated_or_outdated\"}".utf8), keepAlive: false, done: done)
                return
            }
            guard checkPIN(req),
                  let i = Int(req.query["i"] ?? ""),
                  let r = Int(req.query["r"] ?? ""),
                  let (_, resource, mf) = vault.lookup(itemIndex: i, resourceIndex: r) else {
                sendSimple(conn: conn, status: 404, contentType: "application/json", body: Data("{\"error\":\"not_found\"}".utf8), keepAlive: req.keepAlive, done: done)
                return
            }
            streamSingleResource(conn: conn, resource: resource, manifestFile: mf, keepAlive: req.keepAlive, done: done)

        case "/api/zip":
            if case .allowed = remoteControl.currentSnapshot().0 {} else {
                sendSimple(conn: conn, status: 410, contentType: "text/plain", body: Data("App deactivated or update required by ND Labs".utf8), keepAlive: false, done: done)
                return
            }
            guard checkPIN(req) else {
                sendSimple(conn: conn, status: 403, contentType: "text/plain", body: Data("Invalid PIN".utf8), keepAlive: false, done: done)
                return
            }
            let filterIds: Set<Int>? = req.query["items"].map { raw in
                Set(raw.split(separator: ",").compactMap { Int($0) })
            }
            streamZipArchive(conn: conn, filterIds: filterIds, done: done)

        case "/api/verified":
            guard req.method == "POST", checkPIN(req) else {
                sendSimple(conn: conn, status: 403, contentType: "application/json", body: Data("{\"error\":\"forbidden\"}".utf8), keepAlive: req.keepAlive, done: done)
                return
            }
            guard cleanupEnabled else {
                let disabledResp = Data("{\"verified\":0,\"cleanupEnabled\":false}".utf8)
                sendSimple(conn: conn, status: 200, contentType: "application/json", body: disabledResp, keepAlive: req.keepAlive, done: done)
                return
            }
            struct VerifiedPayload: Decodable { let sid: String; let items: [Int] }
            guard let payload = try? JSONDecoder().decode(VerifiedPayload.self, from: req.body),
                  payload.sid == vault.currentSummary().sessionID else {
                sendSimple(conn: conn, status: 409, contentType: "application/json", body: Data("{\"error\":\"session_mismatch\"}".utf8), keepAlive: req.keepAlive, done: done)
                return
            }
            let totalVerified = vault.markVerified(itemIndices: payload.items)
            publishMetrics()
            let resp = Data("{\"verified\":\(totalVerified),\"cleanupEnabled\":true}".utf8)
            sendSimple(conn: conn, status: 200, contentType: "application/json", body: resp, keepAlive: req.keepAlive, done: done)

        case "/api/cleanup-mode":
            guard req.method == "POST", checkPIN(req) else {
                sendSimple(conn: conn, status: 403, contentType: "application/json", body: Data("{\"error\":\"forbidden\"}".utf8), keepAlive: req.keepAlive, done: done)
                return
            }
            struct ModePayload: Decodable { let enabled: Bool }
            guard let payload = try? JSONDecoder().decode(ModePayload.self, from: req.body) else {
                sendSimple(conn: conn, status: 400, contentType: "application/json", body: Data("{\"error\":\"bad_request\"}".utf8), keepAlive: req.keepAlive, done: done)
                return
            }
            self.cleanupEnabled = payload.enabled
            if !payload.enabled { self.vault.clearVerified() }
            if let cb = self.onCleanupModeChanged {
                DispatchQueue.main.async { cb(payload.enabled) }
            }
            publishMetrics()
            let modeResp = Data("{\"cleanupEnabled\":\(payload.enabled)}".utf8)
            sendSimple(conn: conn, status: 200, contentType: "application/json", body: modeResp, keepAlive: req.keepAlive, done: done)

        default:
            sendSimple(conn: conn, status: 404, contentType: "text/plain", body: Data("Not Found".utf8), keepAlive: req.keepAlive, done: done)
        }
    }

    private func sendSimple(
        conn: NWConnection,
        status: Int,
        contentType: String,
        body: Data,
        keepAlive: Bool,
        done: @escaping (Bool) -> Void
    ) {
        var headers = Self.commonHeaders(keepAlive: keepAlive)
        headers.append(("Content-Type", contentType))
        headers.append(("Content-Length", "\(body.count)"))
        var packet = HTTPResponseHead(status: status, headers: headers).serialized()
        packet.append(body)
        conn.send(content: packet, completion: .contentProcessed { [weak self] err in
            self?.queue.async {
                self?.recordBytesSent(body.count)
                done(err == nil && keepAlive)
            }
        })
    }

    // MARK: - Zero-buffering single-file stream with TCP backpressure

    private func streamSingleResource(
        conn: NWConnection,
        resource: PHAssetResource,
        manifestFile: ManifestFile,
        keepAlive: Bool,
        done: @escaping (Bool) -> Void
    ) {
        adjustActiveStreams(+1)
        let knownSize = manifestFile.s > 0 ? manifestFile.s : nil

        var headers = Self.commonHeaders(keepAlive: keepAlive)
        headers.append(("Content-Type", "application/octet-stream"))
        headers.append(("Content-Disposition", "attachment; filename=\"\(manifestFile.n.replacingOccurrences(of: "\"", with: "_"))\""))
        if let s = knownSize {
            headers.append(("Content-Length", "\(s)"))
        } else {
            headers.append(("Transfer-Encoding", "chunked"))
        }

        let headData = HTTPResponseHead(status: 200, headers: headers).serialized()
        let allowNet = self.allowCloudOriginals

        conn.send(content: headData, completion: .contentProcessed { [weak self] headErr in
            guard let self = self else { done(false); return }
            if headErr != nil {
                self.queue.async {
                    self.adjustActiveStreams(-1)
                    done(false)
                }
                return
            }

            var bytesStreamed: Int64 = 0
            var aborted = false

            _ = PhotoVault.streamResource(
                resource,
                allowNetwork: allowNet,
                onChunk: { chunk, releaseNext in
                    if aborted {
                        releaseNext()
                        return
                    }
                    let wireData = (knownSize != nil) ? chunk : Chunked.frame(chunk)
                    conn.send(content: wireData, completion: .contentProcessed { sendErr in
                        self.queue.async {
                            if sendErr != nil {
                                aborted = true
                            } else {
                                bytesStreamed += Int64(chunk.count)
                                self.recordBytesSent(chunk.count)
                            }
                            releaseNext()
                        }
                    })
                },
                onComplete: { streamErr in
                    self.queue.async {
                        let cleanSizeMatch = (knownSize == nil) || (bytesStreamed == knownSize)
                        let ok = (streamErr == nil) && !aborted && cleanSizeMatch
                        if !ok {
                            self.adjustActiveStreams(-1, completedFile: false)
                            conn.cancel()
                            done(false)
                            return
                        }
                        if knownSize == nil {
                            conn.send(content: Chunked.terminator, completion: .contentProcessed { endErr in
                                self.queue.async {
                                    self.adjustActiveStreams(-1, completedFile: endErr == nil)
                                    done(endErr == nil && keepAlive)
                                }
                            })
                        } else {
                            self.adjustActiveStreams(-1, completedFile: true)
                            done(keepAlive)
                        }
                    }
                }
            )
        })
    }

    // MARK: - Streaming store-only ZIP64 archive (zero disk usage on iPhone)

    private func streamZipArchive(
        conn: NWConnection,
        filterIds: Set<Int>?,
        done: @escaping (Bool) -> Void
    ) {
        let allAssets = vault.snapshotAssets()
        let chosen = filterIds == nil ? allAssets : allAssets.filter { filterIds!.contains($0.manifestItem.i) }
        adjustActiveStreams(+1)

        // Build flat list of (path, modifiedDate, PHAssetResource, size)
        var entries: [(path: String, date: Date?, resource: PHAssetResource, size: Int64)] = []
        var allSizesKnown = true
        for asset in chosen {
            let mod = asset.asset.creationDate
            for mf in asset.manifestItem.files {
                guard mf.r >= 0 && mf.r < asset.resources.count else { continue }
                let path = "\(asset.manifestItem.f)/\(mf.n)"
                if mf.s < 0 { allSizesKnown = false }
                entries.append((path, mod, asset.resources[mf.r], mf.s))
            }
        }

        var headers = Self.commonHeaders(keepAlive: false)
        headers.append(("Content-Type", "application/zip"))
        headers.append(("Content-Disposition", "attachment; filename=\"Beam-Photos.zip\""))
        if allSizesKnown {
            let predicted = ZipStreamWriter.predictedSize(entries: entries.map { ($0.path, UInt64($0.size)) })
            headers.append(("Content-Length", "\(predicted)"))
        } else {
            headers.append(("Transfer-Encoding", "chunked"))
        }

        let useChunked = !allSizesKnown
        let allowNet = self.allowCloudOriginals
        let headData = HTTPResponseHead(status: 200, headers: headers).serialized()

        func sendRaw(_ raw: Data, next: @escaping (Bool) -> Void) {
            guard !raw.isEmpty else { next(true); return }
            let wire = useChunked ? Chunked.frame(raw) : raw
            conn.send(content: wire, completion: .contentProcessed { err in
                self.queue.async {
                    if err == nil { self.recordBytesSent(raw.count) }
                    next(err == nil)
                }
            })
        }

        conn.send(content: headData, completion: .contentProcessed { headErr in
            if headErr != nil {
                self.queue.async {
                    self.adjustActiveStreams(-1)
                    done(false)
                }
                return
            }

            DispatchQueue.global(qos: .userInitiated).async {
                let zip = ZipStreamWriter()
                var ok = true

                for entry in entries {
                    if !ok { break }
                    let localHeader = zip.beginEntry(path: entry.path, modified: entry.date)
                    let hdrGate = DispatchSemaphore(value: 0)
                    sendRaw(localHeader) { s in ok = s; hdrGate.signal() }
                    hdrGate.wait()
                    if !ok { break }

                    let fileGate = DispatchSemaphore(value: 0)
                    _ = PhotoVault.streamResource(
                        entry.resource,
                        allowNetwork: allowNet,
                        onChunk: { chunk, releaseChunk in
                            if !ok { releaseChunk(); return }
                            zip.append(chunk)
                            sendRaw(chunk) { s in
                                if !s { ok = false }
                                releaseChunk()
                            }
                        },
                        onComplete: { err in
                            if err != nil { ok = false }
                            fileGate.signal()
                        }
                    )
                    fileGate.wait()
                    if !ok { break }

                    let descriptor = zip.endEntry()
                    let descGate = DispatchSemaphore(value: 0)
                    sendRaw(descriptor) { s in ok = s; descGate.signal() }
                    descGate.wait()
                }

                if ok {
                    let central = zip.finish()
                    let cdGate = DispatchSemaphore(value: 0)
                    sendRaw(central) { s in ok = s; cdGate.signal() }
                    cdGate.wait()
                }

                if ok && useChunked {
                    let termGate = DispatchSemaphore(value: 0)
                    conn.send(content: Chunked.terminator, completion: .contentProcessed { err in
                        if err != nil { ok = false }
                        termGate.signal()
                    })
                    termGate.wait()
                }

                self.queue.async {
                    self.adjustActiveStreams(-1, completedFile: ok)
                    done(false)
                }
            }
        })
    }

    private static func loadWebAsset(named: String, ext: String) -> Data {
        let candidates: [URL?] = [
            Bundle.main.url(forResource: named, withExtension: ext, subdirectory: "WebUI"),
            Bundle.main.url(forResource: named, withExtension: ext)
        ]
        for url in candidates.compactMap({ $0 }) {
            if let data = try? Data(contentsOf: url) { return data }
        }
        return Data("<!doctype html><title>Beam</title><h1>WebUI missing from bundle</h1>".utf8)
    }
}
