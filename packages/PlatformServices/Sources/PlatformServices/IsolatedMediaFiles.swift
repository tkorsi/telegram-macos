import Foundation

struct MediaFileRequest {
    enum Question: UInt8 { case audio = 1, artwork }
    typealias Part = (offset: UInt64, bytes: Data)

    static let maximumBytes = 24 << 20
    private static let sizes: ClosedRange<UInt64> = 1 ... 4 << 30
    private static let block: UInt64 = 256 << 10

    let question: Question
    let size: UInt64
    let parts: [Part]

    init(_ question: Question, size: UInt64, parts: [Part]) {
        (self.question, self.size, self.parts) = (question, size, parts)
    }

    init?(_ body: Data) {
        let request = IsolatedReader.read(body) { reader -> MediaFileRequest in
            guard let question = Question(rawValue: try reader.integer()) else { throw IsolatedFailureCode.malformedInput }
            let size = try reader.integer(in: Self.sizes)
            return MediaFileRequest(question, size: size, parts: try reader.array(maximum: 32) { reader in
                let offset = try reader.integer(in: 0 ... size - 1), bytes = try reader.slice(maximum: Self.maximumBytes)
                let end = offset + UInt64(bytes.count)
                try reader.check(!bytes.isEmpty && offset % Self.block == 0 && (end == size || end < size && end % Self.block == 0))
                return (offset, bytes)
            })
        }
        guard let request else { return nil }
        self = request
    }

    func encode() -> Data {
        var writer = IsolatedWriter(capacity: parts.reduce(16) { $0 + $1.bytes.count + 12 })
        writer.put(question.rawValue)
        writer.put(size)
        writer.put(parts) { writer, part in
            writer.put(part.offset)
            writer.put(part.bytes)
        }
        return writer.data
    }

    func reply(_ body: Data) -> MediaFileReply? {
        IsolatedReader.read(body) { reader in
            guard try reader.bool() else {
                let offset = try reader.integer(in: 0 ... size - 1)
                try reader.check(offset % Self.block == 0 && !parts.contains { ($0.offset ..< $0.offset + UInt64($0.bytes.count)).contains(offset) })
                return .missing(offset)
            }
            switch question {
            case .audio:
                let duration = try reader.double()
                try reader.check((0 ... 604_800).contains(duration))
                return .audio(PlatformAudioFile(duration: duration, title: try reader.string(maximum: 1024), performer: try reader.string(maximum: 1024)))
            case .artwork: return .artwork(try reader.bytes(maximum: Self.maximumBytes))
            }
        }
    }
}

enum MediaFileReply {
    case missing(UInt64), audio(PlatformAudioFile), artwork(Data)
}

public extension IsolatedOperationID {
    static let mediaFiles = IsolatedOperationID(rawValue: 2)
}

public extension IsolatedOperation {
    static let mediaFiles = IsolatedOperation(
        id: .mediaFiles, maximumRequestBytes: MediaFileRequest.maximumBytes + 1024, maximumReplyBytes: MediaFileRequest.maximumBytes + 1024, timeLimit: 5,
        validateRequest: { MediaFileRequest($0) != nil }, validateReply: { MediaFileRequest($1)?.reply($0) != nil })
}

extension IsolatedHelper {
    static let mediaFiles: IsolatedHelper = {
        var limits = IsolatedLimits()
        limits.relaunchDelay = 0
        return IsolatedHelper(name: "MediaPlaybackHelper", operations: [.mediaFiles], limits: limits)
    }()
}

struct IsolatedMediaFiles: PlatformMediaFiles {
    let service: IsolatedService
    var timeLimit: TimeInterval = 10

    func audio(path: String) -> PlatformAudioFile {
        guard case let .audio(file)? = ask(.audio, path) else { return PlatformAudioFile() }
        return file
    }

    func artwork(path: String) -> Data? {
        guard case let .artwork(image)? = ask(.artwork, path) else { return nil }
        return image
    }

    func video(path: String) -> PlatformVideoFile? { nil }
    func firstFrame(path: String, maximumSize: CGSize) -> PlatformImage? { nil }

    private func ask(_ question: MediaFileRequest.Question, _ path: String) -> MediaFileReply? {
        let path = URL(fileURLWithPath: path).followingLinks.path, deadline = ProcessInfo.processInfo.systemUptime + timeLimit
        var parts: [MediaFileRequest.Part] = [], offset: UInt64 = 0, sent = 0
        while true {
            let count = UInt64(min(max(sent >> 20, 1), 4)) << 20
            guard let part = PlatformRegularFiles().readFile(path, range: { min(offset, $0) ..< min(offset + count, $0) }) else { return nil }
            parts.append((offset, Data(part.bytes)))
            sent += part.bytes.count
            let request = MediaFileRequest(question, size: part.length, parts: parts)
            guard let body = try? service.submitAndWait(.mediaFiles, payload: request.encode(), timeout: deadline - ProcessInfo.processInfo.systemUptime),
                  let reply = request.reply(body) else { return nil }
            guard case let .missing(next) = reply else { return reply }
            offset = next
        }
    }
}
