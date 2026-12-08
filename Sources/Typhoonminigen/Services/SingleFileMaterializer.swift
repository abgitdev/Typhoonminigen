import Foundation
import Darwin

/// Copy regular file bytes into a new owned file without transferring filesystem attributes.
/// Embedded metadata stays in the bytes; the caller validates and installs its staged result.
enum SingleFileMaterializer {
    static func copyBytes(from source: URL, to destination: URL,
                          onDestinationCreated: (() -> Void)? = nil) throws {
        guard source.isFileURL, destination.isFileURL else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let (input, original) = try RegularFileReader.open(source)
        defer { try? input.close() }
        let sourceFD = input.fileDescriptor

        // O_EXCL preserves any existing file or symlink, including its target. No truncation.
        let destinationFD = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
                                 mode_t(0o600))
        guard destinationFD >= 0 else { throw posix(errno) }
        let output = FileHandle(fileDescriptor: destinationFD, closeOnDealloc: true)
        defer { try? output.close() }
        // A caller may clean up only after this operation exclusively created its file.
        onDestinationCreated?()
        var written: Int64 = 0
        while let data = try input.read(upToCount: 8 << 20), !data.isEmpty {
            guard Int64(data.count) <= original.st_size - written else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try output.write(contentsOf: data)
            written += Int64(data.count)
        }
        var current = stat()
        guard fstat(sourceFD, &current) == 0 else { throw posix(errno) }
        guard written == original.st_size,
              current.st_dev == original.st_dev, current.st_ino == original.st_ino,
              current.st_size == original.st_size,
              current.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec,
              current.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec else {
            throw CocoaError(.fileReadCorruptFile)
        }
        guard fsync(destinationFD) == 0 else { throw posix(errno) }
        try output.close()
    }

    private static func posix(_ code: Int32) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }
}

/// Open untrusted imports without ever waiting for a FIFO writer. The type check and every
/// subsequent read use the same descriptor, so replacing the path cannot bypass admission.
enum RegularFileReader {
    static func open(_ source: URL) throws -> (handle: FileHandle, information: stat) {
        guard source.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let resolved = source.resolvingSymlinksInPath()
        let descriptor = Darwin.open(resolved.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            var information = stat()
            guard fstat(descriptor, &information) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard (information.st_mode & S_IFMT) == S_IFREG, information.st_size >= 0 else {
                throw CocoaError(.fileReadUnsupportedScheme)
            }
            let flags = fcntl(descriptor, F_GETFL)
            guard flags >= 0, fcntl(descriptor, F_SETFL, flags & ~O_NONBLOCK) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return (handle, information)
        } catch {
            try? handle.close()
            throw error
        }
    }
}
