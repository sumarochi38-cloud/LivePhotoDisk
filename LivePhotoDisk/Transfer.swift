import Foundation

/// Thread-safe running total of bytes moved; read by the progress ticker.
final class ByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int64 = 0

    func add(_ count: Int) {
        lock.lock()
        value += Int64(count)
        lock.unlock()
    }

    var total: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

enum Format {
    static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    static func speed(_ bytesPerSecond: Double) -> String {
        bytes(Int64(max(0, bytesPerSecond))) + "/с"
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        if total < 60 { return "\(max(total, 1)) с" }
        if total < 3600 { return "\(total / 60) мин \(total % 60) с" }
        return "\(total / 3600) ч \((total % 3600) / 60) мин"
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

enum FileCopy {
    /// Copies in 4 MB pieces so progress and cancellation work for large videos.
    /// `async` on purpose: a nonisolated async function runs off the main actor.
    static func copy(from source: URL, to destination: URL, counter: ByteCounter?) async throws {
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        while true {
            try Task.checkCancellation()
            let chunk = try input.read(upToCount: 4 * 1024 * 1024)
            guard let chunk, !chunk.isEmpty else { break }
            try output.write(contentsOf: chunk)
            counter?.add(chunk.count)
        }
        try output.synchronize()
    }
}
