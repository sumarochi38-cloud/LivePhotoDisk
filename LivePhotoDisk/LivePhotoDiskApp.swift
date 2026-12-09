import Photos
import SwiftUI
import UniformTypeIdentifiers

@main
struct LiveBridgeApp: App {
    var body: some Scene {
        WindowGroup { RootView() }
    }
}

private struct RootView: View {
    @StateObject private var model = AppModel()
    @State private var folderPicker = false

    private let columns = [GridItem(.adaptive(minimum: 96), spacing: 2)]

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    Section {
                        if model.sections.isEmpty {
                            Text(emptyText)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 40)
                                .padding(.horizontal)
                        }
                        ForEach(model.sections) { section in
                            Section {
                                LazyVGrid(columns: columns, spacing: 2) {
                                    ForEach(section.tiles) { tile in
                                        TileView(model: model, tile: tile)
                                    }
                                }
                            } header: {
                                MonthHeader(model: model, section: section)
                            }
                        }
                    } header: {
                        ControlsView(model: model, folderPicker: $folderPicker)
                    }
                }
            }
            .navigationTitle("LiveBridge by Snezh")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) { BottomBar(model: model) }
            .task { await model.requestAccess() }
            .fileImporter(isPresented: $folderPicker, allowedContentTypes: [.folder]) { result in
                switch result {
                case .success(let url): Task { await model.setFolder(url) }
                case .failure(let error): model.report = Report(title: "LiveBridge", text: error.localizedDescription, canRetry: false)
                }
            }
            .sheet(item: $model.preview) { target in
                PreviewView(model: model, id: target.id)
            }
            .alert(item: $model.report) { report in
                if report.canRetry {
                    return Alert(title: Text(report.title), message: Text(report.text),
                                 primaryButton: .default(Text("Повторить неудавшиеся")) { model.retryFailed() },
                                 secondaryButton: .cancel(Text("Закрыть")))
                }
                return Alert(title: Text(report.title), message: Text(report.text), dismissButton: .default(Text("OK")))
            }
        }
    }

    private var emptyText: String {
        if model.isLoading { return "Загрузка…" }
        if !model.allowed { return "Нет доступа к «Фото». Разреши его в настройках iPhone." }
        if model.mode == .restore {
            return model.folder == nil ? "Выбери папку на диске, в которую ты копировал(а) раньше." : "В выбранной папке нет копий."
        }
        return "Нет подходящих элементов."
    }
}

private struct ControlsView: View {
    @ObservedObject var model: AppModel
    @Binding var folderPicker: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Режим", selection: $model.mode) {
                ForEach(AppModel.Mode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(model.isRunning)

            Button { folderPicker = true } label: {
                Label(model.folder?.lastPathComponent ?? "Выбрать папку на диске", systemImage: "externaldrive")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .disabled(model.isRunning)
            if let folder = model.folder {
                Text(folder.path(percentEncoded: false))
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }

            if model.mode == .backup {
                Menu {
                    ForEach(model.albums) { album in
                        Button(album.title) { Task { await model.selectAlbum(album.id) } }
                    }
                } label: {
                    Label(model.albums.first { $0.id == model.albumID }?.title ?? "Вся медиатека", systemImage: "photo.on.rectangle")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .disabled(model.isRunning || model.albums.isEmpty)
            }

            Picker("Тип", selection: $model.filter) {
                ForEach(MediaFilter.allCases) { filter in
                    Text(title(for: filter)).tag(filter)
                }
            }
            .pickerStyle(.segmented)

            HStack {
                Text("Показано: \(model.visibleCount)").font(.footnote).foregroundStyle(.secondary)
                Spacer()
                Button("Выбрать все") { model.selectAllVisible() }
                    .disabled(model.isRunning || model.visibleCount == 0)
                Button("Снять") { model.clearSelection() }
                    .disabled(model.isRunning || model.selection.isEmpty)
                if model.mode == .restore {
                    Button("Обновить") { Task { await model.scanArchive() } }
                        .disabled(model.isRunning || model.folder == nil)
                }
            }
            .font(.footnote)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func title(for filter: MediaFilter) -> String {
        guard let kind = filter.kind else { return filter.rawValue }
        return "\(filter.rawValue) \(model.kindCounts[kind] ?? 0)"
    }
}

private struct MonthHeader: View {
    @ObservedObject var model: AppModel
    let section: MonthSection

    var body: some View {
        HStack {
            Text(section.title).font(.subheadline.weight(.semibold))
            Text("\(section.tiles.count)").font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button(model.isMonthFullySelected(section) ? "Снять месяц" : "Выбрать месяц") {
                model.toggleMonth(section)
            }
            .font(.footnote)
            .disabled(model.isRunning)
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
        .background(.regularMaterial)
    }
}

private struct TileView: View {
    @ObservedObject var model: AppModel
    let tile: Tile
    @State private var image: UIImage?

    var body: some View {
        let selected = model.selection.contains(tile.id)
        Color.secondary.opacity(0.15)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                }
            }
            .clipped()
            .overlay(alignment: .bottomLeading) { kindBadge }
            .overlay(alignment: .topLeading) {
                if let badge = tile.badge {
                    Text(badge).font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(.black.opacity(0.6)).foregroundStyle(.white)
                        .clipShape(Capsule()).padding(4)
                }
            }
            .overlay(alignment: .topTrailing) {
                if !tile.blocked {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .symbolRenderingMode(selected ? .multicolor : .monochrome)
                        .foregroundStyle(selected ? Color.accentColor : Color.white)
                        .shadow(radius: 2)
                        .padding(4)
                }
            }
            .overlay { if selected { Color.accentColor.opacity(0.25) } }
            .opacity(tile.blocked ? 0.45 : 1)
            .contentShape(Rectangle())
            .onTapGesture { model.toggle(tile) }
            .onLongPressGesture(minimumDuration: 0.35) { model.preview = PreviewTarget(id: tile.id) }
            .accessibilityLabel(Text("\(tile.kind.title), \(tile.badge ?? "")"))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .task(id: tile.id) {
                image = await model.thumbnail(for: tile.id, side: 120)
            }
    }

    @ViewBuilder
    private var kindBadge: some View {
        switch tile.kind {
        case .live:
            Image(systemName: "livephoto").font(.caption2).foregroundStyle(.white).shadow(radius: 2).padding(4)
        case .video:
            HStack(spacing: 3) {
                Image(systemName: "video.fill")
                if tile.duration > 0 { Text(Format.clock(tile.duration)) }
            }
            .font(.system(size: 10, weight: .semibold)).foregroundStyle(.white).shadow(radius: 2).padding(4)
        case .photo:
            EmptyView()
        }
    }
}

private struct BottomBar: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 8) {
            if let run = model.run {
                VStack(alignment: .leading, spacing: 4) {
                    Text(run.title).font(.subheadline.weight(.semibold))
                    Text(run.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    ProgressView(value: run.fraction)
                    HStack {
                        Text(progressText(run))
                        Spacer()
                        if run.speed > 0 { Text(Format.speed(run.speed)) }
                    }
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    if let remaining = run.remaining {
                        Text("Осталось примерно \(Format.duration(remaining))").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button(role: .destructive) { model.cancel() } label: {
                    Text(run.cancelling ? "Останавливаем…" : "Отмена").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(run.cancelling)
            } else {
                if let summary = model.summary {
                    Text(summary).font(.subheadline.weight(.medium))
                }
                if model.folder == nil {
                    Text("Сначала выбери папку на диске").font(.caption).foregroundStyle(.secondary)
                }
                Button {
                    model.start()
                } label: {
                    Text(model.mode == .backup ? "Скопировать на диск" : "Восстановить в «Фото»")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!model.canStart)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(.regularMaterial)
    }

    private func progressText(_ run: RunState) -> String {
        if run.totalBytes > 0 {
            return "\(Format.bytes(run.bytes)) из \(Format.bytes(run.totalBytes))"
        }
        return "\(Format.bytes(run.bytes))"
    }
}
