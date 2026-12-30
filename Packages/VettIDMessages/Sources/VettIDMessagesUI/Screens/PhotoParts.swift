#if os(iOS)
import ImageIO
import PhotosUI
import SwiftUI
import UIKit
import VettIDData
import VettIDMedia
import VettIDMessages
import VettIDUI

/// What the photo parts of a conversation can ask for. Mirrors vettid-android `PhotoActions`.
public struct PhotoActions {
    public var onTakePhoto: @MainActor () -> Void = {}
    /// One reader per picked picture, read (into memory) and prepared one at a time.
    public var onPicked: @MainActor ([ConversationViewModel.PhotoSource]) -> Void = { _ in }
    /// A shot from the camera, encoded in memory.
    public var onShot: @MainActor (PhotoBytes) -> Void = { _ in }
    public var onCloseCamera: @MainActor () -> Void = {}
    public var onCaption: @MainActor (String) -> Void = { _ in }
    public var onSend: @MainActor () -> Void = {}
    public var onCancel: @MainActor () -> Void = {}
    public var onDismissProblem: @MainActor () -> Void = {}
    /// The viewer of a message's photo.
    public var onOpen: @MainActor (String) -> Void = { _ in }
    public var thumbnail: @MainActor (String) async -> [UInt8]? = { _ in nil }
    /// The system's photo picker opened over the chat or closed: while it is open the chat is not seen.
    public var onPicking: @MainActor (Bool) -> Void = { _ in }

    public init() {}
}

/// The composer's photo button (ANDROID-PLAN "Photo attachments", "Choosing a photo"): "Take a photo" (the app's own
/// camera) or "Choose photos" (the system's Photos picker, at most 10, images only: it runs outside the app, which asks
/// for no photo-library permission and receives only what the member picks, IOS-PLAN §4). The picked pictures are read
/// into memory only. Mirrors vettid-android `PhotoButton`.
struct PhotoButton: View {
    @Environment(\.vettIDColors) private var colors
    let enabled: Bool
    let actions: PhotoActions
    @Environment(\.vettIDCovered) private var covered
    @State private var picking = false
    @State private var picked: [PhotosPickerItem] = []
    /// What the conversation was last told: the change and the disappearing both report, once for each state.
    @State private var told = false

    var body: some View {
        Menu {
            Button(action: actions.onTakePhoto) { Label(MessagesStrings.photoTake, systemImage: VettIDSymbol.photoCamera.rawValue) }
            Button { picking = true } label: { Label(MessagesStrings.photoChoose, systemImage: VettIDSymbol.image.rawValue) }
                .accessibilityIdentifier("photo_choose")
        } label: {
            VettIDSymbol.image.image.scaledIcon(size: 20).foregroundStyle(colors.onSurfaceVariant)
                .frame(width: Spacing.touchTarget, height: Spacing.touchTarget)
        }
        .disabled(!enabled)
        .accessibilityLabel(MessagesStrings.photoAdd)
        .accessibilityIdentifier("photo")
        .photosPicker(
            isPresented: uncovered($picking, covered: covered), selection: $picked,
            maxSelectionCount: PhotoDraft.maxPhotos, matching: .images,
            // The picture as the library holds it (HEIC included, which ImageIO reads): no transcoded copy is made for the
            // app (chosen; not in the spec).
            preferredItemEncoding: .current
        )
        .closesWhenCovered { picking = false }
        .onChange(of: picking) { _, now in tell(now) }
        .onDisappear {
            picking = false
            tell(false)
        }
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            picked = []
            actions.onPicked(items.map(PickedPhotos.reader))
        }
    }
}

extension PhotoButton {
    /// Tells the conversation that the picker is open or closed, once for each state.
    fileprivate func tell(_ now: Bool) {
        guard told != now else { return }
        told = now
        actions.onPicking(now)
    }
}

/// Reading a picked picture into memory: the picker's data, never a file of the app's. One over
/// ``PhotoLimits/sourceMaxBytes`` is "too large to send". The bound is checked once the data is in memory (chosen; not in
/// the spec): a bounded read would need a file representation, which iOS hands over as a copy in the app's own temporary
/// directory, and the plan wants no copy of a picture on disk.
enum PickedPhotos {
    static func reader(_ item: PhotosPickerItem) -> ConversationViewModel.PhotoSource {
        {
            guard let data = try? await item.loadTransferable(type: Data.self) else { return nil }
            guard data.count <= PhotoLimits.sourceMaxBytes else { throw PhotoError(.tooLarge) }
            return PhotoBytes([UInt8](data))
        }
    }
}

/// What a screen reader says for a photo message: "Photo you sent" or "Photo from {name}", then the caption and the
/// state, each only when there is one ("Photo you sent. Delivered", never "Photo you sent. . Delivered"). Mirrors
/// vettid-android `photoLabel`.
func photoLabel(_ head: String, _ caption: String?, _ status: String?) -> String {
    [head, caption, status].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        .joined(separator: ". ")
}

/// The bubble's line in words, with the connection's [name] where it says it.
func photoStatusText(_ s: PhotoStatus, _ name: String) -> String {
    switch s.text {
    case .peerNoPhotos: MessagesStrings.photoPeerNoPhotos(name)
    case .inRate: MessagesStrings.photoInRate(name)
    case .inWithdrawn: MessagesStrings.photoInWithdrawn(name)
    default: plainStatusText(s.text)
    }
}

/// The lines that name nobody.
private func plainStatusText(_ t: PhotoStatus.Text) -> String {
    let texts: [PhotoStatus.Text: String] = [
        .sending: MessagesStrings.photoSending, .notConfirmed: MessagesStrings.statusNotConfirmed,
        .delivered: MessagesStrings.photoDelivered,
        .receiving: MessagesStrings.photoReceiving, .notSentBubble: MessagesStrings.photoNotSentBubble,
        .unconfirmed: MessagesStrings.photoUnconfirmed, .notDelivered: MessagesStrings.photoNotDelivered,
        .inFull: MessagesStrings.photoInFull, .inType: MessagesStrings.photoInType, .inNever: MessagesStrings.photoInNever,
    ]
    return texts[t] ?? ""
}

/// A problem with a photo in the plan's words.
func photoProblemText(_ p: PhotoProblem) -> String {
    switch p {
    case .tooLarge: MessagesStrings.photoTooLarge
    case .unsupported: MessagesStrings.photoUnsupported
    case .unreadable: MessagesStrings.photoUnreadable
    case .mailboxFull: MessagesStrings.photoMailboxFull
    case .vaultFull: MessagesStrings.photoVaultFull
    case .noAnswer: MessagesStrings.photoNoAnswer
    case .notSent: MessagesStrings.photoNotSent
    }
}

/// Decoded pictures for showing, from memory, off the main actor: every received photo and thumbnail through
/// ``Photos/decodeReceived(_:targetLongEdge:maxSide:maxPixels:)`` (sniffed, bounded, first frame only).
enum PhotoImages {
    static func thumbnail(_ bytes: [UInt8]) async -> UIImage? {
        await Task.detached { (try? Photos.decodeThumbnail(bytes)).map { UIImage(cgImage: $0) } }.value
    }

    static func received(_ bytes: [UInt8], edge: Int) async -> UIImage? {
        await Task.detached { (try? Photos.decodeReceived(bytes, targetLongEdge: edge)).map { UIImage(cgImage: $0) } }.value
    }

    /// The member's own shot, for "Retake" or "Use photo": decoded with its orientation, to the screen's size, and a front
    /// shot mirrored as it was previewed (``PhotoBytes/mirrored``), as it is then prepared and sent.
    static func shot(_ held: PhotoBytes, edge: Int) async -> UIImage? {
        await Task.detached {
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            let thumb = [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: edge,
            ] as CFDictionary
            let image = held.withBytes { bytes in
                CGImageSourceCreateWithData(Data(bytes) as CFData, options).flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, thumb) }
            }
            guard let image else { return nil }
            return UIImage(cgImage: held.mirrored ? ((try? Photos.mirror(image)) ?? image) : image)
        }.value
    }
}

/// A photo message (ANDROID-PLAN "The bubble"): the thumbnail (from memory, or fetched as it is shown), decoded only
/// after the type and the header's bounds (1,024 a side) are checked; a neutral placeholder sized from the claimed
/// `width` and `height`, clamped, until then; the caption under it; the state. Mirrors vettid-android `PhotoBubble`.
struct PhotoBubble: View {
    @Environment(\.vettIDColors) private var colors
    let message: MessageInfo
    let name: String
    let generation: Int
    let reach: ConnectionReach
    let actions: PhotoActions
    let onDelete: @MainActor () -> Void
    @State private var thumb: UIImage?

    static let width: CGFloat = 240
    static let minRatio: CGFloat = 0.5
    static let maxRatio: CGFloat = 2

    /// The placeholder's width over height: the sender's claim within 1–8,192 a side, clamped; square otherwise.
    static func ratio(_ a: AttachmentInfo) -> CGFloat {
        let side = 1...PhotoLimits.viewMaxSide
        guard side.contains(a.width), side.contains(a.height) else { return 1 }
        return min(max(CGFloat(a.width) / CGFloat(a.height), minRatio), maxRatio)
    }

    /// The caption as the bubble shows it (§10.8): cleaned, each line isolated; "" when nothing shows.
    private var caption: String { AuthContext.bubble(message.text) }

    /// The line under the bubble, as the bubble shows it (and says it aloud) for the connection's [reach].
    static func statusLine(_ message: MessageInfo, name: String, reach: ConnectionReach) -> (status: PhotoStatus, text: String)? {
        guard let a = message.attachment, let status = PhotoStatus.of(a, outgoing: message.outgoing, reach: reach) else { return nil }
        return (status, photoStatusText(status, name))
    }

    /// What the picture says aloud: who, the caption and the line under it (the visible line is hidden from the accessibility tree).
    static func pictureLabel(_ message: MessageInfo, name: String, reach: ConnectionReach) -> String {
        let head = message.outgoing ? MessagesStrings.photoCdOut : MessagesStrings.photoCdIn(name)
        let text = statusLine(message, name: name, reach: reach)?.text
        return photoLabel(head, AccountNames.cleanedMessage(message.text), text)
    }

    var body: some View {
        if let a = message.attachment {
            let line = Self.statusLine(message, name: name, reach: reach)
            let status = line?.status
            let statusText = line?.text
            VStack(alignment: message.outgoing ? .trailing : .leading, spacing: Spacing.xxs) {
                picture(a)
                if !caption.isEmpty {
                    Text(caption).vettIDFont(.bodyLarge).accessibilityHidden(true)
                }
                if let statusText {
                    Text(statusText).vettIDFont(.labelSmall)
                        .foregroundStyle(status?.failed == true ? colors.error : colors.onSurfaceVariant)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, alignment: message.outgoing ? .trailing : .leading)
            .padding(.horizontal, Spacing.gutter)
            .padding(.vertical, Spacing.xxs)
            .contextMenu { Button(MessagesStrings.deleteConfirm, role: .destructive, action: onDelete) }
            // The thumbnail is read again after a clear (or not at all), and when the state changes.
            .task(id: "\(message.messageID)|\(a.state.rawValue)|\(generation)") { await load() }
        }
    }

    private func picture(_ a: AttachmentInfo) -> some View {
        Button { actions.onOpen(message.messageID) } label: {
            ZStack {
                colors.surfaceContainerHighest.color
                if let thumb {
                    Image(uiImage: thumb).resizable().scaledToFill()
                } else {
                    VettIDSymbol.image.image.scaledIcon(size: 28).foregroundStyle(colors.onSurfaceVariant)
                }
            }
            .frame(width: Self.width, height: Self.width / Self.ratio(a))
            .clipShape(RoundedRectangle(cornerRadius: Spacing.m))
        }
        .buttonStyle(.plain)
        .disabled(!a.viewable)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.pictureLabel(message, name: name, reach: reach))
        .accessibilityAddTraits(a.viewable ? .isButton : [])
        .accessibilityIdentifier("photo_\(message.messageID)")
        .accessibilityValue(thumb == nil ? "" : "shown")
    }

    private func load() async {
        thumb = nil // after a clear the old thumbnail goes first
        guard let bytes = await actions.thumbnail(message.messageID), !Task.isCancelled else { return }
        let image = await PhotoImages.thumbnail(bytes)
        // A newer load (a clear, a new state) cancelled this one: what it read is not shown.
        guard !Task.isCancelled else { return }
        thumb = image
    }
}
#endif
