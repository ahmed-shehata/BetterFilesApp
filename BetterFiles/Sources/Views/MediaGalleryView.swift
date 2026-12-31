import AVFoundation
import AVKit
import SwiftUI

/// Opens the gallery at one item, with every photo and video in the folder.
struct GalleryLaunch: Identifiable {
    let id = UUID()
    let items: [FileItem]
    let start: URL
}

/// Full-screen, swipeable gallery of the photos and videos in a folder.
/// Photos zoom with pinch or double-tap; videos play inline. Items still in
/// iCloud download when you reach them.
struct MediaGalleryView: View {
    let items: [FileItem]

    @Environment(\.dismiss) private var dismiss
    @State private var current: URL
    @State private var chromeVisible = true

    init(items: [FileItem], start: URL) {
        self.items = items
        _current = State(initialValue: start)
    }

    private var currentIndex: Int { items.firstIndex { $0.url == current } ?? 0 }
    private var currentItem: FileItem? { items.first { $0.url == current } }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            TabView(selection: $current) {
                ForEach(items) { item in
                    GalleryPage(item: item, isCurrent: item.url == current) {
                        withAnimation(.easeInOut(duration: 0.2)) { chromeVisible.toggle() }
                    }
                    .tag(item.url)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()

            if chromeVisible {
                chrome.transition(.opacity)
            }
        }
        .statusBarHidden(!chromeVisible)
        .persistentSystemOverlays(chromeVisible ? .automatic : .hidden)
        .onAppear {
            // Let videos play sound even with the ring/silent switch on.
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: BackgroundKeeper.isPlaying ? .mixWithOthers : [])
            BackgroundKeeper.isGalleryOpen = true
        }
        .onDisappear {
            BackgroundKeeper.isGalleryOpen = false
            BackgroundKeeper.releaseAudio()
        }
    }

    private var chrome: some View {
        VStack {
            HStack(alignment: .center, spacing: 12) {
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .frame(width: 40, height: 40)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .accessibilityIdentifier("closeGallery")

                VStack(spacing: 2) {
                    Text(currentItem?.name ?? "")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("\(currentIndex + 1) of \(items.count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .padding(.horizontal, 12)
                .background(.ultraThinMaterial, in: Capsule())

                if let item = currentItem {
                    ShareLink(item: item.url) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.body.weight(.semibold))
                            .frame(width: 40, height: 40)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .disabled(!item.isAvailableLocally)
                } else {
                    Color.clear.frame(width: 40, height: 40)
                }
            }
            .foregroundStyle(.white)
            .environment(\.colorScheme, .dark)
            .padding(.horizontal)
            Spacer()
        }
    }
}

/// One page: waits for the file to be on the phone, then shows it.
private struct GalleryPage: View {
    let item: FileItem
    let isCurrent: Bool
    let onTap: () -> Void

    @State private var placeholder: UIImage?
    @State private var image: UIImage?
    @State private var videoReady = false
    @State private var downloading = false
    @State private var failure: String?

    var body: some View {
        ZStack {
            if let image {
                ZoomableImage(image: image, onSingleTap: onTap)
                    .ignoresSafeArea()
            } else if item.isVideo, videoReady {
                VideoPage(url: item.url, isCurrent: isCurrent)
            } else {
                if let placeholder {
                    Image(uiImage: placeholder)
                        .resizable()
                        .scaledToFit()
                        .blur(radius: image == nil && !item.isAvailableLocally ? 8 : 0)
                        .opacity(0.7)
                }
                VStack(spacing: 10) {
                    if let failure {
                        Image(systemName: "exclamationmark.triangle").font(.largeTitle)
                        Text(failure).font(.footnote).multilineTextAlignment(.center)
                    } else {
                        ProgressView().tint(.white)
                        if downloading {
                            Text("Downloading from iCloud…").font(.footnote)
                        }
                    }
                }
                .foregroundStyle(.white)
                .padding()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { if image == nil { onTap() } }
        .task { await prepare() }
    }

    private func prepare() async {
        guard image == nil, !videoReady else { return }
        placeholder = await Thumbnails.shared.image(for: item, side: 600, scale: 1)

        let url = item.url
        if !(await Task.detached { MediaFiles.isDownloaded(url) }.value) {
            downloading = true
            do {
                try await Task.detached { try FileService.startDownloading(url) }.value
            } catch {
                failure = "Couldn't download: \(error.localizedDescription)"
                return
            }
            // Wait until it's on the phone; stops if you swipe away.
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                if await Task.detached(operation: { MediaFiles.isDownloaded(url) }).value { break }
            }
            if Task.isCancelled { return }
            downloading = false
        }

        if item.isVideo {
            videoReady = true
        } else {
            let loaded = await Task.detached(priority: .userInitiated) {
                ImageLoader.load(url, maxPixels: 4096)
            }.value
            if let loaded {
                image = loaded
            } else {
                failure = "This image can't be shown."
            }
        }
    }
}

enum MediaFiles {
    /// True when the file's contents are on the phone (or it isn't a cloud file).
    static func isDownloaded(_ url: URL) -> Bool {
        var fresh = url
        fresh.removeAllCachedResourceValues()
        guard FileManager.default.fileExists(atPath: fresh.path),
              let values = try? fresh.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        else { return false }
        guard values.isUbiquitousItem == true else { return true }
        return values.ubiquitousItemDownloadingStatus == .current || values.ubiquitousItemDownloadingStatus == .downloaded
    }
}

/// Inline video player that pauses when you swipe to another item.
private struct VideoPage: View {
    let url: URL
    let isCurrent: Bool

    @State private var player: AVPlayer?

    var body: some View {
        VideoPlayer(player: player)
            .onAppear {
                if player == nil { player = AVPlayer(url: url) }
                if isCurrent { player?.play() }
            }
            .onChange(of: isCurrent) {
                if isCurrent { player?.play() } else { player?.pause() }
            }
            .onDisappear { player?.pause() }
    }
}

/// UIScrollView-based zoom: pinch, double-tap to zoom, centred when small.
private struct ZoomableImage: UIViewRepresentable {
    let image: UIImage
    let onSingleTap: () -> Void

    func makeUIView(context: Context) -> ZoomingScrollView {
        let view = ZoomingScrollView()
        view.onSingleTap = onSingleTap
        view.setImage(image)
        return view
    }

    func updateUIView(_ view: ZoomingScrollView, context: Context) {
        view.onSingleTap = onSingleTap
        if view.imageView.image !== image { view.setImage(image) }
    }
}

final class ZoomingScrollView: UIScrollView, UIScrollViewDelegate {
    let imageView = UIImageView()
    var onSingleTap: (() -> Void)?
    private var laidOutSize: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        minimumZoomScale = 1
        maximumZoomScale = 5
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        decelerationRate = .fast
        backgroundColor = .clear
        imageView.contentMode = .scaleAspectFit
        addSubview(imageView)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.require(toFail: doubleTap)
        addGestureRecognizer(singleTap)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setImage(_ image: UIImage) {
        imageView.image = image
        zoomScale = 1
        fitImage()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != laidOutSize {
            laidOutSize = bounds.size
            zoomScale = 1
            fitImage()
        }
        centerImage()
    }

    private func fitImage() {
        guard let size = imageView.image?.size, size.width > 0, size.height > 0,
              bounds.width > 0, bounds.height > 0 else { return }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        imageView.frame = CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale)
        contentSize = imageView.frame.size
        centerImage()
    }

    private func centerImage() {
        let x = max(0, (bounds.width - contentSize.width) / 2)
        let y = max(0, (bounds.height - contentSize.height) / 2)
        contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) { centerImage() }

    @objc private func handleSingleTap() { onSingleTap?() }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        if zoomScale > 1.01 {
            setZoomScale(1, animated: true)
        } else {
            let point = gesture.location(in: imageView)
            let scale: CGFloat = 2.5
            let size = CGSize(width: bounds.width / scale, height: bounds.height / scale)
            zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                            width: size.width, height: size.height), animated: true)
        }
    }
}
