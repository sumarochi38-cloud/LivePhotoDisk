import Foundation

struct ArchiveEntry: Identifiable, Sendable {
    let id: String
    let assetIdentifier: String
    let creationDate: Date?
    let photoURL: URL
    let videoURL: URL
}

/// Stores an archive in a dedicated subfolder of the selected folder. Callers hold
/// any required security-scoped access for the duration of a read or write.
struct LiveArchive: Sendable {
    private static let folderName = "LivePhotoDisk Archive"
    private static let metadataName = "metadata.json"
    private static let formatVersion = 1
    private let root: URL

    init(root: URL) {
        self.root = root
    }

    /// Reads only immediate UUID directories. An unreadable archive folder throws;
    /// malformed, unsupported, or incomplete individual items are skipped.
    func entries() throws -> [ArchiveEntry] {
        guard let folder = try archiveFolder(create: false) else { return [] }
        let children = try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )
        return children.compactMap { child -> ArchiveEntry? in
            let id = child.lastPathComponent
            guard UUID(uuidString: id)?.uuidString == id.uppercased() else { return nil }
            return try? Self.readEntry(in: child, id: id)
        }.sorted { lhs, rhs in
            switch (lhs.creationDate, rhs.creationDate) {
            case let (left?, right?) where left != right: return left > right
            case (_?, nil): return true
            case (nil, _?): return false
            default: return lhs.id < rhs.id
            }
        }
    }

    /// The exporter writes only to the two provided URLs and closes both outputs
    /// before returning. A successful export is then published as one directory.
    func write(
        assetIdentifier: String,
        creationDate: Date?,
        photoFilename: String,
        videoFilename: String,
        export: (URL, URL) async throws -> Void
    ) async throws -> ArchiveEntry {
        try Self.validateFilenames(photoFilename, videoFilename)
        try Task.checkCancellation()
        guard let folder = try archiveFolder(create: true) else { throw ArchiveError.invalidDirectory(root) }
        let fm = FileManager.default
        let id = UUID().uuidString
        let staging = folder.appendingPathComponent(".staging-\(id)", isDirectory: true)
        let destination = folder.appendingPathComponent(id, isDirectory: true)
        // Exclusive creation: never clean up a staging path we did not create.
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        var published = false
        defer {
            // Do not follow a parent symlink if the archive was moved or replaced
            // while the exporter was suspended. Leftover staging is never read.
            if !published, (try? Self.requireDirectory(root)) != nil,
               (try? Self.requireDirectory(folder)) != nil {
                try? fm.removeItem(at: staging)
            }
        }

        let metadata = Metadata(
            version: Self.formatVersion, assetIdentifier: assetIdentifier, creationDate: creationDate,
            photoFilename: photoFilename, videoFilename: videoFilename
        )
        let pending = metadata.entry(in: staging, id: id)
        try await export(pending.photoURL, pending.videoURL)
        try Task.checkCancellation()
        try Self.requireDirectory(root)
        try Self.requireDirectory(folder)
        try Self.requireDirectory(staging)
        try Self.requireNonemptyFile(pending.photoURL)
        try Self.requireNonemptyFile(pending.videoURL)

        let data = try JSONEncoder().encode(metadata)
        try data.write(to: staging.appendingPathComponent(Self.metadataName), options: .withoutOverwriting)
        try Task.checkCancellation()
        guard try Self.attributesIfPresent(at: destination) == nil else {
            throw ArchiveError.destinationExists(destination)
        }
        // Siblings on one volume: FileManager moves the directory by rename, and
        // reports an existing destination as an error instead of replacing it.
        try fm.moveItem(at: staging, to: destination)
        published = true
        return metadata.entry(in: destination, id: id)
    }

    private func archiveFolder(create: Bool) throws -> URL? {
        guard root.isFileURL else { throw ArchiveError.invalidDirectory(root) }
        try Self.requireDirectory(root)
        let folder = root.appendingPathComponent(Self.folderName, isDirectory: true)
        if let attributes = try Self.attributesIfPresent(at: folder) {
            guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                throw ArchiveError.invalidDirectory(folder)
            }
            return folder
        }
        guard create else { return nil }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
            // Another writer may have created the archive directory first.
            try Self.requireDirectory(folder)
        }
        return folder
    }

    private static func readEntry(in folder: URL, id: String) throws -> ArchiveEntry {
        try requireDirectory(folder)
        let metadataURL = folder.appendingPathComponent(metadataName)
        try requireNonemptyFile(metadataURL)
        let metadata = try JSONDecoder().decode(Metadata.self, from: Data(contentsOf: metadataURL))
        guard metadata.version == formatVersion else { throw ArchiveError.unsupportedVersion }
        try validateFilenames(metadata.photoFilename, metadata.videoFilename)
        let entry = metadata.entry(in: folder, id: id)
        try requireNonemptyFile(entry.photoURL)
        try requireNonemptyFile(entry.videoURL)
        return entry
    }

    private static func validateFilenames(_ photo: String, _ video: String) throws {
        // Single path components portable across Apple and common removable
        // drive filesystems; notably, backslash and colon are not allowed.
        let forbidden = CharacterSet(charactersIn: "/\\:<>\"|?*").union(.controlCharacters)
        for name in [photo, video] {
            let stem = name.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first
            let device = stem.map { String($0).trimmingCharacters(in: .whitespaces).uppercased() } ?? ""
            let isDevice = ["CON", "PRN", "AUX", "NUL"].contains(device) ||
                ((device.hasPrefix("COM") || device.hasPrefix("LPT")) &&
                    device.count == 4 && "123456789¹²³".contains(device.suffix(1)))
            guard !name.isEmpty, !name.hasSuffix("."), !name.hasSuffix(" "), !isDevice,
                  name.rangeOfCharacter(from: forbidden) == nil,
                  filenameKey(name) != filenameKey(metadataName) else {
                throw ArchiveError.invalidFilename(name)
            }
        }
        guard filenameKey(photo) != filenameKey(video) else { throw ArchiveError.duplicateFilenames }
    }

    private static func filenameKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: nil)
    }

    // Item attributes describe the directory entry itself (lstat semantics),
    // so a symlink is rejected even if its target is a valid file or directory.
    private static func attributesIfPresent(at url: URL) throws -> [FileAttributeKey: Any]? {
        do {
            return try FileManager.default.attributesOfItem(atPath: url.path)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    private static func requireDirectory(_ url: URL) throws {
        let attributes = try attributesIfPresent(at: url)
        guard attributes?[.type] as? FileAttributeType == .typeDirectory else {
            throw ArchiveError.invalidDirectory(url)
        }
    }

    private static func requireNonemptyFile(_ url: URL) throws {
        let attributes = try attributesIfPresent(at: url)
        guard attributes?[.type] as? FileAttributeType == .typeRegular,
              let size = attributes?[.size] as? NSNumber, size.uint64Value > 0 else {
            throw ArchiveError.invalidFile(url)
        }
    }

    private struct Metadata: Codable {
        let version: Int
        let assetIdentifier: String
        let creationDate: Date?
        let photoFilename: String
        let videoFilename: String

        func entry(in folder: URL, id: String) -> ArchiveEntry {
            ArchiveEntry(
                id: id, assetIdentifier: assetIdentifier, creationDate: creationDate,
                photoURL: folder.appendingPathComponent(photoFilename, isDirectory: false),
                videoURL: folder.appendingPathComponent(videoFilename, isDirectory: false)
            )
        }
    }

    private enum ArchiveError: LocalizedError {
        case invalidDirectory(URL)
        case invalidFilename(String)
        case duplicateFilenames
        case invalidFile(URL)
        case destinationExists(URL)
        case unsupportedVersion

        var errorDescription: String? {
            switch self {
            case .invalidDirectory(let url): return "Not an archive directory: \(url.path)"
            case .invalidFilename(let name): return "Invalid archive filename: \(name)"
            case .duplicateFilenames: return "The photo and video filenames must differ."
            case .invalidFile(let url): return "Expected a nonempty regular file at \(url.path)."
            case .destinationExists(let url): return "An archive item already exists at \(url.path)."
            case .unsupportedVersion: return "Unsupported archive metadata version."
            }
        }
    }
}
