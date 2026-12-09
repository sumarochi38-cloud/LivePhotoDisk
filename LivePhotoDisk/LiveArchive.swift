import Foundation

enum MediaKind: String, Codable, Sendable, CaseIterable {
    case live, photo, video
}

struct ArchiveEntry: Identifiable, Sendable {
    let id: String
    let assetIdentifier: String
    let kind: MediaKind
    let creationDate: Date?
    /// The still image for `.live` and `.photo`, the movie for `.video`.
    let primaryURL: URL
    /// The paired movie of a `.live` item; nil for every other kind.
    let pairedVideoURL: URL?
    let byteSize: Int64
}

/// Stores an archive in a dedicated subfolder of the selected folder. Callers hold
/// any required security-scoped access for the duration of a read or write.
///
/// Format version 1 (first app release) stored only Live Photos. Version 2 adds
/// plain photos and videos. Both versions are readable; new items are written as 2.
struct LiveArchive: Sendable {
    private static let folderName = "LivePhotoDisk Archive"
    private static let metadataName = "metadata.json"
    private static let formatVersion = 2
    private let root: URL

    init(root: URL) {
        self.root = root
    }

    /// Free space on the volume holding the archive, when the system reports it.
    func availableCapacity() -> Int64? {
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        guard let values = try? root.resourceValues(forKeys: keys) else { return nil }
        if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        if let plain = values.volumeAvailableCapacity { return Int64(plain) }
        return nil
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

    /// The exporter writes only to the provided URLs (the second is nil unless the
    /// item is a Live Photo) and closes all outputs before returning. A successful
    /// export is then published as one directory.
    func write(
        assetIdentifier: String,
        kind: MediaKind,
        creationDate: Date?,
        primaryFilename: String,
        pairedFilename: String?,
        export: (URL, URL?) async throws -> Void
    ) async throws -> ArchiveEntry {
        guard (kind == .live) == (pairedFilename != nil) else { throw ArchiveError.invalidKind }
        try Self.validateFilenames(primaryFilename, pairedFilename)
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
            kind: kind, primaryFilename: primaryFilename, pairedFilename: pairedFilename,
            photoFilename: nil, videoFilename: nil
        )
        let pendingPrimary = staging.appendingPathComponent(primaryFilename, isDirectory: false)
        let pendingPaired = pairedFilename.map { staging.appendingPathComponent($0, isDirectory: false) }
        try await export(pendingPrimary, pendingPaired)
        try Task.checkCancellation()
        try Self.requireDirectory(root)
        try Self.requireDirectory(folder)
        try Self.requireDirectory(staging)
        var size = try Self.requireNonemptyFile(pendingPrimary)
        if let pendingPaired { size += try Self.requireNonemptyFile(pendingPaired) }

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
        return ArchiveEntry(
            id: id, assetIdentifier: assetIdentifier, kind: kind, creationDate: creationDate,
            primaryURL: destination.appendingPathComponent(primaryFilename, isDirectory: false),
            pairedVideoURL: pairedFilename.map { destination.appendingPathComponent($0, isDirectory: false) },
            byteSize: Int64(clamping: size)
        )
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
        let layout = try metadata.layout()
        try validateFilenames(layout.primary, layout.paired)
        let primaryURL = folder.appendingPathComponent(layout.primary, isDirectory: false)
        var size = try requireNonemptyFile(primaryURL)
        var pairedURL: URL?
        if let paired = layout.paired {
            let url = folder.appendingPathComponent(paired, isDirectory: false)
            size += try requireNonemptyFile(url)
            pairedURL = url
        }
        return ArchiveEntry(
            id: id, assetIdentifier: metadata.assetIdentifier, kind: layout.kind,
            creationDate: metadata.creationDate, primaryURL: primaryURL, pairedVideoURL: pairedURL,
            byteSize: Int64(clamping: size)
        )
    }

    private static func validateFilenames(_ primary: String, _ paired: String?) throws {
        // Single path components portable across Apple and common removable
        // drive filesystems; notably, backslash and colon are not allowed.
        let forbidden = CharacterSet(charactersIn: "/\\:<>\"|?*").union(.controlCharacters)
        for name in [primary] + (paired.map { [$0] } ?? []) {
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
        if let paired, filenameKey(primary) == filenameKey(paired) { throw ArchiveError.duplicateFilenames }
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

    @discardableResult
    private static func requireNonemptyFile(_ url: URL) throws -> UInt64 {
        let attributes = try attributesIfPresent(at: url)
        guard attributes?[.type] as? FileAttributeType == .typeRegular,
              let size = attributes?[.size] as? NSNumber, size.uint64Value > 0 else {
            throw ArchiveError.invalidFile(url)
        }
        return size.uint64Value
    }

    private struct Layout {
        let kind: MediaKind
        let primary: String
        let paired: String?
    }

    private struct Metadata: Codable {
        let version: Int
        let assetIdentifier: String
        let creationDate: Date?
        // Version 2.
        let kind: MediaKind?
        let primaryFilename: String?
        let pairedFilename: String?
        // Version 1: always a Live Photo.
        let photoFilename: String?
        let videoFilename: String?

        func layout() throws -> Layout {
            switch version {
            case 1:
                guard let photo = photoFilename, let video = videoFilename else { throw ArchiveError.invalidMetadata }
                return Layout(kind: .live, primary: photo, paired: video)
            case 2:
                guard let kind, let primary = primaryFilename else { throw ArchiveError.invalidMetadata }
                guard (kind == .live) == (pairedFilename != nil) else { throw ArchiveError.invalidMetadata }
                return Layout(kind: kind, primary: primary, paired: pairedFilename)
            default:
                throw ArchiveError.unsupportedVersion
            }
        }
    }

    private enum ArchiveError: LocalizedError {
        case invalidDirectory(URL)
        case invalidFilename(String)
        case duplicateFilenames
        case invalidFile(URL)
        case destinationExists(URL)
        case unsupportedVersion
        case invalidMetadata
        case invalidKind

        var errorDescription: String? {
            switch self {
            case .invalidDirectory(let url): return "Not an archive directory: \(url.path)"
            case .invalidFilename(let name): return "Invalid archive filename: \(name)"
            case .duplicateFilenames: return "The photo and video filenames must differ."
            case .invalidFile(let url): return "Expected a nonempty regular file at \(url.path)."
            case .destinationExists(let url): return "An archive item already exists at \(url.path)."
            case .unsupportedVersion: return "Unsupported archive metadata version."
            case .invalidMetadata: return "Archive metadata is incomplete."
            case .invalidKind: return "A paired video is required for Live Photos, and only for them."
            }
        }
    }
}
