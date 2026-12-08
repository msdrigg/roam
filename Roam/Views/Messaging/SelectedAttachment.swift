import SwiftUI
import UniformTypeIdentifiers
#if !os(watchOS)
import QuickLook
#endif

struct SelectedAttachment {
    let attachment: AttachmentUpload?
    let name: String
    let id: String
    let type: UTType
    let failure: String?
    let loading: Bool

    init(attachment: AttachmentUpload?, name: String, type: UTType, failure: String?, loading: Bool, id: String? = nil) {
        self.attachment = attachment
        self.name = name
        self.id = id ?? name
        self.type = type
        self.failure = failure
        self.loading = loading
    }

    func withAttachment(_ attachment: AttachmentUpload) -> Self {
        return Self(
            attachment: attachment,
            name: attachment.filename,
            type: attachment.utType,
            failure: self.failure,
            loading: false,
            id: self.id
        )
    }

    func withError(_ error: AttachmentError) -> Self {
        return Self(
            attachment: self.attachment,
            name: self.name,
            type: self.type,
            failure: error.errorDescription,
            loading: false,
            id: self.id
        )
    }

    var previewURL: URL? {
        failure == nil ? attachment?.dataURL : nil
    }
}

struct AttachmentPreviewView: View {
    let attachment: SelectedAttachment
    let delete: () -> Void
    let scrollToSelf: () -> Void

    @Environment(\.wrongAttempts) var wrongAttempts
    @Environment(\.layoutDirection) var layoutDirection

    @State private var shaking: Bool = false

    var body: some View {
        AttachmentView(attachment: attachment)
#if os(visionOS)
                .background(.gray.opacity(0.5))
#else
                .background(.secondary.opacity(0.3))
#endif
            .clipShape(RoundedRectangle(cornerRadius: 15))
            .overlay(alignment: .topTrailing) {
                Button(action: delete) {
                    Label("Delete", systemImage: "xmark.circle.fill")
                        .padding(.all, 2)
                }
                .background(.ultraThickMaterial)
                .clipShape(Circle())
                .buttonStyle(.plain)
                .buttonBorderShape(.circle)
                .labelStyle(.iconOnly)
                .offset(x: layoutDirection == .rightToLeft ? -8 : 8, y: -8)
            }
            .modifier(ShakeEffect(animatableData: shaking ? 1 : 0))
            .onChange(of: wrongAttempts?.attempts ?? 0) {
                if self.attachment.failure != nil || self.attachment.loading {
                    scrollToSelf()
                    withAnimation(Animation.easeInOut(duration: 0.4)) {
                        shaking.toggle()
                    }
                }
            }
    }
}

struct ShakeEffect: GeometryEffect {
    var animatableData: CGFloat
    func modifier(_ x: CGFloat) -> CGFloat {
        return 8 * sin(x * 3 * .pi)
    }
    func effectValue(size: CGSize) -> ProjectionTransform {
        let transform = ProjectionTransform(
            CGAffineTransform(
                translationX: modifier(animatableData),
                y: 0
            )
        )
        return transform
    }
}

struct TimeOverlayModifier: ViewModifier {
    let message: Message?

    func body(content: Content) -> some View {
        if let message, message.shownTime != nil {
            content
                .overlay(alignment: .bottomTrailing) {
                    MessageMetadataOverlay(message: message)
                        .foregroundStyle(Color.white)
                        .background(Capsule().fill(Color.black.opacity(0.3)).blur(radius: 8))
                        .shadow(color: .black, radius: 8)
                        .allowsHitTesting(false)
                }
        } else {
            content
        }
    }
}

struct AttachmentView: View {
    let attachment: SelectedAttachment
    let message: Message?
    private let sentAttachment: Message.SentAttachment?
    private let onDownloaded: ((Message.SentAttachment) -> Void)?

    @State private var resolvedAttachment: Message.SentAttachment?
    @State private var isDownloading: Bool = false
    @State private var downloadFailed: Bool = false
    @State private var isExporting: Bool = false
    @State private var previewUrl: URL?

    init(attachment: SelectedAttachment, message: Message? = nil) {
        self.attachment = attachment
        self.message = message
        self.sentAttachment = nil
        self.onDownloaded = nil
    }

    init(attachment: AttachmentUpload, message: Message? = nil) {
        let upload = AttachmentUpload(
            filename: attachment.filename,
            dataHash: attachment.dataHash,
            dataSize: attachment.dataSize,
            contentType: attachment.contentType,
            id: attachment.id
        )
        self.attachment = SelectedAttachment(
            attachment: upload,
            name: attachment.filename,
            type: upload.utType,
            failure: nil,
            loading: false
        )
        self.message = message
        self.sentAttachment = nil
        self.onDownloaded = nil
    }

    init(
        attachment: Message.SentAttachment,
        message: Message? = nil,
        onDownloaded: ((Message.SentAttachment) -> Void)? = nil
    ) {
        let upload = AttachmentUpload(
            filename: attachment.filename,
            dataHash: attachment.dataHash,
            dataSize: attachment.dataSize,
            contentType: attachment.mimetype,
            id: attachment.id
        )
        self.attachment = SelectedAttachment(
            attachment: attachment.isDownloadedLocally ? upload : nil,
            name: attachment.filename,
            type: upload.utType,
            failure: nil,
            loading: false,
            id: attachment.id
        )
        self.message = message
        self.sentAttachment = attachment
        self.onDownloaded = onDownloaded
    }

    private var effectiveSentAttachment: Message.SentAttachment? {
        resolvedAttachment ?? sentAttachment
    }

    private var needsDownload: Bool {
        guard let sent = effectiveSentAttachment, let message, message.fetchedBackend else {
            return false
        }
        return !sent.isDownloadedLocally
    }

    private var effectiveAttachment: SelectedAttachment {
        guard let sent = effectiveSentAttachment else {
            return attachment
        }
        let upload = AttachmentUpload(
            filename: sent.filename,
            dataHash: sent.dataHash,
            dataSize: sent.dataSize,
            contentType: sent.mimetype,
            id: sent.id
        )
        if sent.isDownloadedLocally {
            return SelectedAttachment(
                attachment: upload,
                name: sent.filename,
                type: upload.utType,
                failure: nil,
                loading: false,
                id: sent.id
            )
        }
        return SelectedAttachment(
            attachment: nil,
            name: sent.filename,
            type: upload.utType,
            failure: downloadFailed
                ? String(
                    localized: "Download failed. Tap to retry",
                    comment: "Error subtitle on an attachment that failed to download"
                ) : nil,
            loading: isDownloading,
            id: sent.id
        )
    }

    var documentImage: String {
        if needsDownload && !isDownloading && !downloadFailed {
            return "arrow.down.circle"
        }
        if effectiveAttachment.type.conforms(to: UTType.image) {
            return "photo"
        } else if effectiveAttachment.type.conforms(to: UTType.movie) {
            return "film"
        } else {
            return "document"
        }
    }

    var body: some View {
        let currentAttachment = effectiveAttachment
        Group {
            if let attachmentDocument = currentAttachment.attachment {
                bodyContent(for: currentAttachment)
#if !os(watchOS)
#if !os(macOS)
                    .contentShape([.contextMenuPreview, .dragPreview, .interaction], RoundedRectangle(cornerRadius: 15))
#else
                    .contentShape([.dragPreview, .interaction], RoundedRectangle(cornerRadius: 15))
#endif
                    .onTapGesture {
                        Log.userInteraction.notice("Clicking on document with path \(attachmentDocument.dataURL?.absoluteString ?? "--", privacy: .public)")
                        previewUrl = attachmentDocument.dataURL
                    }
                    .contextMenu {
                        Button(action: {
                            isExporting = true
                            Log.userInteraction.notice("Attempting to download \(attachmentDocument.filename, privacy: .public) with type utType \(attachmentDocument.utType, privacy: .public)")
                        }, label: {
                            Label(String(localized: "Save to files", comment: "Label on a button to download an attachment"), systemImage: "square.and.arrow.down")
                        })
#if !os(macOS)
                        if let dataUrl = currentAttachment.attachment?.dataURL, let data = try? Data(contentsOf: dataUrl), let image = UIImage(data: data) {
                            Button(action: {
                                Log.userInteraction.notice("Attempting to save to photos \(attachmentDocument.filename, privacy: .public) with type utType \(attachmentDocument.utType, privacy: .public)")
                                UIImageWriteToSavedPhotosAlbum(image, nil, nil, nil)
                            }, label: {
                                Label(String(localized: "Save to photos", comment: "Label on a button to download an attachment"), systemImage: "square.and.arrow.down")
                            })
                        }
#endif
                    }
                    .fileExporter(
                        isPresented: $isExporting,
                        document: attachmentDocument,
                        contentType: attachmentDocument.utType,
                        defaultFilename: attachmentDocument.filename
                    ) { result in
                        switch result {
                        case .success(let url):
                            Log.data.notice("File saved to: \(url)")
                        case .failure(let error):
                            Log.data.error("Error saving file: \(error.localizedDescription)")
                        }
                    }
#endif
            } else if needsDownload {
                bodyContent(for: currentAttachment)
                    .contentShape(RoundedRectangle(cornerRadius: 15))
                    .onTapGesture {
                        startDownload(openPreviewOnCompletion: true)
                    }
                    .task(id: "\(message?.id ?? "")-\(effectiveSentAttachment?.id ?? "")") {
                        await loadCachedOrAutoDownload()
                    }
            } else {
                bodyContent(for: currentAttachment)
            }
        }
#if !os(watchOS)
        .quickLookPreview($previewUrl)
#endif
    }

    private func loadCachedOrAutoDownload() async {
        guard let sent = effectiveSentAttachment, let message, message.fetchedBackend else {
            return
        }
        if let cached = await RoamDataHandler.shared.cachedDownloadedAttachment(
            messageId: message.id, attachmentId: sent.id)
        {
            resolvedAttachment = cached
            onDownloaded?(cached)
            return
        }
        if effectiveAttachment.type.conforms(to: .image) {
            await performDownload(openPreviewOnCompletion: false)
        }
    }

    private func startDownload(openPreviewOnCompletion: Bool) {
        guard !isDownloading else { return }
        Task {
            await performDownload(openPreviewOnCompletion: openPreviewOnCompletion)
        }
    }

    private func performDownload(openPreviewOnCompletion: Bool) async {
        guard !isDownloading, let sent = effectiveSentAttachment, let message else {
            return
        }
        isDownloading = true
        downloadFailed = false
        defer { isDownloading = false }

        do {
            let downloaded = try await RoamDataHandler.shared.ensureAttachmentDownloaded(
                messageId: message.id,
                attachment: sent
            )
            resolvedAttachment = downloaded
            onDownloaded?(downloaded)
#if !os(watchOS)
            if openPreviewOnCompletion, let url = downloaded.dataURL {
                previewUrl = url
            }
#endif
        } catch is CancellationError {
            return
        } catch {
            Log.backend.warning("Failed downloading attachment \(sent.id, privacy: .public): \(error, privacy: .public)")
            downloadFailed = true
        }
    }

    @ViewBuilder
    private func bodyContent(for currentAttachment: SelectedAttachment) -> some View {
        HStack {
            DataImageInset(url: currentAttachment.previewURL, maxSize: globalMaxThumbnailSize, fallback: {
                HStack {
                    FallibleImage(from: currentAttachment.previewURL, fallback: currentAttachment.loading ? "rays" : documentImage, maxSize: globalMaxThumbnailSize)
                        .font(.body)
                        .symbolEffect(.variableColor, isActive: currentAttachment.loading)
#if os(macOS)
                        .padding(.vertical, 12)
                        .padding(.horizontal, 4)
#else
                        .padding(.vertical, currentAttachment.loading ? 24 : 12)
                        .padding(.horizontal, 8)
#endif
                        .foregroundStyle(currentAttachment.failure != nil ? Color.red : .primary)
                        .frame(maxWidth: 48)

                    DocumentName(attachment: currentAttachment, isDownloadable: needsDownload)
                        .allowsHitTesting(false)
                }
                .padding(.vertical, 8)
                .padding(.horizontal, 12)
                .allowsHitTesting(false)
                .overlay(alignment: .bottomTrailing) {
                    if let message {
                        MessageMetadataOverlay(message: message)
                            .foregroundStyle(.secondary)
                            .allowsHitTesting(false)
                    }
                }
            }, imageModifier: {
                TimeOverlayModifier(message: message)
            })
        }
        .allowsHitTesting(true)
        .clipShape(RoundedRectangle(cornerRadius: 15))
    }
}

struct DocumentName: View {
    let attachment: SelectedAttachment
    var isDownloadable: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer()
            HStack(spacing: 0) {
                Text(attachment.name)
                    .font(.body.bold())
                    .truncationMode(.tail)
                    .lineLimit(2)
                    .frame(maxWidth: 240, alignment: .leading)
            }
            VStack(spacing: 0) {
                if let failure = attachment.failure {
                    Text(failure)
                        .lineLimit(2)
                        .frame(maxWidth: 240, alignment: .leading)
                        .foregroundColor(.red)
                        .font(.caption)
                } else if attachment.loading {
                    Text("Loading...")
                        .foregroundColor(.secondary)
                        .font(.caption)
                } else if isDownloadable {
                    Text(
                        "Tap to download",
                        comment: "Subtitle on a remote attachment before it has been downloaded"
                    )
                    .foregroundColor(.secondary)
                    .font(.caption)
                    .frame(maxWidth: 240, alignment: .leading)
                }
                if let file = attachment.attachment {
                    Text(file.description)
                        .foregroundColor(.secondary)
                        .font(.caption)
                        .frame(maxWidth: 240, alignment: .leading)
                }
            }
            Spacer()
        }
    }
}

#if os(visionOS)
    let globalAttachmentSize: CGFloat = 100
#elseif os(iOS)
    let globalAttachmentSize: CGFloat = 80
#else
    let globalAttachmentSize: CGFloat = 60
#endif

struct AttachmentRow: View {
    @Binding var attachments: [SelectedAttachment]
    @ScaledMetric var gridSize: CGFloat = globalAttachmentSize

    var body: some View {
        ScrollViewReader { scrollValue in
            ScrollView(.horizontal) {
                HStack(spacing: 12) {
                    ForEach(attachments, id: \.id) { attachment in
                        AttachmentPreviewView(
                            attachment: attachment,
                            delete: {
                                attachments = attachments.filter({a in a.id != attachment.id})
                            },
                            scrollToSelf: {
                                withAnimation(.easeInOut) {
                                    scrollValue.scrollTo(attachment.id)
                                }
                            }
                        )
                    }
                }
                .frame(height: gridSize)
                .padding(.horizontal, 8)
                .padding(.bottom, 12)
                .padding(.top, 16)
            }
            .scrollIndicators(.never)
        }
    }
}

struct DataImageInset<Fallback, IM>: View  where Fallback: View, IM: ViewModifier {
    let path: URL?
    let fallback: () -> Fallback
    let imageModifier: () -> IM
    let maxSize: CGFloat

    init(url: URL?, maxSize: CGFloat, @ViewBuilder fallback: @escaping () -> Fallback, imageModifier: @escaping () -> IM) {
        self.path = url
        self.imageModifier = imageModifier
        self.fallback = fallback
        self.maxSize = maxSize
    }

    @ViewBuilder
    var body: some View {
        if let path {
            CachedAsyncImage(path: path, maxSize: maxSize) { phase in
                switch phase {
                case .empty, .loading:
                    Image(systemName: "rays")
                        .enableResize()
                        .labelStyle(.iconOnly)
                        .symbolEffect(.variableColor)
                        .font(.body)
                        .modifier(imageModifier())
                case .failure:
                    fallback()
                case .success(let image):
                    image
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .background(
                            Color.white
                        )
                        .modifier(imageModifier())
                }
            }
            .id(path)
        } else {
            fallback()
        }
    }
}

#if DEBUG
import CryptoKit

func prepareAttachmentData(data: Data, filename: String) -> (hash: String, size: Int64) {
    let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
    try? data.write(to: fileURL)

    let hash = SHA256.hash(data: data).compactMap { String(format: "%02x", $0) }.joined()
    let size = Int64(data.count)

    return (hash: hash, size: size)
}

func attachmentUploadPreview(filename: String, data: Data, contentType: String, id: String) -> AttachmentUpload {
    let (hash, size) = prepareAttachmentData(data: data, filename: filename)

    return AttachmentUpload(
        filename: "a1", dataHash: hash, dataSize: size,
        contentType: "image/png", id: UUID().uuidString
    )
}

@MainActor
let previewAttachments = [
    SelectedAttachment(
        attachment: attachmentUploadPreview(
            filename: "a1", data: Data(fromAssetImage: "Netflix")!,
            contentType: "image/png", id: UUID().uuidString
        ),
        name: "a1", type: .png, failure: nil, loading: false
    ),
    SelectedAttachment(
        attachment: nil, name: "a6", type: .pdf,
        failure: "Image too large (10mb max)", loading: false
    ),
    SelectedAttachment(
        attachment: attachmentUploadPreview(
            filename: "a1.png", data: Data(fromAssetImage: "Netflix")!,
            contentType: "image/png", id: UUID().uuidString
        ),
        name: "a1.png", type: .png, failure: nil, loading: false
    ),
    SelectedAttachment(
        attachment: attachmentUploadPreview(
            filename: "a2.png", data: Data(fromAssetImage: "Hulu")!,
            contentType: "image/png", id: UUID().uuidString
        ),
        name: "a2.png", type: .png, failure: nil, loading: false
    ),
    SelectedAttachment(
        attachment: attachmentUploadPreview(
            filename: "a3", data: Data(fromAssetImage: "Hulu")!,
            contentType: "image/png", id: UUID().uuidString
        ),
        name: "a3", type: .png, failure: nil, loading: false
    ),
    SelectedAttachment(
        attachment: attachmentUploadPreview(
            filename: "a4", data: Data(hexString: "001223")!,
            contentType: "image/png", id: UUID().uuidString
        ),
        name: "a1", type: .png, failure: nil, loading: false
    ),
    SelectedAttachment(attachment: nil, name: "a5", type: .pdf, failure: nil, loading: true)
]
#Preview("Attachment Row") {
    @Previewable @State var attachments = previewAttachments
    AttachmentRow(attachments: $attachments)
}

#Preview("Attachment") {
    AttachmentPreviewView(
        attachment: previewAttachments[0],
        delete: {},
        scrollToSelf: {}
    )
}
#endif
