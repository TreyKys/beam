import Foundation
import Photos
import UIKit
import BeamCore

/// Indexes the user's PhotoKit library at original byte-exact fidelity and
/// streams `PHAssetResource` chunks on demand with TCP backpressure.
public final class PhotoVault: NSObject, PHPhotoLibraryChangeObserver, @unchecked Sendable {

    public struct IndexedAsset {
        public let localIdentifier: String
        public let asset: PHAsset
        public let resources: [PHAssetResource]
        public let manifestItem: ManifestItem
    }

    public struct LibrarySummary: Equatable, Sendable {
        public var photoCount: Int = 0
        public var videoCount: Int = 0
        public var totalFiles: Int = 0
        public var totalBytes: Int64 = 0
        public var sessionID: String = ""
    }

    private let lock = NSLock()
    private var indexedAssets: [IndexedAsset] = []
    private var cachedManifestData: Data = Data()
    private var cachedSummary = LibrarySummary()
    private var verifiedItemIndices = Set<Int>()
    private let thumbManager = PHCachingImageManager()

    public var onLibraryChanged: (() -> Void)?

    public override init() {
        super.init()
        PHPhotoLibrary.shared().register(self)
    }

    deinit {
        PHPhotoLibrary.shared().unregisterChangeObserver(self)
    }

    public func photoLibraryDidChange(_ changeInstance: PHChange) {
        onLibraryChanged?()
    }

    public static func authorizationStatus() -> PHAuthorizationStatus {
        PHPhotoLibrary.authorizationStatus(for: .readWrite)
    }

    public static func requestAuthorization() async -> PHAuthorizationStatus {
        await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    }

    public struct FolderSummary: Equatable, Sendable, Identifiable {
        public var id: String { folder }
        public let folder: String
        public let bytes: Int64
    }

    public struct IndexingProgress: Equatable, Sendable {
        public var scannedAssets: Int = 0
        public var totalAssets: Int = 0
        public var photos: Int = 0
        public var videos: Int = 0
        public var indexedBytes: Int64 = 0
        public var topFolders: [FolderSummary] = []
    }

    /// Scans the photo & video library off the main thread, streams real-time
    /// progress to the UI, and builds the deterministic `YYYY/MM Month` manifest.
    public func rebuildIndex(
        deviceName: String,
        allowNetworkOriginals: Bool = false,
        onProgress: (@Sendable (IndexingProgress) -> Void)? = nil
    ) async -> LibrarySummary {
        await withCheckedContinuation { (continuation: CheckedContinuation<LibrarySummary, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let opts = PHFetchOptions()
                opts.sortDescriptors = [
                    NSSortDescriptor(key: "creationDate", ascending: true)
                ]
                opts.includeAssetSourceTypes = [.typeUserLibrary, .typeiTunesSynced, .typeCloudShared]
                let fetch = PHAsset.fetchAssets(with: opts)
                let totalCount = fetch.count
                let planner = FilePlanner(timeZone: .current)

                var rawAssets: [(PHAsset, [PHAssetResource], AssetInput)] = []
                rawAssets.reserveCapacity(totalCount)

                var photoCount = 0
                var videoCount = 0
                var totalBytes: Int64 = 0
                var totalFiles = 0
                var folderBytes: [String: Int64] = [:]

                if let cb = onProgress {
                    cb(IndexingProgress(scannedAssets: 0, totalAssets: totalCount))
                }

                fetch.enumerateObjects { asset, idx, _ in
                    guard asset.mediaType == .image || asset.mediaType == .video else { return }
                    let allResources = PHAssetResource.assetResources(for: asset)
                    var selected: [(Int, PHAssetResource, ResourceKind, Int64)] = []

                    for (rIdx, res) in allResources.enumerated() {
                        guard let kind = Self.mapResourceKind(res.type) else { continue }
                        let rawSize = res.value(forKey: "fileSize")
                        let size = (rawSize as? NSNumber)?.int64Value
                            ?? (rawSize as? Int).map { Int64($0) }
                            ?? -1
                        selected.append((rIdx, res, kind, size))
                    }
                    guard !selected.isEmpty else { return }

                    let inputs = selected.map { (rIdx, res, kind, size) in
                        ResourceInput(
                            index: rIdx,
                            kind: kind,
                            originalFilename: res.originalFilename,
                            size: size
                        )
                    }
                    let isVid = (asset.mediaType == .video)
                    if isVid { videoCount += 1 } else { photoCount += 1 }
                    totalFiles += inputs.count
                    var assetBytes: Int64 = 0
                    for s in selected where s.3 > 0 { assetBytes += s.3 }
                    totalBytes += assetBytes

                    let folderName = planner.folder(for: asset.creationDate)
                    folderBytes[folderName, default: 0] += assetBytes

                    rawAssets.append((
                        asset,
                        allResources,
                        AssetInput(creationDate: asset.creationDate, isVideo: isVid, resources: inputs)
                    ))

                    if let cb = onProgress, (idx % 40 == 0 || idx + 1 == totalCount) {
                        let top = folderBytes
                            .sorted { $0.key > $1.key }
                            .prefix(4)
                            .map { FolderSummary(folder: $0.key, bytes: $0.value) }
                        cb(IndexingProgress(
                            scannedAssets: idx + 1,
                            totalAssets: totalCount,
                            photos: photoCount,
                            videos: videoCount,
                            indexedBytes: totalBytes,
                            topFolders: top
                        ))
                    }
                }

                let planned = planner.plan(rawAssets.map(\.2))
                let sid = String(UUID().uuidString.prefix(8)).lowercased()

                var built: [IndexedAsset] = []
                built.reserveCapacity(planned.count)
                for item in planned {
                    let (asset, allRes, _) = rawAssets[item.i]
                    built.append(IndexedAsset(
                        localIdentifier: asset.localIdentifier,
                        asset: asset,
                        resources: allRes,
                        manifestItem: item
                    ))
                }

                let manifest = Manifest(sid: sid, device: deviceName, items: planned)
                let json = (try? JSONEncoder().encode(manifest)) ?? Data("{}".utf8)
                let summary = LibrarySummary(
                    photoCount: photoCount,
                    videoCount: videoCount,
                    totalFiles: totalFiles,
                    totalBytes: totalBytes,
                    sessionID: sid
                )

                self.lock.lock()
                self.indexedAssets = built
                self.cachedManifestData = json
                self.cachedSummary = summary
                self.verifiedItemIndices.removeAll()
                self.lock.unlock()

                continuation.resume(returning: summary)
            }
        }
    }

    public func currentManifestJSON() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return cachedManifestData
    }

    public func currentSummary() -> LibrarySummary {
        lock.lock()
        defer { lock.unlock() }
        return cachedSummary
    }

    public func snapshotAssets() -> [IndexedAsset] {
        lock.lock()
        defer { lock.unlock() }
        return indexedAssets
    }

    public func lookup(itemIndex: Int, resourceIndex: Int) -> (IndexedAsset, PHAssetResource, ManifestFile)? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = indexedAssets.first(where: { $0.manifestItem.i == itemIndex }),
              resourceIndex >= 0, resourceIndex < entry.resources.count,
              let mf = entry.manifestItem.files.first(where: { $0.r == resourceIndex }) else {
            return nil
        }
        return (entry, entry.resources[resourceIndex], mf)
    }

    public func markVerified(itemIndices: [Int]) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let validIds = Set(indexedAssets.map { $0.manifestItem.i })
        for idx in itemIndices where validIds.contains(idx) {
            verifiedItemIndices.insert(idx)
        }
        return verifiedItemIndices.count
    }

    public func verifiedCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return verifiedItemIndices.count
    }

    public func verifiedBytes() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        var sum: Int64 = 0
        for item in indexedAssets where verifiedItemIndices.contains(item.manifestItem.i) {
            for f in item.manifestItem.files where f.s > 0 { sum += f.s }
        }
        return sum
    }

    public func clearVerified() {
        lock.lock()
        verifiedItemIndices.removeAll()
        lock.unlock()
    }

    /// Deletes ONLY the items that the laptop explicitly verified on disk.
    /// iOS moves deleted assets into "Recently Deleted" for 30 days as a safety net.
    public func deleteVerifiedItems() async throws -> Int {
        let toDelete: [PHAsset] = {
            lock.lock()
            defer { lock.unlock() }
            return indexedAssets
                .filter { verifiedItemIndices.contains($0.manifestItem.i) }
                .map(\.asset)
        }()
        guard !toDelete.isEmpty else { return 0 }

        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(toDelete as NSFastEnumeration)
        }
        clearVerified()
        return toDelete.count
    }

    /// Generates a fast JPEG thumbnail for the browser grid (100% offline).
    /// Uses `.highQualityFormat` with `.fast` resize so PhotoKit guarantees invoking
    /// the result handler exactly once (even if an asset is iCloud-offloaded and local-nil).
    public func thumbnailJPEG(itemIndex: Int, dimension: CGFloat = 280) async -> Data? {
        let assetOpt: PHAsset? = {
            lock.lock()
            defer { lock.unlock() }
            return indexedAssets.first(where: { $0.manifestItem.i == itemIndex })?.asset
        }()
        guard let asset = assetOpt else { return nil }

        return await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            let opts = PHImageRequestOptions()
            opts.deliveryMode = .highQualityFormat
            opts.isSynchronous = false
            opts.isNetworkAccessAllowed = false
            opts.resizeMode = .fast

            let onceLock = NSLock()
            var resumed = false
            thumbManager.requestImage(
                for: asset,
                targetSize: CGSize(width: dimension, height: dimension),
                contentMode: .aspectFill,
                options: opts
            ) { image, _ in
                onceLock.lock()
                if resumed {
                    onceLock.unlock()
                    return
                }
                resumed = true
                onceLock.unlock()
                continuation.resume(returning: image?.jpegData(compressionQuality: 0.72))
            }
        }
    }

    /// Streams raw `PHAssetResource` bytes with backpressure: `onChunk` calls `next()`
    /// once the socket has drained the chunk, keeping RAM usage flat (~2–4 MB)
    /// even when beaming a 20 GB 4K ProRes video.
    public static func streamResource(
        _ resource: PHAssetResource,
        allowNetwork: Bool,
        onChunk: @escaping (Data, @escaping () -> Void) -> Void,
        onComplete: @escaping (Error?) -> Void
    ) -> PHAssetResourceDataRequestID {
        let opts = PHAssetResourceRequestOptions()
        opts.isNetworkAccessAllowed = allowNetwork

        // PhotoKit invokes dataReceivedHandler synchronously on an internal queue;
        // waiting on a semaphore here applies clean backpressure to PhotoKit's reader
        // until NWConnection finishes sending the current TCP window.
        return PHAssetResourceManager.default().requestData(
            for: resource,
            options: opts,
            dataReceivedHandler: { data in
                guard !data.isEmpty else { return }
                let copy = Data(data)
                let gate = DispatchSemaphore(value: 0)
                onChunk(copy) {
                    gate.signal()
                }
                gate.wait()
            },
            completionHandler: { error in
                onComplete(error)
            }
        )
    }

    private static func mapResourceKind(_ type: PHAssetResourceType) -> ResourceKind? {
        switch type {
        case .photo: return .photo
        case .fullSizePhoto: return .photoEdited
        case .video: return .video
        case .fullSizeVideo: return .videoEdited
        case .pairedVideo: return .live
        case .fullSizePairedVideo: return .liveEdited
        case .alternatePhoto: return .raw
        default: return nil
        }
    }
}
