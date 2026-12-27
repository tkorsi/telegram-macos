import Foundation

struct ZipFile {
    #if os(Windows)
    let handle: FileHandle

    init(handle: FileHandle) { self.handle = handle }

    init?(reading path: String) throws {
        guard !ZipSource.isLink(path), !ZipSource.isDirectory(path) else { return nil }
        guard let handle = FileHandle(forReadingAtPath: path) else { throw ZipError.zipFail }
        self.handle = handle
    }

    func readChunk(_ buffer: inout [UInt8]) throws -> Int {
        guard let data = try? handle.read(upToCount: buffer.count) ?? Data() else { throw ZipError.zipFail }
        buffer.replaceSubrange(0 ..< data.count, with: data)
        return data.count
    }

    @discardableResult
    func closeFile() -> Bool {
        (try? handle.close()) != nil
    }
    #else
    let descriptor: Int32

    init(descriptor: Int32) { self.descriptor = descriptor }

    init?(reading path: String) throws {
        descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            guard errno == ELOOP else { throw ZipError.zipFail }
            return nil
        }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            closeFile()
            throw ZipError.zipFail
        }
        guard status.st_mode & S_IFMT == S_IFREG else {
            closeFile()
            return nil
        }
    }

    func readChunk(_ buffer: inout [UInt8]) throws -> Int {
        while true {
            let count = read(descriptor, &buffer, buffer.count)
            if count >= 0 { return count }
            guard errno == EINTR else { throw ZipError.zipFail }
        }
    }

    @discardableResult
    func closeFile() -> Bool {
        close(descriptor) == 0
    }
    #endif
}
