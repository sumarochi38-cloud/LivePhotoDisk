import Photos
import SwiftUI
import UniformTypeIdentifiers

@main
struct LivePhotoDiskApp: App {
    var body: some Scene {
        WindowGroup { DiskView() }
    }
}

@MainActor
private struct DiskView: View {
    private enum Mode: String, CaseIterable, Identifiable {
        case backup = "На диск", restore = "В «Фото»"
        var id: Self { self }
    }

    @State private var mode: Mode = .backup
    @State private var items: [LibraryLivePhoto] = []
    @State private var entries: [ArchiveEntry] = []
    @State private var selection: Set<String> = []
    @State private var folder: URL?
    @State private var folderPicker = false
    @State private var busy = false
    @State private var archiveReady = false
    @State private var progress = ""
    @State private var message = ""
    @State private var showMessage = false
    @State private var photoStatus = PHAuthorizationStatus.notDetermined

    private var allowed: Bool { photoStatus == .authorized || photoStatus == .limited }
    private var backedUp: Set<String> { Set(entries.map(\.assetIdentifier)) }
    private var visibleIDs: [String] {
        if mode == .restore { return entries.map(\.id) }
        let saved = backedUp
        return items.filter { !saved.contains($0.id) }.map(\.id)
    }

    var body: some View {
        let savedIDs = backedUp
        NavigationStack {
            List {
                Section {
                    Picker("Режим", selection: $mode) {
                        ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .disabled(busy)
                    Button {
                        folderPicker = true
                    } label: {
                        Label(folder?.lastPathComponent ?? "Выбрать папку на диске", systemImage: "externaldrive")
                    }
                    .disabled(busy)
                    if let folder {
                        Text(folder.path(percentEncoded: false)).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(2).truncationMode(.middle)
                        Button("Перечитать копию") { scanArchive() }.disabled(busy)
                    }
                } footer: {
                    Text("При восстановлении выбери ту же папку, куда была сделана копия.")
                }

                Section {
                    Button(allowed ? "Обновить список из «Фото»" : "Разрешить доступ к «Фото»") {
                        Task { await loadLibrary() }
                    }
                    .disabled(busy)
                    if photoStatus == .limited {
                        Text("Доступ ограничен: в списке только разрешённые снимки. Это можно изменить в настройках iPhone.")
                            .font(.footnote)
                    }
                    if busy { ProgressView(progress) }
                }

                Section {
                    if mode == .backup {
                        if items.isEmpty { Text("Нет доступных Live Photos. Загрузите список из «Фото».").foregroundStyle(.secondary) }
                        ForEach(items) { item in
                            let archived = savedIDs.contains(item.id)
                            let label: String = archived ? "Уже в копии" : "Live Photo"
                            row(id: item.id, date: item.creationDate, label: label, locked: archived)
                        }
                    } else {
                        if entries.isEmpty { Text("В выбранной папке нет копий Live Photos.").foregroundStyle(.secondary) }
                        ForEach(entries) { entry in
                            row(id: entry.id, date: entry.creationDate, label: entry.photoURL.lastPathComponent)
                        }
                    }
                } header: {
                    HStack {
                        Text(mode == .backup ? "Live Photos на iPhone" : "Live Photos в копии")
                        Spacer()
                        Button(selection.isEmpty ? "Выбрать все" : "Снять выбор") {
                            if selection.isEmpty { selection = Set(visibleIDs) }
                            else { selection.removeAll() }
                        }
                        .buttonStyle(.borderless)
                        .disabled(busy || visibleIDs.isEmpty)
                    }
                } footer: {
                    if mode == .restore { Text("Повторное восстановление может создать дубликаты.") }
                }
            }
            .navigationTitle("Live Photo Disk")
            .safeAreaInset(edge: .bottom) {
                Button(mode == .backup ? "Скопировать: \(selection.count)" : "Восстановить: \(selection.count)") {
                    Task { await run() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(busy || selection.isEmpty || !archiveReady || !allowed)
                .frame(maxWidth: .infinity)
                .padding(8)
                .background(.regularMaterial)
            }
            .onChange(of: mode) { _, _ in selection.removeAll() }
            .fileImporter(isPresented: $folderPicker, allowedContentTypes: [.folder]) { result in
                do {
                    folder = try result.get()
                    scanArchive()
                } catch { notify(error.localizedDescription) }
            }
            .alert("Live Photo Disk", isPresented: $showMessage) {
                Button("OK", role: .cancel) {}
            } message: { Text(message) }
        }
    }

    private func row(id: String, date: Date?, label: String, locked: Bool = false) -> some View {
        Button {
            if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
        } label: {
            HStack {
                Image(systemName: locked ? "checkmark.shield" : selection.contains(id) ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(locked ? Color.secondary : Color.accentColor)
                VStack(alignment: .leading) {
                    if let date { Text(date.formatted(date: .abbreviated, time: .standard)) }
                    Text(label).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(busy || locked)
        .accessibilityAddTraits(selection.contains(id) ? .isSelected : [])
    }

    private func loadLibrary() async {
        guard !busy else { return }
        busy = true
        progress = "Открываем медиатеку…"
        defer { busy = false }
        photoStatus = await LivePhotoService.authorization()
        guard allowed else {
            items = []
            if mode == .backup { selection.removeAll() }
            notify("Нет доступа к медиатеке. Разреши доступ к «Фото» для Live Photo Disk в настройках iPhone.")
            return
        }
        if mode == .backup { selection.removeAll() }
        items = LivePhotoService.libraryItems()
    }

    private func scanArchive() {
        selection.removeAll()
        archiveReady = false
        entries = []
        guard let folder else { return }
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        do {
            entries = try LiveArchive(root: folder).entries()
            archiveReady = true
        } catch { notify("Не удалось прочитать папку. \(error.localizedDescription)") }
    }

    private func run() async {
        guard !busy, allowed, archiveReady, let folder, !selection.isEmpty else { return }
        busy = true
        defer { busy = false }
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        let archive = LiveArchive(root: folder)
        var succeeded = 0
        var failed = 0
        var firstError: String?
        func record(_ error: Error) {
            failed += 1
            if firstError == nil { firstError = error.localizedDescription }
        }
        if mode == .backup {
            // Re-read before writing; the disk might have been modified after it was selected.
            do { entries = try archive.entries() }
            catch {
                archiveReady = false
                notify("Не удалось прочитать папку. \(error.localizedDescription)")
                return
            }
            var saved = backedUp
            let selected = items.filter { selection.contains($0.id) && !saved.contains($0.id) }
            for (index, item) in selected.enumerated() {
                progress = "Копируем \(index + 1) из \(selected.count)…"
                do {
                    let entry = try await LivePhotoService.backup(item, to: archive)
                    entries.append(entry)
                    saved.insert(item.id)
                    selection.remove(item.id)
                    succeeded += 1
                } catch { record(error) }
            }
            selection.subtract(saved)
        } else {
            let selected = entries.filter { selection.contains($0.id) }
            for (index, entry) in selected.enumerated() {
                progress = "Восстанавливаем \(index + 1) из \(selected.count)…"
                do {
                    try await LivePhotoService.restore(entry)
                    selection.remove(entry.id)
                    succeeded += 1
                } catch { record(error) }
            }
        }
        let summary = "Готово: \(succeeded). Ошибок: \(failed)."
        notify(firstError.map { summary + "\nПервая ошибка: " + $0 } ?? summary)
    }

    private func notify(_ text: String) {
        message = text
        showMessage = true
    }
}
