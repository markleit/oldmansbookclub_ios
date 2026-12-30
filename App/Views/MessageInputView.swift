import SwiftUI
import PhotosUI
import AVFoundation
import UniformTypeIdentifiers

struct MessageInputView: View {
    @Binding var text: String
    @Binding var pendingImages: [UIImage]   // #201 — up to BookViewModel.maxPendingPhotos
    @Binding var pendingVideo: URL?
    /// #204 design v2 — the picked video is being made ready (0–1); Send waits for it.
    var videoProgress: Double? = nil
    var videoReady: Bool = true
    var isRecording: Bool
    var isUploading: Bool
    var isOffline: Bool = false
    var tapToTalk: Bool = false
    var onSend: () -> Void
    var onSendPhotos: () -> Void
    var onSendVideo: () -> Void
    var onToggleRecording: () -> Void
    var onStartRecording: () -> Void = {}
    var onStopRecording: () -> Void = {}
    var onShowSaved: () -> Void

    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var selectedVideoItem: PhotosPickerItem?
    @State private var showingCamera = false
    @State private var showingPhotoPicker = false
    @State private var showingVideoPicker = false
    @State private var pulsing = false
    @State private var elapsedSeconds = 0
    @State private var isPreparingMedia = false

    private var hasContent: Bool {
        !text.trimmingCharacters(in: .whitespaces).isEmpty || !pendingImages.isEmpty || pendingVideo != nil
    }

    private var photoRoomLeft: Int { BookViewModel.maxPendingPhotos - pendingImages.count }

    // Photos and a video never mix in one send: adding one kind replaces the other.
    private func addPhoto(_ image: UIImage) {
        pendingVideo = nil
        if pendingImages.count < BookViewModel.maxPendingPhotos { pendingImages.append(image) }
    }

    private func setVideo(_ url: URL) {
        pendingImages = []
        pendingVideo = url
    }

    var body: some View {
        let _ = Redraws.note("MessageInputView")
        VStack(spacing: 0) {
            Divider()

                // Recording indicator for press-and-hold — finger covers the mic button,
                // so surface a banner above the input row that's always visible
                if !tapToTalk && isRecording {
                    HStack(spacing: 16) {
                        ZStack {
                            Circle()
                                .fill(Color.red.opacity(0.12))
                                .frame(width: 80, height: 80)
                                .scaleEffect(pulsing ? 1.3 : 1.0)
                                .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: pulsing)
                            Image(systemName: "mic.fill")
                                .font(.system(size: 36, weight: .semibold))
                                .foregroundColor(.red)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(recordingDisplay)
                                .font(.system(size: 20, weight: .semibold).monospacedDigit())
                                .foregroundColor(.red)
                            Text("Release to send")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                // Media-preparation indicator — PhotosPicker's loadTransferable does a
                // file copy that can take several seconds for large videos. Show
                // explicit feedback so the UI doesn't appear frozen.
                if isPreparingMedia {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Preparing media…")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .transition(.opacity)
                }

                // Pending photo thumbnails (#201) — in send order, each removable.
                if !pendingImages.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(Array(pendingImages.enumerated()), id: \.offset) { index, image in
                                Image(uiImage: image)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 64, height: 64)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                    .accessibilityElement()
                                    .accessibilityLabel("Photo \(index + 1) of \(pendingImages.count)")
                                    .accessibilityIdentifier("pendingPhoto")
                                    .overlay(alignment: .topTrailing) {
                                        Button {
                                            pendingImages.remove(at: index)
                                        } label: {
                                            Image(systemName: "xmark.circle.fill")
                                                .foregroundStyle(.white, .black)
                                                .font(.title3)
                                        }
                                        .accessibilityLabel("Remove photo \(index + 1)")
                                        .accessibilityIdentifier("removePendingPhoto")
                                        .offset(x: 6, y: -6)
                                    }
                            }
                        }
                        .padding(.horizontal)
                        .padding(.top, 14)
                        .padding(.bottom, 2)
                    }
                }

                // Pending video thumbnail
                if let videoUrl = pendingVideo {
                    HStack {
                        VideoThumbnailView(url: videoUrl)
                            .accessibilityIdentifier("pendingVideo")
                            .frame(width: 64, height: 64)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .overlay {
                                Image(systemName: "play.circle.fill")
                                    .font(.system(size: 24))
                                    .foregroundStyle(.white, .black.opacity(0.5))
                            }
                            .overlay(alignment: .topTrailing) {
                                Button {
                                    pendingVideo = nil
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.white, .black)
                                        .font(.title3)
                                }
                                .offset(x: 6, y: -6)
                            }
                        Spacer()
                    }
                    .padding(.horizontal)
                    .padding(.top, 8)
                }

                HStack(alignment: .bottom, spacing: 8) {

                    // + menu: photo library, camera, saved messages
                    Menu {
                        Button {
                            showingPhotoPicker = true
                        } label: {
                            Label("Photos", systemImage: "photo.on.rectangle")
                        }
                        .disabled(photoRoomLeft == 0)
                        Button {
                            showingVideoPicker = true
                        } label: {
                            Label("Video", systemImage: "video")
                        }
                        Button {
                            showingCamera = true
                        } label: {
                            Label("Camera", systemImage: "camera")
                        }
                        Button {
                            onShowSaved()
                        } label: {
                            Label("Saved Messages", systemImage: "bookmark")
                        }
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 28))
                            .foregroundColor(.secondary)
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityIdentifier("attachmentMenuButton")

                    // Growing text input
                    GrowingTextEditor(text: $text, placeholder: "Message…") { image in
                        // #178 — screenshot → "Copy and Delete" → long-press → Paste lands here
                        // as a pending photo, exactly as if it had been picked with +.
                        addPhoto(image)
                    }

                    // Walkie-talkie / send button
                    if isUploading {
                        ProgressView()
                            .frame(width: 32, height: 32)
                    } else if pendingVideo != nil && !videoReady {
                        // Compressing the picked video: Send comes when it's ready.
                        ProgressView(value: videoProgress ?? 0)
                            .progressViewStyle(.circular)
                            .frame(width: 44, height: 44)
                            .accessibilityElement()
                            .accessibilityLabel("Preparing video")
                            .accessibilityIdentifier("preparingVideo")
                    } else if hasContent {
                        Button {
                            if pendingVideo != nil {
                                onSendVideo()
                            } else if !pendingImages.isEmpty {
                                onSendPhotos()   // also sends any typed text, first, as the caption
                            } else {
                                onSend()
                            }
                        } label: {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 28, weight: .semibold))
                                .foregroundColor(.accentColor)
                                .frame(width: 44, height: 44)
                        }
                        .accessibilityIdentifier("sendButton")
                    } else {
                        micButton
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
        }
        .animation(.spring(response: 0.25, dampingFraction: 0.85), value: isRecording)
        // #201 — up to 10 photos at once, numbered in the order they're tapped (= send order).
        .photosPicker(isPresented: $showingPhotoPicker, selection: $selectedPhotoItems,
                      maxSelectionCount: max(1, photoRoomLeft), selectionBehavior: .ordered,
                      matching: .images)
        .onChange(of: selectedPhotoItems) { items in
            guard !items.isEmpty else { return }
            Task {
                isPreparingMedia = true
                defer { isPreparingMedia = false }
                for item in items {   // sequential, to keep the picked order
                    if let data = try? await item.loadTransferable(type: Data.self),
                       let image = UIImage(data: data) {
                        addPhoto(image)
                    }
                }
                selectedPhotoItems = []
            }
        }
        .background {
            // A second picker on its own view: one video, as before.
            Color.clear
                .photosPicker(isPresented: $showingVideoPicker, selection: $selectedVideoItem, matching: .videos)
                .onChange(of: selectedVideoItem) { item in
                    guard let item else { return }
                    Task {
                        isPreparingMedia = true
                        defer { isPreparingMedia = false }
                        if let video = try? await item.loadTransferable(type: VideoTransferable.self) {
                            setVideo(video.url)
                        }
                        selectedVideoItem = nil
                    }
                }
        }
        .fullScreenCover(isPresented: $showingCamera) {
            CameraView { image in
                addPhoto(image)
                showingCamera = false
            } onCaptureVideo: { url in
                setVideo(url)
                showingCamera = false
            } onCancel: {
                showingCamera = false
            }
            .ignoresSafeArea()
        }
    }

    private var micIcon: some View {
        Image(systemName: "mic.fill")
            .font(.system(size: 28, weight: .semibold))
            .foregroundColor(isRecording ? .red : .accentColor)
            .frame(width: 44, height: 44)
            .overlay {
                if isRecording {
                    ZStack {
                        Circle()
                            .stroke(Color.red.opacity(0.5), lineWidth: 1.5)
                            .scaleEffect(pulsing ? 2.2 : 1.0)
                            .opacity(pulsing ? 0 : 0.6)
                            .animation(.easeOut(duration: 1.2).repeatForever(autoreverses: false), value: pulsing)
                        Circle()
                            .stroke(Color.red.opacity(0.5), lineWidth: 1.5)
                            .scaleEffect(pulsing ? 2.2 : 1.0)
                            .opacity(pulsing ? 0 : 0.6)
                            .animation(.easeOut(duration: 1.2).repeatForever(autoreverses: false).delay(0.45), value: pulsing)
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if isRecording {
                    Text(recordingDisplay)
                        .font(.system(size: 10, weight: .semibold))
                        .monospacedDigit()
                        .foregroundColor(.red)
                        .fixedSize()
                        .offset(y: 14)
                }
            }
    }

    @ViewBuilder
    private var micButton: some View {
        if tapToTalk {
            Button { onToggleRecording() } label: { micIcon }
                .accessibilityIdentifier("micButton")
                .task(id: isRecording) { await runPulseTimer() }
        } else {
            micIcon
                .contentShape(Rectangle())
                .accessibilityIdentifier("micButton")
                .onLongPressGesture(minimumDuration: 0, maximumDistance: 50, perform: {}) { isPressing in
                    if isPressing {
                        onStartRecording()
                    } else {
                        onStopRecording()
                    }
                }
                .task(id: isRecording) { await runPulseTimer() }
        }
    }

    private func runPulseTimer() async {
        elapsedSeconds = 0
        pulsing = false
        guard isRecording else { return }
        try? await Task.sleep(for: .milliseconds(50))
        guard !Task.isCancelled else { return }
        pulsing = true
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { break }
            elapsedSeconds += 1
            // Hard 15-min cap: auto-stop (which sends) so a voice message can't grow
            // unbounded. A countdown appears in the final 30s via recordingDisplay.
            if elapsedSeconds >= Self.maxRecordingSeconds {
                onStopRecording()
                break
            }
        }
    }

    static let maxRecordingSeconds = 900   // 15 minutes

    private func formatElapsed(_ seconds: Int) -> String {
        let h = seconds / 3600, m = (seconds % 3600) / 60, s = seconds % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    // Elapsed time normally; switches to a "Ns left" countdown in the final 30s.
    private var recordingDisplay: String {
        let remaining = Self.maxRecordingSeconds - elapsedSeconds
        return remaining <= 30 ? "\(max(remaining, 0))s left" : formatElapsed(elapsedSeconds)
    }
}

// MARK: - Growing TextEditor

struct GrowingTextEditor: View {
    @Binding var text: String
    let placeholder: String
    var onPasteImage: ((UIImage) -> Void)? = nil
    @State private var height: CGFloat = 36

    var body: some View {
        ZStack(alignment: .topLeading) {
            GrowingTextView(text: $text, height: $height, onPasteImage: onPasteImage)
                .frame(height: min(height, GrowingTextView.maxHeight))

            if text.isEmpty {
                Text(placeholder)
                    .font(.body)
                    .foregroundColor(Color(.placeholderText))
                    .padding(.leading, 12)
                    .padding(.top, 8)
                    .allowsHitTesting(false)
            }
        }
        .background(Color(.systemGray6))
        .clipShape(RoundedRectangle(cornerRadius: 18))
    }
}

struct GrowingTextView: UIViewRepresentable {
    static let maxHeight: CGFloat = 120

    @Binding var text: String
    @Binding var height: CGFloat
    var onPasteImage: ((UIImage) -> Void)? = nil

    func makeUIView(context: Context) -> UITextView {
        let tv = ImagePastingTextView()
        tv.onPasteImage = onPasteImage
        tv.font = UIFont.preferredFont(forTextStyle: .body)
        tv.textContainerInset = UIEdgeInsets(top: 8, left: 6, bottom: 8, right: 6)
        tv.textContainer.lineFragmentPadding = 0
        tv.isScrollEnabled = false
        tv.backgroundColor = .clear
        tv.delegate = context.coordinator
        tv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tv.accessibilityIdentifier = "messageTextField"
        return tv
    }

    func updateUIView(_ tv: UITextView, context: Context) {
        (tv as? ImagePastingTextView)?.onPasteImage = onPasteImage
        if tv.text != text { tv.text = text }
        recalcHeight(tv)
    }

    func recalcHeight(_ tv: UITextView) {
        let size = tv.sizeThatFits(CGSize(width: tv.frame.width > 0 ? tv.frame.width : UIScreen.main.bounds.width, height: .infinity))
        let newHeight = max(size.height, 44)
        // Once the content is taller than the visible cap, let the text view scroll so
        // the caret stays in view instead of growing past (and clipping under) the cap.
        let shouldScroll = newHeight > GrowingTextView.maxHeight
        if tv.isScrollEnabled != shouldScroll { tv.isScrollEnabled = shouldScroll }
        if abs(newHeight - height) > 0.5 {
            DispatchQueue.main.async { height = newHeight }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: GrowingTextView
        init(_ parent: GrowingTextView) { self.parent = parent }

        func textViewDidChange(_ tv: UITextView) {
            parent.text = tv.text
            parent.recalcHeight(tv)
        }
    }
}

// #178 — a plain UITextView only offers Paste for text. This one also offers it when the
// clipboard holds just an image (e.g. a screenshot copied from the markup editor) and hands the
// image off instead of inserting anything. Text still wins when both are present — copying
// from a web page puts text AND an image on the clipboard, and the user meant the text.
final class ImagePastingTextView: UITextView {
    var onPasteImage: ((UIImage) -> Void)?

    private var clipboardIsImageOnly: Bool {
        let pb = UIPasteboard.general
        return onPasteImage != nil && pb.hasImages && !pb.hasStrings && !pb.hasURLs
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), clipboardIsImageOnly { return true }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        // hasImages doesn't trigger the paste-permission prompt; reading .image does, and only
        // here, on an explicit Paste the user chose.
        if clipboardIsImageOnly, let image = UIPasteboard.general.image {
            onPasteImage?(image)
        } else {
            super.paste(sender)
        }
    }
}

// MARK: - Camera

struct CameraView: UIViewControllerRepresentable {
    var onCapture: (UIImage) -> Void
    var onCaptureVideo: (URL) -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = ["public.image", "public.movie"]
        picker.videoQuality = .typeHigh
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraView
        init(_ parent: CameraView) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage {
                parent.onCapture(image)
            } else if let url = info[.mediaURL] as? URL {
                parent.onCaptureVideo(url)
            } else {
                parent.onCancel()
            }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.onCancel()
        }
    }
}

// MARK: - Video Transferable

struct VideoTransferable: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { video in
            SentTransferredFile(video.url)
        } importing: { received in
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension("mp4")
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.copyItem(at: received.file, to: dest)
            return VideoTransferable(url: dest)
        }
    }
}

// MARK: - Video Thumbnail

struct VideoThumbnailView: View {
    let url: URL
    @State private var thumbnail: UIImage?

    var body: some View {
        Group {
            if let thumbnail {
                Image(uiImage: thumbnail)
                    .resizable()
                    .scaledToFill()
            } else {
                Color(.systemGray4)
            }
        }
        .task(id: url) { thumbnail = await VideoThumbnailView.warm(url: url) }
    }

    // Generate + cache the poster frame for a video URL. Shared by the view and the #94
    // background thumbnail prefetch. Two-tier cache first (avoids re-download on LazyVStack
    // recycle, survives launches via disk), else generate off the main thread and store.
    @discardableResult
    static func warm(url: URL) async -> UIImage? {
        if let cached = await ImageCache.shared.get(url) { return cached }
        let link = await MediaLinks.shared.usable(url)
        // copyCGImage is synchronous and blocks during remote video download; run detached.
        let image = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            let asset = AVAsset(url: link)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 480, height: 360)
            guard let cgImage = try? gen.copyCGImage(at: .zero, actualTime: nil) else { return nil }
            return UIImage(cgImage: cgImage)
        }.value
        if let image { ImageCache.shared[url] = image }
        return image
    }
}
