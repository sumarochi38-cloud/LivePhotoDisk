import Foundation
import Photos

struct LibraryItem: Identifiable {
    let id: String
    let kind: MediaKind
    let creationDate: Date?
    let duration: TimeInterval
    let asset: PHAsset
}

struct AlbumInfo: Identifiable {
    static let allID = "all"
    let id: String
    let title: String
    let collection: PHAssetCollection?
}

/// Lets the transfer be cancelled even before PhotoKit has returned a request ID.
private final class RequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var requestID: PHAssetResourceDataRequestID = 0
    private var cancelled = false
    private var failure: Error?

    var writeFailure: Error? {
        lock.lock(); defer { lock.unlock() }
        return failure
    }

    func set(id: PHAssetResourceDataRequestID) {
        lock.lock()
        requestID = id
        let shouldCancel = cancelled
        lock.unlock()
        if shouldCancel { PHAssetResourceManager.default().cancelDataRequest(id) }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let id = requestID
        lock.unlock()
        if id != 0 { PHAssetResourceManager.default().cancelDataRequest(id) }
    }

    func fail(_ error: Error) {
        lock.lock()
        if failure == nil { failure = error }
        lock.unlock()
        cancel()
    }
}

enum PhotoService {
    enum ServiceError: LocalizedError {
        case missingOriginals
        case saveFailed
        var errorDescription: String? {
            switch self {
            case .missingOriginals: return "Не удалось найти оригинал файла в «Фото»."
            case .saveFailed: return "Приложение «Фото» не подтвердило сохранение."
            }
        }
    }

    // MARK: Library

    static func authorization() async -> PHAuthorizationStatus {
        await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    }

    static func albums() -> [AlbumInfo] {
        var result = [AlbumInfo(id: AlbumInfo.allID, title: "Вся медиатека", collection: nil)]
        let smart: [PHAssetCollectionSubtype] = [
            .smartAlbumFavorites, .smartAlbumLivePhotos, .smartAlbumVideos, .smartAlbumScreenshots, .smartAlbumSelfPortraits
        ]
        for subtype in smart {
            if let collection = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: subtype, options: nil).firstObject {
                result.append(AlbumInfo(id: collection.localIdentifier, title: collection.localizedTitle ?? "Альбом", collection: collection))
            }
        }
        let user = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
        user.enumerateObjects { collection, _, _ in
            result.append(AlbumInfo(id: collection.localIdentifier, title: collection.localizedTitle ?? "Альбом", collection: collection))
        }
        return result
    }

    static func fetchItems(in collection: PHAssetCollection?) -> [LibraryItem] {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(
            format: "mediaType == %ld || mediaType == %ld",
            PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue
        )
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let assets: PHFetchResult<PHAsset>
        if let collection { assets = PHAsset.fetchAssets(in: collection, options: options) }
        else { assets = PHAsset.fetchAssets(with: options) }
        var result: [LibraryItem] = []
        result.reserveCapacity(assets.count)
        assets.enumerateObjects { asset, _, _ in
            let kind: MediaKind
            if asset.mediaType == .video { kind = .video }
            else if asset.mediaSubtypes.contains(.photoLive) { kind = .live }
            else { kind = .photo }
            result.append(LibraryItem(id: asset.localIdentifier, kind: kind, creationDate: asset.creationDate,
                                      duration: asset.duration, asset: asset))
        }
        return result
    }

    static func existingIdentifiers(_ ids: [String]) -> Set<String> {
        guard !ids.isEmpty else { return [] }
        var found = Set<String>()
        PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { asset, _, _ in
            found.insert(asset.localIdentifier)
        }
        return found
    }

    // MARK: Resources

    private struct Resources {
        let primary: PHAssetResource
        let paired: PHAssetResource?
    }

    /// Selects the original files, not rendered adjustments or reduced previews.
    private static func resources(for item: LibraryItem) -> Resources? {
        let all = PHAssetResource.assetResources(for: item.asset)
        switch item.kind {
        case .live:
            guard let photo = all.first(where: { $0.type == .photo }),
                  let video = all.first(where: { $0.type == .pairedVideo }) else { return nil }
            return Resources(primary: photo, paired: video)
        case .photo:
            guard let photo = all.first(where: { $0.type == .photo }) else { return nil }
            return Resources(primary: photo, paired: nil)
        case .video:
            guard let video = all.first(where: { $0.type == .video }) else { return nil }
            return Resources(primary: video, paired: nil)
        }
    }

    /// File size is not part of the public PHAssetResource API, so it is read only
    /// when the object responds to it; otherwise the size is simply unknown (0).
    static func estimatedSize(of item: LibraryItem) -> Int64 {
        guard let parts = resources(for: item) else { return 0 }
        var total: Int64 = 0
        for resource in [parts.primary] + (parts.paired.map { [$0] } ?? []) {
            let key = "fileSize"
            if resource.responds(to: NSSelectorFromString(key)),
               let number = resource.value(forKey: key) as? NSNumber {
                total += number.int64Value
            }
        }
        return total
    }

    private static func safeFilename(_ name: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:<>\"|?*").union(.controlCharacters)
        var cleaned = String(name.unicodeScalars.map { forbidden.contains($0) ? "_" : Character($0) })
        while cleaned.hasSuffix(".") || cleaned.hasSuffix(" ") { cleaned.removeLast() }
        return cleaned.isEmpty ? "file" : cleaned
    }

    // MARK: Backup

    static func backup(_ item: LibraryItem, to archive: LiveArchive, counter: ByteCounter) async throws -> ArchiveEntry {
        guard let parts = resources(for: item) else { throw ServiceError.missingOriginals }
        let primaryName = safeFilename(parts.primary.originalFilename)
        var pairedName = parts.paired.map { safeFilename($0.originalFilename) }
        if let name = pairedName, name.caseInsensitiveCompare(primaryName) == .orderedSame {
            pairedName = "paired-" + name
        }
        return try await archive.write(
            assetIdentifier: item.id, kind: item.kind, creationDate: item.creationDate,
            primaryFilename: primaryName, pairedFilename: pairedName
        ) { primaryURL, pairedURL in
            // Data goes straight from Photos to the external drive in pieces.
            try await stream(parts.primary, to: primaryURL, counter: counter)
            if let paired = parts.paired, let pairedURL {
                try await stream(paired, to: pairedURL, counter: counter)
            }
        }
    }

    private static func stream(_ resource: PHAssetResource, to url: URL, counter: ByteCounter) async throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        let box = RequestBox()
        let options = PHAssetResourceRequestOptions()
        // With "Optimize Storage" Photos may need to download the original from iCloud.
        options.isNetworkAccessAllowed = true
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let id = PHAssetResourceManager.default().requestData(
                    for: resource, options: options,
                    dataReceivedHandler: { data in
                        guard box.writeFailure == nil else { return }
                        do {
                            try handle.write(contentsOf: data)
                            counter.add(data.count)
                        } catch {
                            box.fail(error)
                        }
                    },
                    completionHandler: { error in
                        if let failure = box.writeFailure { continuation.resume(throwing: failure) }
                        else if let error { continuation.resume(throwing: error) }
                        else { continuation.resume(returning: ()) }
                    }
                )
                box.set(id: id)
            }
        } onCancel: {
            box.cancel()
        }
        try handle.synchronize()
    }

    // MARK: Restore

    private static func temporaryFolder() throws -> URL {
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
        return local
    }

    static func restore(_ entry: ArchiveEntry, counter: ByteCounter) async throws {
        // Stage locally: Photos should never need to open a path on the external drive.
        let local = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: local) }
        let primary = local.appendingPathComponent(entry.primaryURL.lastPathComponent)
        try await FileCopy.copy(from: entry.primaryURL, to: primary, counter: counter)
        var paired: URL?
        if let source = entry.pairedVideoURL {
            let destination = local.appendingPathComponent(source.lastPathComponent)
            try await FileCopy.copy(from: source, to: destination, counter: counter)
            paired = destination
        }
        try Task.checkCancellation()

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges({
                func options(for url: URL) -> PHAssetResourceCreationOptions {
                    let options = PHAssetResourceCreationOptions()
                    options.originalFilename = url.lastPathComponent
                    options.shouldMoveFile = true
                    return options
                }
                // One request with all resources creates ONE asset: a single Live Photo
                // when the photo and its paired video are added together.
                let request = PHAssetCreationRequest.forAsset()
                request.creationDate = entry.creationDate
                switch entry.kind {
                case .live:
                    request.addResource(with: .photo, fileURL: primary, options: options(for: primary))
                    if let paired { request.addResource(with: .pairedVideo, fileURL: paired, options: options(for: paired)) }
                case .photo:
                    request.addResource(with: .photo, fileURL: primary, options: options(for: primary))
                case .video:
                    request.addResource(with: .video, fileURL: primary, options: options(for: primary))
                }
            }, completionHandler: { success, error in
                if let error { continuation.resume(throwing: error) }
                else if success { continuation.resume(returning: ()) }
                else { continuation.resume(throwing: ServiceError.saveFailed) }
            })
        }
    }
}
