import Darwin
import Foundation

enum AtomicJSONFile {
    static let defaultMaximumReadBytes = 4 * 1024 * 1024

    enum ReadError: LocalizedError {
        case notRegularFile
        case fileTooLarge(Int64)
        case posix(Int32)

        var errorDescription: String? {
            switch self {
            case .notRegularFile:
                return "目标不是常规文件（已拒绝符号链接或特殊文件）。"
            case .fileTooLarge(let size):
                return "配置文件过大（\(size) 字节）。"
            case .posix(let code):
                return String(cString: strerror(code))
            }
        }
    }

    /// Reads a regular file safely without following symlinks or blocking on
    /// FIFOs/special files. Returns `nil` when the path does not exist.
    static func readBoundedRegularFile(
        at url: URL,
        maxBytes: Int = defaultMaximumReadBytes
    ) throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 {
            let err = errno
            if err == ENOENT { return nil }
            if err == ELOOP { throw ReadError.notRegularFile }
            throw ReadError.posix(err)
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw ReadError.posix(errno)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw ReadError.notRegularFile
        }
        guard st.st_size >= 0, st.st_size <= Int64(maxBytes) else {
            throw ReadError.fileTooLarge(st.st_size)
        }

        var data = Data()
        data.reserveCapacity(Int(st.st_size))
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return read(fd, base, raw.count)
            }
            if bytesRead > 0 {
                if data.count + bytesRead > maxBytes {
                    throw ReadError.fileTooLarge(Int64(data.count + bytesRead))
                }
                data.append(contentsOf: buffer.prefix(bytesRead))
            } else if bytesRead == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw ReadError.posix(errno)
            }
        }
        return data
    }

    static func write<T: Encodable>(
        _ value: T,
        to url: URL,
        backupFileName: String
    ) -> String? {
        let directory = url.deletingLastPathComponent()
        var tempPath: String?
        do {
            let data = try JSONEncoder().encode(value)
            var dirStat = stat()
            if lstat(directory.path, &dirStat) != 0 {
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } else if (dirStat.st_mode & S_IFMT) != S_IFDIR {
                throw ReadError.notRegularFile
            }

            let createdTemp = try writePrivateTempFile(data: data, in: directory, prefix: url.lastPathComponent)
            tempPath = createdTemp

            var existingStat = stat()
            if lstat(url.path, &existingStat) == 0 {
                guard (existingStat.st_mode & S_IFMT) == S_IFREG else {
                    throw ReadError.notRegularFile
                }
                // Best-effort atomic backup with 0600 permissions.
                if let existingData = try? readBoundedRegularFile(at: url) {
                    let backupPath = directory.appendingPathComponent(backupFileName).path
                    if let backupTemp = try? writePrivateTempFile(
                        data: existingData,
                        in: directory,
                        prefix: backupFileName
                    ) {
                        if rename(backupTemp, backupPath) != 0 {
                            unlink(backupTemp)
                        }
                    }
                }
            }

            if rename(createdTemp, url.path) != 0 {
                throw ReadError.posix(errno)
            }
            tempPath = nil
            return nil
        } catch {
            if let tempPath {
                unlink(tempPath)
            }
            return error.localizedDescription
        }
    }

    static func quarantine(url: URL) throws -> URL {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            throw ReadError.posix(errno)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw ReadError.notRegularFile
        }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if fd >= 0 {
            _ = fchmod(fd, 0o600)
            close(fd)
        }
        let quarantineURL = url
            .deletingPathExtension()
            .appendingPathExtension("corrupt-\(UUID().uuidString).json")
        if rename(url.path, quarantineURL.path) != 0 {
            throw ReadError.posix(errno)
        }
        return quarantineURL
    }

    private static func writePrivateTempFile(
        data: Data,
        in directory: URL,
        prefix: String
    ) throws -> String {
        let template = directory.appendingPathComponent(".\(prefix).tmp.XXXXXX").path
        var templateBytes = Array(template.utf8CString)
        let fd = templateBytes.withUnsafeMutableBufferPointer { buffer -> Int32 in
            guard let base = buffer.baseAddress else { return -1 }
            return mkstemp(base)
        }
        guard fd >= 0 else {
            throw ReadError.posix(errno)
        }
        let path = templateBytes.withUnsafeBufferPointer { buffer -> String in
            guard let base = buffer.baseAddress else { return template }
            return String(cString: base)
        }
        do {
            guard fchmod(fd, 0o600) == 0 else {
                throw ReadError.posix(errno)
            }
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let result = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                    if result > 0 {
                        written += result
                    } else if result < 0 && errno == EINTR {
                        continue
                    } else {
                        throw ReadError.posix(errno)
                    }
                }
            }
            guard fsync(fd) == 0 else {
                throw ReadError.posix(errno)
            }
            close(fd)
            return path
        } catch {
            close(fd)
            unlink(path)
            throw error
        }
    }
}
