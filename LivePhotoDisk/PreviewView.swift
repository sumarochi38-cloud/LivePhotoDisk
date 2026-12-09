import AVKit
import Photos
import PhotosUI
import SwiftUI

/// Full-screen look at one item: Live Photos play on a long press, videos play inline.
struct PreviewView: View {
    @ObservedObject var model: AppModel
    let id: String
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var livePhoto: PHLivePhoto?
    @State private var player: AVPlayer?
    @State private var failed = false

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let player {
                    VideoPlayer(player: player)
                } else if let livePhoto {
                    LivePhotoRepresentable(livePhoto: livePhoto)
                } else if let image {
                    Image(uiImage: image).resizable().scaledToFit()
                } else if failed {
                    Text("Не удалось открыть предпросмотр.").foregroundStyle(.white)
                } else {
                    ProgressView().tint(.white)
                }
            }
            .navigationTitle(titleText)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("Закрыть") { dismiss() } }
            }
            .task { await load() }
            .onDisappear { player?.pause() }
        }
    }

    private var titleText: String {
        if let item = model.libraryItem(id) { return item.kind.title }
        if let entry = model.archiveEntry(id) { return entry.kind.title }
        return ""
    }

    private func load() async {
        let size = CGSize(width: 1600, height: 1600)
        if let item = model.libraryItem(id) {
            switch item.kind {
            case .live:
                let options = PHLivePhotoRequestOptions()
                options.deliveryMode = .highQualityFormat
                options.isNetworkAccessAllowed = true
                livePhoto = await withCheckedContinuation { continuation in
                    var finished = false
                    PHImageManager.default().requestLivePhoto(for: item.asset, targetSize: size, contentMode: .aspectFit, options: options) { result, info in
                        guard !finished else { return }
                        if (info?[PHImageResultIsDegradedKey] as? Bool) == true { return }
                        finished = true
                        continuation.resume(returning: result)
                    }
                }
            case .photo:
                let options = PHImageRequestOptions()
                options.deliveryMode = .highQualityFormat
                options.isNetworkAccessAllowed = true
                image = await withCheckedContinuation { continuation in
                    var finished = false
                    PHImageManager.default().requestImage(for: item.asset, targetSize: size, contentMode: .aspectFit, options: options) { result, info in
                        guard !finished else { return }
                        if (info?[PHImageResultIsDegradedKey] as? Bool) == true { return }
                        finished = true
                        continuation.resume(returning: result)
                    }
                }
            case .video:
                let options = PHVideoRequestOptions()
                options.isNetworkAccessAllowed = true
                options.deliveryMode = .automatic
                let asset: AVAsset? = await withCheckedContinuation { continuation in
                    PHImageManager.default().requestAVAsset(forVideo: item.asset, options: options) { avAsset, _, _ in
                        continuation.resume(returning: avAsset)
                    }
                }
                if let asset { player = AVPlayer(playerItem: AVPlayerItem(asset: asset)) }
            }
        } else if let entry = model.archiveEntry(id) {
            switch entry.kind {
            case .live:
                guard let paired = entry.pairedVideoURL else { break }
                livePhoto = await withCheckedContinuation { continuation in
                    var finished = false
                    PHLivePhoto.request(withResourceFileURLs: [entry.primaryURL, paired], placeholderImage: nil,
                                        targetSize: size, contentMode: .aspectFit) { result, info in
                        guard !finished else { return }
                        if (info[PHLivePhotoInfoIsDegradedKey] as? Bool) == true { return }
                        finished = true
                        continuation.resume(returning: result)
                    }
                }
            case .photo:
                image = UIImage(contentsOfFile: entry.primaryURL.path)
            case .video:
                player = AVPlayer(url: entry.primaryURL)
            }
        }
        failed = player == nil && livePhoto == nil && image == nil
    }
}

private struct LivePhotoRepresentable: UIViewRepresentable {
    let livePhoto: PHLivePhoto

    func makeUIView(context: Context) -> PHLivePhotoView {
        let view = PHLivePhotoView()
        view.contentMode = .scaleAspectFit
        view.livePhoto = livePhoto
        return view
    }

    func updateUIView(_ view: PHLivePhotoView, context: Context) {
        if view.livePhoto !== livePhoto { view.livePhoto = livePhoto }
    }
}
