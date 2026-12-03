import Foundation

/// The kinds of resources Beam exports for an asset.
public enum ResourceKind: String, Codable, CaseIterable, Sendable {
    case photo                  // original photo (HEIC/JPEG/PNG/DNG…)
    case photoEdited            // current edited rendering of the photo
    case video                  // original video
    case videoEdited            // current edited rendering of the video
    case live                   // Live Photo's paired video (.MOV)
    case liveEdited             // edited Live Photo video
    case raw                    // RAW half of a RAW+JPEG pair

    public var isEdited: Bool { self == .photoEdited || self == .videoEdited || self == .liveEdited }
}

/// One file the computer can download.
public struct ManifestFile: Codable, Equatable, Sendable {
    /// Index of the resource within the asset's resource list on the phone.
    public var r: Int
    /// File name (unique within its folder, Windows-safe).
    public var n: String
    /// Size in bytes, or -1 when unknown.
    public var s: Int64
    /// Resource kind.
    public var k: ResourceKind

    public init(r: Int, n: String, s: Int64, k: ResourceKind) {
        self.r = r; self.n = n; self.s = s; self.k = k
    }
}

/// One photo/video (a PHAsset) in the library.
public struct ManifestItem: Codable, Equatable, Sendable {
    /// Index of the asset in the phone's ordered asset list; stable for the lifetime of a session id.
    public var i: Int
    /// Creation date as Unix seconds (nil if unknown).
    public var t: Double?
    /// Folder, e.g. "2026/03 March" or "Undated".
    public var f: String
    /// Media: "p" photo, "v" video.
    public var m: String
    public var files: [ManifestFile]

    public init(i: Int, t: Double?, f: String, m: String, files: [ManifestFile]) {
        self.i = i; self.t = t; self.f = f; self.m = m; self.files = files
    }
}

public struct Manifest: Codable, Equatable, Sendable {
    public var v: Int
    /// Session id. Changes whenever the phone rebuilds its index.
    public var sid: String
    public var device: String
    public var items: [ManifestItem]

    public init(v: Int = 1, sid: String, device: String, items: [ManifestItem]) {
        self.v = v
        self.sid = sid
        self.device = device
        self.items = items
    }
}

/// Input describing an asset's resource, as read from PhotoKit.
public struct ResourceInput: Equatable {
    public var index: Int
    public var kind: ResourceKind
    public var originalFilename: String
    public var size: Int64

    public init(index: Int, kind: ResourceKind, originalFilename: String, size: Int64) {
        self.index = index; self.kind = kind; self.originalFilename = originalFilename; self.size = size
    }
}

public struct AssetInput: Equatable {
    public var creationDate: Date?
    public var isVideo: Bool
    public var resources: [ResourceInput]

    public init(creationDate: Date?, isVideo: Bool, resources: [ResourceInput]) {
        self.creationDate = creationDate; self.isVideo = isVideo; self.resources = resources
    }
}

/// Decides where every file goes on the computer: `YYYY/MM Month/IMG_1234.HEIC`.
///
/// Naming is deterministic for a given (ordered) library so a transfer can be
/// resumed later and already-copied files are recognised and skipped.
/// Names are unique case-insensitively (Windows file systems are case-insensitive),
/// and all files of one asset share the same base name (so a Live Photo's
/// `IMG_1234.HEIC` and `IMG_1234.MOV` stay paired, like Apple's own exports).
public struct FilePlanner {
    public var timeZone: TimeZone

    public init(timeZone: TimeZone = .current) {
        self.timeZone = timeZone
    }

    static let monthNames = ["January", "February", "March", "April", "May", "June",
                             "July", "August", "September", "October", "November", "December"]

    public func folder(for date: Date?) -> String {
        guard let date = date else { return "Undated" }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let c = cal.dateComponents([.year, .month], from: date)
        guard let y = c.year, let m = c.month, (1...12).contains(m) else { return "Undated" }
        return String(format: "%04d/%02d %@", y, m, FilePlanner.monthNames[m - 1])
    }

    /// Plans names for all assets. Assets must be passed in a stable order
    /// (Beam uses creation date ascending).
    public func plan(_ assets: [AssetInput]) -> [ManifestItem] {
        var used: [String: Set<String>] = [:] // folder -> lower-cased names
        var items: [ManifestItem] = []
        items.reserveCapacity(assets.count)

        for (idx, asset) in assets.enumerated() {
            let folder = folder(for: asset.creationDate)
            let resources = asset.resources
            guard !resources.isEmpty else { continue }

            // Base name comes from the primary original (photo/video) when present.
            let primary = resources.first { $0.kind == .photo || $0.kind == .video } ?? resources[0]
            let (primaryBase, _) = FilePlanner.split(FilePlanner.sanitize(primary.originalFilename))
            let base = primaryBase.isEmpty ? "IMG_\(idx)" : primaryBase

            // Proposed names (without dedupe suffix).
            func names(withBase b: String) -> [String] {
                var result: [String] = []
                var taken = Set<String>()
                for r in resources {
                    let (_, ext0) = FilePlanner.split(FilePlanner.sanitize(r.originalFilename))
                    let ext = ext0.isEmpty ? FilePlanner.defaultExtension(r.kind) : ext0
                    var stem = b
                    if r.kind.isEdited { stem += "_edited" }
                    if r.kind == .raw && !(ext.lowercased() == "dng" || ext.lowercased().hasSuffix("raw")) { stem += "_raw" }
                    var name = "\(stem).\(ext)"
                    // Two resources of one asset could still collide (e.g. HEIC + RAW both ".dng"); disambiguate.
                    var n = 2
                    while taken.contains(name.lowercased()) {
                        name = "\(stem)-\(n).\(ext)"
                        n += 1
                    }
                    taken.insert(name.lowercased())
                    result.append(name)
                }
                return result
            }

            var folderUsed = used[folder, default: []]
            var candidate = names(withBase: base)
            var suffix = 2
            while candidate.contains(where: { folderUsed.contains($0.lowercased()) }) {
                candidate = names(withBase: "\(base) (\(suffix))")
                suffix += 1
            }
            for n in candidate { folderUsed.insert(n.lowercased()) }
            used[folder] = folderUsed

            let files = zip(resources, candidate).map { r, n in
                ManifestFile(r: r.index, n: n, s: r.size, k: r.kind)
            }
            items.append(ManifestItem(i: idx,
                                      t: asset.creationDate.map { ($0.timeIntervalSince1970 * 1000).rounded() / 1000 },
                                      f: folder,
                                      m: asset.isVideo ? "v" : "p",
                                      files: files))
        }
        return items
    }

    /// Splits "IMG_1234.HEIC" into ("IMG_1234", "HEIC").
    static func split(_ name: String) -> (String, String) {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return (name, "") }
        let ext = String(name[name.index(after: dot)...])
        guard !ext.isEmpty, ext.count <= 8, !ext.contains(" ") else { return (name, "") }
        return (String(name[..<dot]), ext)
    }

    /// Makes a file name safe for Windows/NTFS and FAT/exFAT drives.
    public static func sanitize(_ name: String) -> String {
        let forbidden = Set("<>:\"/\\|?*")
        var out = String(name.unicodeScalars.map { s -> Character in
            if s.value < 32 || forbidden.contains(Character(s)) { return "_" }
            return Character(s)
        })
        out = out.trimmingCharacters(in: .whitespaces)
        while out.hasSuffix(".") || out.hasSuffix(" ") { out.removeLast() }
        // Reserved device names.
        let (stem, ext) = split(out)
        let reserved: Set<String> = ["CON", "PRN", "AUX", "NUL",
                                     "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
                                     "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9"]
        if reserved.contains(stem.uppercased()) { out = "_" + stem + (ext.isEmpty ? "" : "." + ext) }
        if out.utf8.count > 180 {
            let (s, e) = split(out)
            out = String(s.prefix(150)) + (e.isEmpty ? "" : "." + e)
        }
        return out
    }

    static func defaultExtension(_ kind: ResourceKind) -> String {
        switch kind {
        case .photo, .photoEdited: return "JPG"
        case .video, .videoEdited, .live, .liveEdited: return "MOV"
        case .raw: return "DNG"
        }
    }
}
