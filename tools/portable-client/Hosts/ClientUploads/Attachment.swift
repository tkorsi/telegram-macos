import Foundation
import ImageDecodeIsolated
import PlatformServices
import Postbox
import TelegramCore

public struct Attachment {
    public let id: Int64
    public let name: String
    public let bytes: Int64
    public let photo: PixelDimensions?
    var attribute: TelegramMediaFileAttribute?
    var thumbnail: (resource: LocalFileMediaResource, dimensions: PixelDimensions)?

    public var preview: PixelDimensions? { photo ?? (restriction == .banSendVideos ? thumbnail?.dimensions : nil) }
    public var restriction: TelegramChatBannedRightsFlags {
        switch attribute {
        case .Video: return .banSendVideos
        case .Audio: return .banSendMusic
        default: return photo == nil ? .banSendFiles : .banSendPhotos
        }
    }
    var resources: [LocalFileMediaResource] { [resource, thumbnail?.resource].compactMap { $0 } }
    public var resource: LocalFileMediaResource { LocalFileMediaResource(fileId: id, size: bytes) }

    public var media: Media {
        if let photo {
            let picture = TelegramMediaImageRepresentation(dimensions: photo, resource: resource, progressiveSizes: [], immediateThumbnailData: nil)
            return TelegramMediaImage(imageId: MediaId(namespace: Namespaces.Media.LocalImage, id: id), representations: [picture], immediateThumbnailData: nil, reference: nil, partialReference: nil, flags: [])
        }
        let previews = thumbnail.map { [TelegramMediaImageRepresentation(dimensions: $0.dimensions, resource: $0.resource, progressiveSizes: [], immediateThumbnailData: nil)] } ?? []
        let attributes: [TelegramMediaFileAttribute] = [.FileName(fileName: name), attribute].compactMap { $0 }
        return TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.LocalFile, id: id), partialReference: nil, resource: resource, previewRepresentations: previews, videoThumbnails: [], immediateThumbnailData: nil,
                                 mimeType: Self.mimeType(name), size: bytes, attributes: attributes, alternativeRepresentations: [])
    }

    static func mimeType(_ name: String) -> String { types[URL(fileURLWithPath: name).pathExtension.lowercased()] ?? "application/octet-stream" }

    private static let types = [
        "jpg": "image/jpeg", "jpeg": "image/jpeg", "png": "image/png", "webp": "image/webp", "gif": "image/gif", "heic": "image/heic", "bmp": "image/bmp", "tif": "image/tiff", "tiff": "image/tiff", "svg": "image/svg+xml",
        "mp4": "video/mp4", "mov": "video/quicktime", "webm": "video/webm", "mkv": "video/x-matroska", "mp3": "audio/mpeg", "m4a": "audio/mp4", "ogg": "audio/ogg", "flac": "audio/flac", "wav": "audio/x-wav",
        "txt": "text/plain", "csv": "text/csv", "html": "text/html", "json": "application/json", "pdf": "application/pdf", "zip": "application/zip", "rtf": "application/rtf",
        "docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document", "xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        "pptx": "application/vnd.openxmlformats-officedocument.presentationml.presentation",
    ]
}

struct AttachmentMaker {
    static let pictures: Set<String> = ["jpg", "jpeg", "png", "webp"]
    static let pasted = "image.png"

    let box: MediaBox
    let photos: ImageDecodeIsolatedClient
    let files: () -> PlatformMediaFiles
    let folder: URL

    func copy(_ id: Int64) -> URL { folder.appendingPathComponent(String(id)) }

    func make(_ picture: Data?, id: Int64, limit: Int64) -> Result<Attachment, Attachments.Refusal> {
        guard let picture, !picture.isEmpty else { return .failure(.unreadable(Self.pasted)) }
        let file = folder.appendingPathComponent("pasted-\(id)", isDirectory: true).appendingPathComponent(Self.pasted)
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try picture.write(to: file)
        } catch {
            drop(file)
            return .failure(.failed(error.localizedDescription))
        }
        let result = make(file, id: id, asPhoto: true, limit: limit)
        if case .failure(.notAPhoto) = result { return result }
        drop(file)
        return result
    }

    func drop(_ pasted: URL) {
        let holder = pasted.deletingLastPathComponent()
        if holder.deletingLastPathComponent().path == folder.path { try? FileManager.default.removeItem(at: holder) }
    }

    func make(_ file: URL, id: Int64, asPhoto: Bool, limit: Int64) -> Result<Attachment, Attachments.Refusal> {
        let name = file.lastPathComponent, source = file.followingLinks
        guard let size = Self.size(source), size > 0, FileManager.default.isReadableFile(atPath: source.path) else { return .failure(.unreadable(name)) }
        if asPhoto, Self.pictures.contains(file.pathExtension.lowercased()) {
            guard size <= ImageDecodeRequest.maximumInputBytes else { return .failure(.notAPhoto(file)) }
            guard let data = try? Data(contentsOf: source) else { return .failure(.unreadable(name)) }
            do {
                let photo = try photos.photo(data)
                return stored(id, limit) { try photo.jpeg.write(to: $0) }.map { Attachment(id: id, name: name, bytes: $0, photo: PixelDimensions(width: Int32(photo.width), height: Int32(photo.height))) }
            } catch IsolatedServiceError.rejected(.unsupportedInput) {
            } catch { return .failure(.notAPhoto(file)) }
        }
        guard size <= limit else { return .failure(.tooLarge(limit)) }
        return stored(id, limit) { try FileManager.default.copyItem(at: source, to: $0) }.map { bytes in
            var made = Attachment(id: id, name: name, bytes: bytes, photo: nil)
            let type = Attachment.mimeType(name), files = files(), path = copy(id).path, edge = 320
            if asPhoto, type == "video/mp4" {
                guard let video = files.video(path: path), let frame = files.firstFrame(path: path, maximumSize: CGSize(width: edge, height: edge)),
                      let jpeg = Platform.current.jpegData(frame.storage, quality: 0.8), let small = thumbnail(id, jpeg, frame.width, frame.height) else { return made }
                let size = PixelDimensions(width: Int32(video.size.width), height: Int32(video.size.height))
                (made.thumbnail, made.attribute) = (small, .Video(duration: video.duration, size: size, flags: video.supportsStreaming ? [.supportsStreaming] : [], preloadSize: nil, coverTime: nil, videoCodec: "h264"))
            } else if type.hasPrefix("audio/") {
                let song = files.audio(path: path)
                made.attribute = .Audio(isVoice: false, duration: Int(song.duration), title: song.title, performer: song.performer, waveform: nil)
                if let cover = files.artwork(path: path), let small = try? photos.photo(cover, maximumEdge: edge) { made.thumbnail = thumbnail(id, small.jpeg, small.width, small.height) }
            }
            return made
        }
    }

    private func thumbnail(_ id: Int64, _ jpeg: Data, _ width: Int, _ height: Int) -> (LocalFileMediaResource, PixelDimensions)? {
        guard case let .success(count) = stored(-id, 128 << 10, { try jpeg.write(to: $0) }) else { return nil }
        return (LocalFileMediaResource(fileId: -id, size: count), PixelDimensions(width: Int32(width), height: Int32(height)))
    }

    func discard(_ made: Attachment) {
        for resource in made.resources { try? FileManager.default.removeItem(at: copy(resource.fileId)) }
    }

    private func stored(_ id: Int64, _ limit: Int64, _ write: (URL) throws -> Void) -> Result<Int64, Attachments.Refusal> {
        let copy = copy(id)
        var refusal: Attachments.Refusal
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try write(copy)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
            let bytes = Self.size(copy) ?? 0
            if bytes > 0, bytes <= limit { return .success(bytes) }
            refusal = bytes > limit ? .tooLarge(limit) : .failed(CocoaError(.fileReadCorruptFile).localizedDescription)
        } catch {
            refusal = .failed(error.localizedDescription)
        }
        try? FileManager.default.removeItem(at: copy)
        return .failure(refusal)
    }

    private static func size(_ file: URL) -> Int64? {
        guard let facts = try? FileManager.default.attributesOfItem(atPath: file.path), facts[.type] as? FileAttributeType == .typeRegular else { return nil }
        return (facts[.size] as? NSNumber)?.int64Value
    }
}
