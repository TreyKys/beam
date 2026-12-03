import Foundation

/// A parsed HTTP/1.x request.
public struct HTTPRequest: Equatable, Sendable {
    public var method: String
    /// Raw request target, e.g. `/api/file?i=3&r=0`.
    public var target: String
    public var version: String
    /// Header names are lower-cased.
    public var headers: [String: String]
    public var body: Data

    public var path: String {
        let p = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? target
        return p.removingPercentEncoding ?? p
    }

    public var query: [String: String] {
        guard let q = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).dropFirst().first else { return [:] }
        var out: [String: String] = [:]
        for pair in q.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let k = String(kv[0]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(kv[0])
            let v = kv.count > 1 ? (String(kv[1]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(kv[1])) : ""
            out[k] = v
        }
        return out
    }

    /// Whether the client wants to keep the connection open after this request.
    public var keepAlive: Bool {
        let c = headers["connection"]?.lowercased() ?? ""
        if version == "HTTP/1.0" { return c.contains("keep-alive") }
        return !c.contains("close")
    }
}

public enum HTTPParseError: Error, Equatable {
    case malformed
    case headersTooLarge
    case bodyTooLarge
}

/// Incremental HTTP/1.1 request parser. Feed bytes as they arrive; pull
/// complete requests out with `next()`. Supports pipelining/keep-alive.
public struct HTTPRequestParser {
    public static let maxHeaderBytes = 32 * 1024
    public static let maxBodyBytes = 16 * 1024 * 1024

    private var buffer = Data()

    public init() {}

    public mutating func feed(_ data: Data) {
        buffer.append(data)
    }

    /// Returns the next complete request, `nil` if more bytes are needed.
    public mutating func next() throws -> HTTPRequest? {
        let terminator = Data("\r\n\r\n".utf8)
        guard let headerEnd = buffer.range(of: terminator) else {
            if buffer.count > HTTPRequestParser.maxHeaderBytes { throw HTTPParseError.headersTooLarge }
            return nil
        }
        let headData = buffer[buffer.startIndex..<headerEnd.lowerBound]
        guard let head = String(data: headData, encoding: .utf8) ?? String(data: headData, encoding: .isoLatin1) else {
            throw HTTPParseError.malformed
        }
        var lines = head.components(separatedBy: "\r\n")
        // Tolerate stray empty lines before the request line (RFC 7230 §3.5).
        while let first = lines.first, first.isEmpty { lines.removeFirst() }
        guard !lines.isEmpty else { throw HTTPParseError.malformed }
        let parts = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 3, parts[2].hasPrefix("HTTP/") else { throw HTTPParseError.malformed }
        var headers: [String: String] = [:]
        for line in lines where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { throw HTTPParseError.malformed }
            let name = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if let existing = headers[name] { headers[name] = existing + ", " + value } else { headers[name] = value }
        }
        let length = Int(headers["content-length"] ?? "0") ?? -1
        guard length >= 0 else { throw HTTPParseError.malformed }
        guard length <= HTTPRequestParser.maxBodyBytes else { throw HTTPParseError.bodyTooLarge }
        let bodyStart = headerEnd.upperBound
        guard buffer.endIndex - bodyStart >= length else { return nil }
        let body = Data(buffer[bodyStart..<(bodyStart + length)])
        buffer = Data(buffer[(bodyStart + length)...])
        return HTTPRequest(method: String(parts[0]).uppercased(), target: String(parts[1]), version: String(parts[2]), headers: headers, body: body)
    }
}

/// Builds the status line + headers of an HTTP response.
public struct HTTPResponseHead {
    public var status: Int
    public var headers: [(String, String)]

    public init(status: Int, headers: [(String, String)] = []) {
        self.status = status
        self.headers = headers
    }

    public static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 204: return "No Content"
        case 304: return "Not Modified"
        case 400: return "Bad Request"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 409: return "Conflict"
        case 410: return "Gone"
        case 413: return "Payload Too Large"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default: return "Status"
        }
    }

    public func serialized() -> Data {
        var s = "HTTP/1.1 \(status) \(HTTPResponseHead.reason(status))\r\n"
        for (k, v) in headers { s += "\(k): \(v)\r\n" }
        s += "\r\n"
        return Data(s.utf8)
    }
}

/// HTTP/1.1 chunked transfer-encoding helpers.
public enum Chunked {
    public static func frame(_ chunk: Data) -> Data {
        var out = Data(String(chunk.count, radix: 16).utf8)
        out.append(contentsOf: [13, 10])
        out.append(chunk)
        out.append(contentsOf: [13, 10])
        return out
    }

    public static let terminator = Data("0\r\n\r\n".utf8)
}

/// Human-friendly description of the connecting computer from its User-Agent.
public enum UserAgent {
    public static func describe(_ ua: String?) -> String {
        guard let ua = ua else { return "Computer" }
        let os: String
        if ua.contains("Windows") { os = "Windows PC" }
        else if ua.contains("CrOS") { os = "Chromebook" }
        else if ua.contains("Android") { os = "Android device" }
        else if ua.contains("iPhone") || ua.contains("iPad") { os = "iPhone/iPad" }
        else if ua.contains("Macintosh") { os = "Mac" }
        else if ua.contains("Linux") { os = "Linux PC" }
        else { os = "Computer" }
        let browser: String?
        if ua.contains("Edg/") { browser = "Edge" }
        else if ua.contains("OPR/") { browser = "Opera" }
        else if ua.contains("Firefox/") { browser = "Firefox" }
        else if ua.contains("Chrome/") { browser = "Chrome" }
        else if ua.contains("Safari/") { browser = "Safari" }
        else { browser = nil }
        return browser.map { "\(os) · \($0)" } ?? os
    }
}
