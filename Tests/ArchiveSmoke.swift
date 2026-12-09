// Run from the repository root:
// swiftc -swift-version 5 -parse-as-library LivePhotoDisk/LiveArchive.swift Tests/ArchiveSmoke.swift -o archive-smoke && ./archive-smoke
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

        // Live Photo
        let live = try await archive.write(
            assetIdentifier: "asset:with/slash", kind: .live, creationDate: date,
            primaryFilename: "A #1.HEIC", pairedFilename: "A #1.MOV"
        ) { photo, video in
            try expect(try archive.entries().isEmpty, "A staged export must not be visible")
            try photoData.write(to: photo)
            try videoData.write(to: try unwrap(video))
        }
        try expect(live.kind == .live && live.byteSize == 5, "Live entry should report both files")

        // Plain photo and video
        let photo = try await archive.write(
            assetIdentifier: "photo-1", kind: .photo, creationDate: nil, primaryFilename: "P.JPG", pairedFilename: nil
        ) { primary, paired in
            try expect(paired == nil, "A photo has no paired file")
            try photoData.write(to: primary)
        }
        let movie = try await archive.write(
            assetIdentifier: "video-1", kind: .video, creationDate: date.addingTimeInterval(-10),
            primaryFilename: "V.MOV", pairedFilename: nil
        ) { primary, _ in try videoData.write(to: primary) }

        let installed = try LiveArchive(root: root).entries()
        try expect(Set(installed.map(\.id)) == [live.id, photo.id, movie.id], "Reopening should return all items")
        try expect(Dictionary(uniqueKeysWithValues: installed.map { ($0.id, $0.kind) })
                   == [live.id: .live, photo.id: .photo, movie.id: .video], "Kinds should round-trip")
        let readLive = try unwrap(installed.first { $0.id == live.id })
        try expect(readLive.assetIdentifier == "asset:with/slash" && readLive.creationDate == date, "Metadata should round-trip")
        try expect(try Data(contentsOf: readLive.primaryURL) == photoData, "Photo bytes should round-trip")
        try expect(try Data(contentsOf: try unwrap(readLive.pairedVideoURL)) == videoData, "Video bytes should round-trip")
        try expect(installed.first { $0.id == photo.id }?.pairedVideoURL == nil, "A photo has no paired video")
        try expect(installed.last?.id == photo.id, "Entries without a date sort last")
        try expect((archive.availableCapacity() ?? 1) > 0, "Free capacity should be reported or unknown")

        // Invalid combinations
        try await rejects("A Live Photo without a pair is invalid") {
            _ = try await archive.write(assetIdentifier: "x", kind: .live, creationDate: nil,
                                        primaryFilename: "a.heic", pairedFilename: nil) { _, _ in }
        }
        try await rejects("A photo with a pair is invalid") {
            _ = try await archive.write(assetIdentifier: "x", kind: .photo, creationDate: nil,
                                        primaryFilename: "a.heic", pairedFilename: "a.mov") { _, _ in }
        }

        let folder = live.primaryURL.deletingLastPathComponent().deletingLastPathComponent()

        // Backward compatibility: a version 1 item from the first app release.
        let legacyID = UUID().uuidString
        let legacy = folder.appendingPathComponent(legacyID, isDirectory: true)
        try fm.createDirectory(at: legacy, withIntermediateDirectories: false)
        try photoData.write(to: legacy.appendingPathComponent("old.HEIC"))
        try videoData.write(to: legacy.appendingPathComponent("old.MOV"))
        let legacyJSON: [String: Any] = [
            "version": 1, "assetIdentifier": "legacy", "creationDate": 1.5,
            "photoFilename": "old.HEIC", "videoFilename": "old.MOV"
        ]
        try JSONSerialization.data(withJSONObject: legacyJSON).write(to: legacy.appendingPathComponent("metadata.json"))
        let withLegacy = try archive.entries()
        let old = try unwrap(withLegacy.first { $0.id == legacyID })
        try expect(old.kind == .live && old.pairedVideoURL?.lastPathComponent == "old.MOV" && old.byteSize == 5,
                   "Version 1 items should read as Live Photos")

        // Corruption handling on a copy of the Live item
        let item = live.primaryURL.deletingLastPathComponent()
        let metadataURL = item.appendingPathComponent("metadata.json")
        let originalMetadata = try Data(contentsOf: metadataURL)
        guard var metadata = try JSONSerialization.jsonObject(with: originalMetadata) as? [String: Any] else {
            throw Failure.assertion("Metadata should be a JSON object")
        }
        try expect(metadata["version"] as? Int == 2, "New metadata must declare version 2")
        let others = Set([photo.id, movie.id, legacyID])
        func visible() throws -> Set<String> { Set(try archive.entries().map(\.id)) }
        metadata["version"] = 999
        try JSONSerialization.data(withJSONObject: metadata).write(to: metadataURL)
        try expect(try visible() == others, "Unsupported versions should be ignored")
        try Data("not JSON".utf8).write(to: metadataURL)
        try expect(try visible() == others, "Broken metadata should not hide valid entries")
        metadata["version"] = 2
        metadata["primaryFilename"] = "../\(photo.id)/P.JPG"
        try JSONSerialization.data(withJSONObject: metadata).write(to: metadataURL)
        try expect(try visible() == others, "Metadata must not escape the item directory")
        metadata["primaryFilename"] = "A #1.HEIC"
        metadata["pairedFilename"] = NSNull()
        try JSONSerialization.data(withJSONObject: metadata).write(to: metadataURL)
        try expect(try visible() == others, "A Live item without its pair is malformed")
        try originalMetadata.write(to: metadataURL)
        try expect(try visible() == others.union([live.id]), "Restored metadata should reappear")
        let pairedURL = try unwrap(live.pairedVideoURL)
        try fm.removeItem(at: pairedURL)
        try expect(try visible() == others, "Missing video should hide its item")
        try fm.createDirectory(at: pairedURL, withIntermediateDirectories: false)
        try expect(try visible() == others, "A directory does not qualify as a video")
        try fm.removeItem(at: pairedURL)
        try Data().write(to: pairedURL)
        try expect(try visible() == others, "An empty video should hide its item")
        try fm.removeItem(at: pairedURL)
        try videoData.write(to: pairedURL)
        try expect(try visible() == others.union([live.id]), "Repaired item should reappear")

        let ignored = folder.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try fm.copyItem(at: item, to: ignored)
        try expect(try archive.entries().count == 4, "Orphan staging folders should never be read")
        try fm.removeItem(at: ignored)

        // Failure handling
        do {
            _ = try await archive.write(assetIdentifier: "partial", kind: .live, creationDate: nil,
                                        primaryFilename: "a.jpg", pairedFilename: "a.mov") { primary, _ in
                try photoData.write(to: primary)
                throw Failure.export
            }
            throw Failure.assertion("Exporter error should propagate")
        } catch Failure.export {
            // Expected; the original error is preserved.
        }
        try await rejects("A zero-byte output cannot be published") {
            _ = try await archive.write(assetIdentifier: "zero", kind: .live, creationDate: nil,
                                        primaryFilename: "a.jpg", pairedFilename: "a.mov") { primary, paired in
                try photoData.write(to: primary)
                try Data().write(to: try unwrap(paired))
            }
        }
        try await rejects("A video that was never written cannot be published") {
            _ = try await archive.write(assetIdentifier: "none", kind: .video, creationDate: nil,
                                        primaryFilename: "v.mov", pairedFilename: nil) { _, _ in }
        }
        try await rejects("An exporter cannot overwrite the manifest name") {
            _ = try await archive.write(assetIdentifier: "manifest", kind: .photo, creationDate: nil,
                                        primaryFilename: "a.jpg", pairedFilename: nil) { primary, _ in
                try photoData.write(to: primary)
                try photoData.write(to: primary.deletingLastPathComponent().appendingPathComponent("metadata.json"))
            }
        }
        for (primary, paired) in [("../a.jpg", "a.mov"), ("/a.jpg", "a.mov"), ("a\\b.jpg", "a.mov"),
                                  ("a:b.jpg", "a.mov"), ("..", "a.mov"), ("METADATA.JSON", "a.mov"), ("A.JPG", "a.jpg"),
                                  ("café.jpg", "cafe\u{301}.JPG")] {
            try await rejects("Unsafe or overlapping filenames must be rejected: \(primary), \(paired)") {
                _ = try await archive.write(assetIdentifier: "bad name", kind: .live, creationDate: nil,
                                            primaryFilename: primary, pairedFilename: paired) { _, _ in
                    throw Failure.assertion("Invalid filename should be rejected before invoking exporter")
                }
            }
        }
        try expect(Set(try fm.contentsOfDirectory(atPath: folder.path)) == [live.id, photo.id, movie.id, legacyID],
                   "Failures should not publish anything or leak staging directories")

        // Unprivileged Windows hosts may not have permission to create symlinks.
        #if !os(Windows)
        let linkedItem = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createSymbolicLink(at: linkedItem, withDestinationURL: item)
        try expect(try archive.entries().count == 4, "A symlink item directory must not be followed")
        try fm.removeItem(at: linkedItem)
        try fm.removeItem(at: pairedURL)
        try fm.createSymbolicLink(at: pairedURL, withDestinationURL: movie.primaryURL)
        try expect(try visible() == others, "A symlink media file must not be followed")
        try fm.removeItem(at: pairedURL)
        try videoData.write(to: pairedURL)
        try await rejects("Symlink output cannot be published") {
            _ = try await archive.write(assetIdentifier: "symlink", kind: .photo, creationDate: nil,
                                        primaryFilename: "a.jpg", pairedFilename: nil) { primary, _ in
                try fm.createSymbolicLink(at: primary, withDestinationURL: movie.primaryURL)
            }
        }
        try expect(Set(try fm.contentsOfDirectory(atPath: folder.path)) == [live.id, photo.id, movie.id, legacyID],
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
            _ = try await LiveArchive(root: otherRoot).write(assetIdentifier: "blocked", kind: .photo, creationDate: nil,
                                                            primaryFilename: "a.jpg", pairedFilename: nil) { _, _ in
                throw Failure.assertion("Export should not run when archive directory is blocked")
            }
        }
        try expect(try Data(contentsOf: reserved) == photoData, "Existing file must remain intact")
        print("Archive smoke tests passed")
    }

    private static func unwrap<T>(_ value: T?) throws -> T {
        guard let value else { throw Failure.assertion("Unexpected nil") }
        return value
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
