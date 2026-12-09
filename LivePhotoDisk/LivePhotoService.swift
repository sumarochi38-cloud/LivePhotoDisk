import Foundation
import Photos

struct LibraryLivePhoto: Identifiable {
    let id: String
    let creationDate: Date?
    fileprivate let asset: PHAsset
}

enum LivePhotoService {
    enum ServiceError: LocalizedError {
        case missingOriginals, saveFailed
        var errorDescription: String? {
            switch self {
            case .missingOriginals: return "Не удалось найти оба исходных компонента Live Photo."
            case .saveFailed: return "Приложение «Фото» не подтвердило сохранение."
            }
        }
    }

    static func authorization() async -> PHAuthorizationStatus {
        await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    }

    static func libraryItems() -> [LibraryLivePhoto] {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let assets = PHAsset.fetchAssets(with: .image, options: options)
        var result: [LibraryLivePhoto] = []
        assets.enumerateObjects { asset, _, _ in
            guard asset.mediaSubtypes.contains(.photoLive) else { return }
            result.append(LibraryLivePhoto(id: asset.localIdentifier, creationDate: asset.creationDate, asset: asset))
        }
        return result
    }

    static func backup(_ item: LibraryLivePhoto, to archive: LiveArchive) async throws -> ArchiveEntry {
        let resources = PHAssetResource.assetResources(for: item.asset)
        // Select the original pair, not rendered adjustments or a reduced video preview.
        guard let photo = resources.first(where: { $0.type == .photo }),
              let video = resources.first(where: { $0.type == .pairedVideo }) else {
            throw ServiceError.missingOriginals
        }
        return try await archive.write(assetIdentifier: item.id, creationDate: item.creationDate,
                                       photoFilename: photo.originalFilename, videoFilename: video.originalFilename) { photoURL, videoURL in
            // PhotoKit writes in our sandbox; only this app accesses the external folder.
            let local = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: local) }
            for (resource, destination) in [(photo, photoURL), (video, videoURL)] {
                let file = local.appendingPathComponent(destination.lastPathComponent)
                try await copy(resource, to: file)
                try FileManager.default.copyItem(at: file, to: destination)
                try FileManager.default.removeItem(at: file)
            }
        }
    }

    private static func copy(_ resource: PHAssetResource, to url: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let options = PHAssetResourceRequestOptions()
            // If Optimize Storage is enabled, Photos may need to download the originals from iCloud.
            options.isNetworkAccessAllowed = true
            PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: ()) }
            }
        }
    }

    private static func temporaryFolder() throws -> URL {
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
        return local
    }

    static func restore(_ entry: ArchiveEntry) async throws {
        // Stage locally: Photos should never need to open a security-scoped external path.
        let local = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: local) }
        let photo = local.appendingPathComponent(entry.photoURL.lastPathComponent)
        let video = local.appendingPathComponent(entry.videoURL.lastPathComponent)
        try FileManager.default.copyItem(at: entry.photoURL, to: photo)
        try FileManager.default.copyItem(at: entry.videoURL, to: video)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges({
                // One request with both resource types creates ONE Live Photo asset.
                let request = PHAssetCreationRequest.forAsset()
                request.creationDate = entry.creationDate
                request.addResource(with: .photo, fileURL: photo, options: nil)
                request.addResource(with: .pairedVideo, fileURL: video, options: nil)
            }, completionHandler: { success, error in
                if let error { continuation.resume(throwing: error) }
                else if success { continuation.resume(returning: ()) }
                else { continuation.resume(throwing: ServiceError.saveFailed) }
            })
        }
    }
}
