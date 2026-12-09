import Photos
import SwiftUI
import UIKit

enum MediaFilter: String, CaseIterable, Identifiable {
    case all = "Всё", live = "Live", photo = "Фото", video = "Видео"
    var id: String { rawValue }
    var kind: MediaKind? {
        switch self {
        case .all: return nil
        case .live: return .live
        case .photo: return .photo
        case .video: return .video
        }
    }
}

extension MediaKind {
    var title: String {
        switch self {
        case .live: return "Live Photo"
        case .photo: return "Фото"
        case .video: return "Видео"
        }
    }
}

struct Tile: Identifiable {
    let id: String
    let kind: MediaKind
    let date: Date?
    let duration: TimeInterval
    /// Short note shown on the thumbnail, e.g. "В копии".
    let badge: String?
    /// A blocked tile cannot be selected at all.
    let blocked: Bool
}

struct MonthSection: Identifiable {
    let id: String
    let title: String
    let tiles: [Tile]
}

struct RunState {
    var title: String
    var detail: String
    var done: Int
    var total: Int
    var bytes: Int64 = 0
    var totalBytes: Int64 = 0
    var speed: Double = 0
    var elapsed: TimeInterval = 0
    var cancelling = false

    var fraction: Double {
        if totalBytes > 0 { return min(1, Double(bytes) / Double(totalBytes)) }
        return total > 0 ? Double(done) / Double(total) : 0
    }

    var remaining: TimeInterval? {
        guard totalBytes > 0, speed > 1024, bytes > 0 else { return nil }
        return max(0, Double(totalBytes - bytes) / speed)
    }
}

struct Report: Identifiable {
    let id = UUID()
    let title: String
    let text: String
    let canRetry: Bool
}

struct PreviewTarget: Identifiable {
    let id: String
}

@MainActor
final class AppModel: ObservableObject {
    enum Mode: String, CaseIterable, Identifiable {
        case backup = "На диск"
        case restore = "В «Фото»"
        var id: String { rawValue }
    }

    private static let restoredKey = "restoredEntryIDs"
    private static let spaceMargin: Int64 = 64 * 1024 * 1024

    // Inputs
    @Published var mode: Mode = .backup {
        didSet { if mode != oldValue { selection.removeAll(); rebuild() } }
    }
    @Published var filter: MediaFilter = .all { didSet { rebuild() } }
    @Published var selection: Set<String> = [] { didSet { refreshSelectedBytes() } }
    @Published var preview: PreviewTarget?
    @Published var report: Report?

    // Derived and loaded state
    @Published private(set) var photoStatus = PHAuthorizationStatus.notDetermined
    @Published private(set) var albums: [AlbumInfo] = []
    @Published private(set) var albumID = AlbumInfo.allID
    @Published private(set) var sections: [MonthSection] = []
    @Published private(set) var visibleCount = 0
    @Published private(set) var kindCounts: [MediaKind: Int] = [:]
    @Published private(set) var selectedBytes: Int64 = 0
    @Published private(set) var folder: URL?
    @Published private(set) var archiveReady = false
    @Published private(set) var isLoading = false
    @Published private(set) var run: RunState?

    private var library: [LibraryItem] = []
    private var libraryByID: [String: LibraryItem] = [:]
    private var entries: [ArchiveEntry] = []
    private var entryByID: [String: ArchiveEntry] = [:]
    private var inLibrary: Set<String> = []
    private var restoredIDs: Set<String>
    private var sizeCache: [String: Int64] = [:]
    private var selectableIDs: [String] = []
    private var accessingFolder: URL?
    private var runTask: Task<Void, Never>?
    private var sizeTask: Task<Void, Never>?
    private var retryIDs: [String] = []

    init() {
        restoredIDs = Set(UserDefaults.standard.stringArray(forKey: Self.restoredKey) ?? [])
    }

    var allowed: Bool { photoStatus == .authorized || photoStatus == .limited }
    var isRunning: Bool { run != nil }
    var canStart: Bool { !selection.isEmpty && archiveReady && allowed && !isRunning }

    var summary: String? {
        guard !selection.isEmpty else { return nil }
        let count = selection.count
        let mod10 = count % 10, mod100 = count % 100
        let noun = (mod10 == 1 && mod100 != 11) ? "элемент"
            : ((2...4).contains(mod10) && !(12...14).contains(mod100)) ? "элемента" : "элементов"
        var text = "Выбрано \(count) \(noun)"
        if selectedBytes > 0 { text += ", около \(Format.bytes(selectedBytes))" }
        return text
    }

    // MARK: Photos library

    func requestAccess() async {
        guard !isRunning else { return }
        photoStatus = await PhotoService.authorization()
        guard allowed else {
            library = []
            libraryByID = [:]
            rebuild()
            notify("Нет доступа к медиатеке. Разреши доступ к «Фото» для LiveBridge в настройках iPhone.")
            return
        }
        albums = PhotoService.albums()
        await loadLibrary()
        await rescanIfNeeded()
    }

    func selectAlbum(_ id: String) async {
        guard id != albumID, !isRunning else { return }
        albumID = id
        await loadLibrary()
    }

    private func loadLibrary() async {
        isLoading = true
        defer { isLoading = false }
        let collection = albums.first { $0.id == albumID }?.collection
        let items = await Task.detached(priority: .userInitiated) { PhotoService.fetchItems(in: collection) }.value
        library = items
        libraryByID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if mode == .backup { selection.removeAll() }
        rebuild()
    }

    private func rescanIfNeeded() async {
        if folder != nil { await scanArchive() }
    }

    // MARK: Archive folder

    func setFolder(_ url: URL) async {
        guard !isRunning else { return }
        if let old = accessingFolder { old.stopAccessingSecurityScopedResource() }
        // Access stays open while the folder is selected: thumbnails read it lazily.
        accessingFolder = url.startAccessingSecurityScopedResource() ? url : nil
        folder = url
        await scanArchive()
    }

    func scanArchive() async {
        guard let folder, !isRunning else { return }
        isLoading = true
        defer { isLoading = false }
        selection.removeAll()
        let archive = LiveArchive(root: folder)
        do {
            let result = try await Task.detached(priority: .userInitiated) { try archive.entries() }.value
            apply(entries: result)
            archiveReady = true
        } catch {
            apply(entries: [])
            archiveReady = false
            notify("Не удалось прочитать папку. \(error.localizedDescription)")
        }
    }

    private func apply(entries result: [ArchiveEntry]) {
        entries = result
        entryByID = Dictionary(result.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        inLibrary = allowed ? PhotoService.existingIdentifiers(result.map(\.assetIdentifier)) : []
        rebuild()
    }

    // MARK: Tiles

    private static let monthFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = "LLLL yyyy"
        return formatter
    }()

    private func rebuild() {
        var base: [Tile]
        switch mode {
        case .backup:
            let saved = Set(entries.map(\.assetIdentifier))
            base = library.map { item in
                let archived = saved.contains(item.id)
                return Tile(id: item.id, kind: item.kind, date: item.creationDate, duration: item.duration,
                            badge: archived ? "В копии" : nil, blocked: archived)
            }
        case .restore:
            base = entries.map { entry in
                let already = restoredIDs.contains(entry.id) || inLibrary.contains(entry.assetIdentifier)
                return Tile(id: entry.id, kind: entry.kind, date: entry.creationDate, duration: 0,
                            badge: already ? "Уже в «Фото»" : nil, blocked: false)
            }
        }
        var counts: [MediaKind: Int] = [:]
        for tile in base { counts[tile.kind, default: 0] += 1 }
        kindCounts = counts
        if let kind = filter.kind { base = base.filter { $0.kind == kind } }
        visibleCount = base.count
        selectableIDs = base.filter { !$0.blocked && $0.badge == nil }.map(\.id)

        let calendar = Calendar.current
        var order: [String] = []
        var buckets: [String: [Tile]] = [:]
        var titles: [String: String] = [:]
        for tile in base {
            let key: String
            if let date = tile.date {
                let parts = calendar.dateComponents([.year, .month], from: date)
                key = "\(parts.year ?? 0)-\(parts.month ?? 0)"
                if titles[key] == nil { titles[key] = Self.monthFormatter.string(from: date).capitalized }
            } else {
                key = "none"
                titles[key] = "Без даты"
            }
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(tile)
        }
        sections = order.map { MonthSection(id: $0, title: titles[$0] ?? $0, tiles: buckets[$0] ?? []) }
        let valid = Set(base.map(\.id))
        if !selection.isSubset(of: valid) { selection.formIntersection(valid) }
    }

    func toggle(_ tile: Tile) {
        guard !tile.blocked, !isRunning else { return }
        if selection.contains(tile.id) { selection.remove(tile.id) } else { selection.insert(tile.id) }
    }

    func selectAllVisible() {
        guard !isRunning else { return }
        selection = Set(selectableIDs)
    }

    func clearSelection() {
        guard !isRunning else { return }
        selection.removeAll()
    }

    func isMonthFullySelected(_ section: MonthSection) -> Bool {
        let ids = section.tiles.filter { !$0.blocked && $0.badge == nil }.map(\.id)
        return !ids.isEmpty && ids.allSatisfy(selection.contains)
    }

    func toggleMonth(_ section: MonthSection) {
        guard !isRunning else { return }
        let ids = section.tiles.filter { !$0.blocked && $0.badge == nil }.map(\.id)
        if isMonthFullySelected(section) { selection.subtract(ids) } else { selection.formUnion(ids) }
    }

    // MARK: Selection size

    private func refreshSelectedBytes() {
        sizeTask?.cancel()
        if mode == .restore {
            selectedBytes = selection.reduce(Int64(0)) { $0 + (entryByID[$1]?.byteSize ?? 0) }
            return
        }
        selectedBytes = selection.reduce(Int64(0)) { $0 + (sizeCache[$1] ?? 0) }
        let missing = selection.compactMap { id in sizeCache[id] == nil ? libraryByID[id] : nil }
        guard !missing.isEmpty else { return }
        sizeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.computeSizes(missing)
            guard !Task.isCancelled else { return }
            self.selectedBytes = self.selection.reduce(Int64(0)) { $0 + (self.sizeCache[$1] ?? 0) }
        }
    }

    private func computeSizes(_ items: [LibraryItem]) async {
        let todo = items.filter { sizeCache[$0.id] == nil }
        guard !todo.isEmpty else { return }
        let result = await Task.detached(priority: .utility) {
            todo.map { ($0.id, PhotoService.estimatedSize(of: $0)) }
        }.value
        for (id, size) in result { sizeCache[id] = size }
    }

    // MARK: Thumbnails and preview

    func thumbnail(for id: String, side: CGFloat) async -> UIImage? {
        if let item = libraryByID[id] { return await Thumbnails.library(item.asset, side: side) }
        if let entry = entryByID[id] { return await Thumbnails.archive(entry, side: side) }
        return nil
    }

    func libraryItem(_ id: String) -> LibraryItem? { libraryByID[id] }
    func archiveEntry(_ id: String) -> ArchiveEntry? { entryByID[id] }

    // MARK: Running a transfer

    func start() {
        guard canStart else { return }
        launch(ids: Array(selection))
    }

    func retryFailed() {
        guard !isRunning, !retryIDs.isEmpty else { return }
        selection = Set(retryIDs)
        launch(ids: retryIDs)
    }

    func cancel() {
        guard run != nil else { return }
        run?.cancelling = true
        runTask?.cancel()
    }

    private func launch(ids: [String]) {
        guard run == nil else { return }
        run = RunState(title: "Подготовка…", detail: "", done: 0, total: ids.count)
        runTask = Task { [weak self] in
            await self?.perform(ids)
        }
    }

    private func label(kind: MediaKind, date: Date?) -> String {
        guard let date else { return kind.title }
        return kind.title + " · " + date.formatted(date: .abbreviated, time: .shortened)
    }

    private func startTicker(_ counter: ByteCounter, started: Date) -> Task<Void, Never> {
        Task { [weak self] in
            var lastBytes: Int64 = 0
            var lastTime = Date()
            var speed = 0.0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, self.run != nil else { return }
                let now = Date()
                let bytes = counter.total
                let interval = now.timeIntervalSince(lastTime)
                if interval > 0 {
                    let instant = Double(bytes - lastBytes) / interval
                    speed = speed == 0 ? instant : speed * 0.7 + instant * 0.3
                }
                lastBytes = bytes
                lastTime = now
                self.run?.bytes = bytes
                self.run?.speed = speed
                self.run?.elapsed = now.timeIntervalSince(started)
            }
        }
    }

    private func perform(_ ids: [String]) async {
        UIApplication.shared.isIdleTimerDisabled = true
        let counter = ByteCounter()
        let started = Date()
        let ticker = startTicker(counter, started: started)
        defer {
            ticker.cancel()
            UIApplication.shared.isIdleTimerDisabled = false
            run = nil
            runTask = nil
            rebuild()
        }
        guard let folder, archiveReady, allowed else { return }
        let archive = LiveArchive(root: folder)
        var done = 0
        var failures: [(id: String, name: String, message: String)] = []
        var cancelled = false
        var stopReason: String?

        if mode == .backup {
            // Re-read the drive first so an item added meanwhile is never saved twice.
            do {
                let fresh = try await Task.detached(priority: .userInitiated) { try archive.entries() }.value
                apply(entries: fresh)
            } catch {
                notify("Не удалось прочитать папку. \(error.localizedDescription)")
                return
            }
            let saved = Set(entries.map(\.assetIdentifier))
            let items = ids.compactMap { libraryByID[$0] }
                .filter { !saved.contains($0.id) }
                .sorted { ($0.creationDate ?? .distantPast) > ($1.creationDate ?? .distantPast) }
            guard !items.isEmpty else { notify("Все выбранные элементы уже есть в копии."); return }
            await computeSizes(items)
            let totalBytes = items.reduce(Int64(0)) { $0 + (sizeCache[$1.id] ?? 0) }
            if totalBytes > 0, let free = archive.availableCapacity(), free < totalBytes + Self.spaceMargin {
                notify("На диске не хватает места: нужно около \(Format.bytes(totalBytes)), свободно \(Format.bytes(free)).")
                return
            }
            run?.total = items.count
            run?.totalBytes = totalBytes
            for (index, item) in items.enumerated() {
                if Task.isCancelled { cancelled = true; break }
                run?.title = "Копируем \(index + 1) из \(items.count)"
                run?.detail = label(kind: item.kind, date: item.creationDate)
                if let free = archive.availableCapacity(), free < Self.spaceMargin + (sizeCache[item.id] ?? 0) {
                    stopReason = "На диске закончилось место (свободно \(Format.bytes(free)))."
                    break
                }
                do {
                    let entry = try await PhotoService.backup(item, to: archive, counter: counter)
                    entries.append(entry)
                    entryByID[entry.id] = entry
                    selection.remove(item.id)
                    done += 1
                    run?.done = done
                } catch {
                    if Task.isCancelled { cancelled = true; break }
                    failures.append((item.id, label(kind: item.kind, date: item.creationDate), error.localizedDescription))
                }
            }
        } else {
            let todo = ids.compactMap { entryByID[$0] }
                .sorted { ($0.creationDate ?? .distantPast) > ($1.creationDate ?? .distantPast) }
            run?.total = todo.count
            run?.totalBytes = todo.reduce(Int64(0)) { $0 + $1.byteSize }
            for (index, entry) in todo.enumerated() {
                if Task.isCancelled { cancelled = true; break }
                run?.title = "Восстанавливаем \(index + 1) из \(todo.count)"
                run?.detail = label(kind: entry.kind, date: entry.creationDate)
                do {
                    try await PhotoService.restore(entry, counter: counter)
                    restoredIDs.insert(entry.id)
                    UserDefaults.standard.set(Array(restoredIDs), forKey: Self.restoredKey)
                    selection.remove(entry.id)
                    done += 1
                    run?.done = done
                } catch {
                    if Task.isCancelled { cancelled = true; break }
                    failures.append((entry.id, label(kind: entry.kind, date: entry.creationDate), error.localizedDescription))
                }
            }
        }

        var text = "Готово: \(done)."
        if cancelled { text = "Остановлено. Готово: \(done)." }
        if let stopReason { text += "\n" + stopReason }
        if !failures.isEmpty {
            text += "\nОшибок: \(failures.count)."
            text += "\n" + failures.prefix(5).map { "• \($0.name): \($0.message)" }.joined(separator: "\n")
            if failures.count > 5 { text += "\n…и ещё \(failures.count - 5)." }
        }
        if counter.total > 0 {
            let elapsed = max(Date().timeIntervalSince(started), 0.1)
            text += "\nПередано \(Format.bytes(counter.total)) за \(Format.duration(elapsed)), в среднем \(Format.speed(Double(counter.total) / elapsed))."
        }
        retryIDs = failures.map(\.id)
        report = Report(title: "LiveBridge", text: text, canRetry: !failures.isEmpty)
    }

    private func notify(_ text: String) {
        report = Report(title: "LiveBridge", text: text, canRetry: false)
    }
}
