// Run from the repository root:
// swiftc LivePhotoDisk/LiveArchive.swift Tests/ArchiveSmoke.swift -o /tmp/archive-smoke && /tmp/archive-smoke
import Foundation

@main
struct ArchiveSmoke {
    enum Failure: Error {
        case assertion(String)
        case export
    }

    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ArchiveSmoke-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let archive = LiveArchive(root: root)
        let date = Date(timeIntervalSinceReferenceDate: 12345.25)
        let photoData = Data([1, 2, 3])
        let videoData = Data([4, 5])

        try expect(try archive.entries().isEmpty, "Fresh folder should contain no entries")
        try expect(try fm.contentsOfDirectory(atPath: root.path).isEmpty, "Reading should not create a directory")
        let first = try await archive.write(
            assetIdentifier: "asset:with/slash", creationDate: date, photoFilename: "A #1.HEIC", videoFilename: "A #1.MOV"
        ) { photo, video in
            try expect(try archive.entries().isEmpty, "A staged export must not be visible")
            try photoData.write(to: photo)
            try videoData.write(to: video)
        }
        let second = try await archive.write(
            assetIdentifier: first.assetIdentifier, creationDate: nil, photoFilename: "A #1.HEIC", videoFilename: "A #1.MOV"
        ) { photo, video in
            try photoData.write(to: photo)
            try videoData.write(to: video)
        }
        try expect(UUID(uuidString: first.id) != nil && first.id != second.id, "Repeated assets should have distinct IDs")
        let installed = try LiveArchive(root: root).entries()
        try expect(installed.map(\.id) == [first.id, second.id], "Reopening should return both published items")
        try expect(installed.first?.assetIdentifier == first.assetIdentifier && installed.first?.creationDate == date,
                   "Asset identifier and creation date should round-trip")
        try expect(installed.last?.creationDate == nil, "Missing creation date should remain nil")
        try expect(try Data(contentsOf: first.photoURL) == photoData, "Photo bytes should round-trip")
        try expect(try Data(contentsOf: first.videoURL) == videoData, "Video bytes should round-trip")

        let folder = first.photoURL.deletingLastPathComponent().deletingLastPathComponent()
        let item = second.photoURL.deletingLastPathComponent()
        let metadataURL = item.appendingPathComponent("metadata.json")
        let originalMetadata = try Data(contentsOf: metadataURL)
        guard var metadata = try JSONSerialization.jsonObject(with: originalMetadata) as? [String: Any] else {
            throw Failure.assertion("Metadata should be a JSON object")
        }
        try expect(metadata["version"] as? Int == 1, "Metadata must declare its version")
        metadata["version"] = 999
        try JSONSerialization.data(withJSONObject: metadata).write(to: metadataURL)
        try expect(try archive.entries().map(\.id) == [first.id], "Unsupported versions should be ignored")
        try Data("not JSON".utf8).write(to: metadataURL)
        try expect(try archive.entries().map(\.id) == [first.id], "Broken metadata should not hide valid entries")
        metadata["version"] = 1
        metadata["photoFilename"] = "../\(first.id)/A #1.HEIC"
        try JSONSerialization.data(withJSONObject: metadata).write(to: metadataURL)
        try expect(try archive.entries().map(\.id) == [first.id], "Metadata must not escape the item directory")
        try originalMetadata.write(to: metadataURL)
        try fm.removeItem(at: second.videoURL)
        try expect(try archive.entries().map(\.id) == [first.id], "Missing video should hide its item")
        try fm.createDirectory(at: second.videoURL, withIntermediateDirectories: false)
        try expect(try archive.entries().map(\.id) == [first.id], "A directory does not qualify as a video")
        try fm.removeItem(at: second.videoURL)
        try Data().write(to: second.videoURL)
        try expect(try archive.entries().map(\.id) == [first.id], "An empty video should hide its item")
        try fm.removeItem(at: second.videoURL)
        try videoData.write(to: second.videoURL)

        let ignored = folder.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try fm.copyItem(at: item, to: ignored)
        try expect(try archive.entries().count == 2, "Orphan staging folders should never be read")
        try fm.removeItem(at: ignored)

        do {
            _ = try await archive.write(assetIdentifier: "partial", creationDate: nil, photoFilename: "a.jpg", videoFilename: "a.mov") { photo, _ in
                try photoData.write(to: photo)
                throw Failure.export
            }
            throw Failure.assertion("Exporter error should propagate")
        } catch Failure.export {
            // Expected; the original error is preserved.
        }
        try await rejects("A zero-byte output cannot be published") {
            _ = try await archive.write(assetIdentifier: "zero", creationDate: nil, photoFilename: "a.jpg", videoFilename: "a.mov") { photo, video in
                try photoData.write(to: photo)
                try Data().write(to: video)
            }
        }
        try await rejects("An exporter cannot overwrite the manifest name") {
            _ = try await archive.write(assetIdentifier: "manifest", creationDate: nil, photoFilename: "a.jpg", videoFilename: "a.mov") { photo, video in
                try photoData.write(to: photo)
                try videoData.write(to: video)
                try photoData.write(to: photo.deletingLastPathComponent().appendingPathComponent("metadata.json"))
            }
        }
        for (photo, video) in [("../a.jpg", "a.mov"), ("/a.jpg", "a.mov"), ("a\\b.jpg", "a.mov"),
                               ("a:b.jpg", "a.mov"), ("..", "a.mov"), ("METADATA.JSON", "a.mov"), ("A.JPG", "a.jpg"),
                               ("café.jpg", "cafe\u{301}.JPG")] {
            try await rejects("Unsafe or overlapping filenames must be rejected: \(photo), \(video)") {
                _ = try await archive.write(assetIdentifier: "bad name", creationDate: nil, photoFilename: photo, videoFilename: video) { _, _ in
                    throw Failure.assertion("Invalid filename should be rejected before invoking exporter")
                }
            }
        }
        try expect(try fm.contentsOfDirectory(atPath: folder.path).sorted() == [first.id, second.id].sorted(),
                   "Failures should not publish anything or leak staging directories")

        // Derive the target from the staging name to simulate an ID collision
        // without injecting UUID generation into the production API.
        try await rejects("A populated destination must not be overwritten") {
            _ = try await archive.write(assetIdentifier: "collision", creationDate: nil, photoFilename: "a.jpg", videoFilename: "a.mov") { photo, video in
                let staging = photo.deletingLastPathComponent()
                let prefix = ".staging-"
                try expect(staging.lastPathComponent.hasPrefix(prefix), "Expected a hidden staging directory")
                let id = String(staging.lastPathComponent.dropFirst(prefix.count))
                let destination = folder.appendingPathComponent(id, isDirectory: true)
                try fm.createDirectory(at: destination, withIntermediateDirectories: false)
                try photoData.write(to: destination.appendingPathComponent("keep"))
                try photoData.write(to: photo)
                try videoData.write(to: video)
            }
        }
        let remaining = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent != first.id && $0.lastPathComponent != second.id }
        try expect(remaining.count == 1, "Only the collision fixture should remain")
        if let collision = remaining.first {
            try expect(try Data(contentsOf: collision.appendingPathComponent("keep")) == photoData,
                       "Destination contents must remain intact")
            try fm.removeItem(at: collision)
        }

        // Unprivileged Windows hosts may not have permission to create symlinks.
        #if !os(Windows)
        let linkedItem = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createSymbolicLink(at: linkedItem, withDestinationURL: item)
        try expect(try archive.entries().count == 2, "A symlink item directory must not be followed")
        try fm.removeItem(at: linkedItem)
        try fm.removeItem(at: second.videoURL)
        try fm.createSymbolicLink(at: second.videoURL, withDestinationURL: first.videoURL)
        try expect(try archive.entries().map(\.id) == [first.id], "A symlink media file must not be followed")
        try await rejects("Symlink output cannot be published") {
            _ = try await archive.write(assetIdentifier: "symlink", creationDate: nil, photoFilename: "a.jpg", videoFilename: "a.mov") { photo, video in
                try photoData.write(to: photo)
                try fm.createSymbolicLink(at: video, withDestinationURL: first.videoURL)
            }
        }
        try expect(try fm.contentsOfDirectory(atPath: folder.path).sorted() == [first.id, second.id].sorted(),
                   "Rejected symlink output should not leak a staging directory")
        #endif

        let otherRoot = root.appendingPathComponent("Other", isDirectory: true)
        try fm.createDirectory(at: otherRoot, withIntermediateDirectories: false)
        try expect(try LiveArchive(root: otherRoot).entries().isEmpty, "A different root must not see the archive")
        let reserved = otherRoot.appendingPathComponent(folder.lastPathComponent)
        try photoData.write(to: reserved)
        try await rejects("A file at the archive directory path must not be treated as an empty archive") {
            _ = try LiveArchive(root: otherRoot).entries()
        }
        try await rejects("A file at the archive directory path must not be overwritten") {
            _ = try await LiveArchive(root: otherRoot).write(assetIdentifier: "blocked", creationDate: nil,
                                                           photoFilename: "a.jpg", videoFilename: "a.mov") { _, _ in
                throw Failure.assertion("Export should not run when archive directory is blocked")
            }
        }
        try expect(try Data(contentsOf: reserved) == photoData, "Existing file must remain intact")
        print("Archive smoke tests passed")
    }

    private static func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try condition() else { throw Failure.assertion(message) }
    }

    private static func rejects(_ message: String, _ operation: () async throws -> Void) async throws {
        do {
            try await operation()
        } catch let failure as Failure {
            throw failure
        } catch {
            return
        }
        throw Failure.assertion(message)
    }
}
