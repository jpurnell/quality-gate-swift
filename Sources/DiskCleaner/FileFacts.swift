import Foundation
import QualityGateLogging
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Size on disk and modification time of one entry, without following a link.
struct FileFacts: Sendable, Equatable {
    let bytes: Int64
    let modified: Date

    init?(path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        bytes = Int64(info.st_blocks) * 512
        #if canImport(Darwin)
        let seconds = info.st_mtimespec.tv_sec
        #else
        let seconds = info.st_mtim.tv_sec
        #endif
        modified = Date(timeIntervalSince1970: TimeInterval(seconds))
    }
}

/// A directory walk that costs one listing per directory and nothing per file until asked.
///
/// A sweep visits hundreds of thousands of files; the general walker's sorting and per-entry
/// classification made it several times slower. Links are reported and never followed.
enum QuickWalk {
    private static let logger = Logger(subsystem: "com.quality-gate", category: "QuickWalk")

    /// Visits everything below `root`. `visit` returns whether to enter a directory.
    static func walk(_ root: String, _ visit: (_ name: String, _ path: String, _ isDirectory: Bool) -> Bool) {
        var pending = [root]
        while let directory = pending.popLast() {
            guard let stream = opendir(directory) else {
                logger.info("Could not open \(directory, privacy: .public)")
                continue
            }
            defer { closedir(stream) }
            while let entry = readdir(stream) {
                let name = fileName(of: entry.pointee)
                if name == "." || name == ".." { continue }
                let path = directory + "/" + name
                var isDirectory = entry.pointee.d_type == UInt8(DT_DIR)
                if entry.pointee.d_type == UInt8(DT_UNKNOWN) { isDirectory = isRealDirectory(path) }
                if visit(name, path, isDirectory), isDirectory { pending.append(path) }
            }
        }
    }

    /// The name in a directory entry, copied out byte by byte: only values leave the block.
    private static func fileName(of entry: dirent) -> String {
        let copied: [UInt8] = withUnsafeBytes(of: entry.d_name) { raw in
            var bytes: [UInt8] = []
            for byte in raw {
                if byte == 0 { break }
                bytes.append(byte)
            }
            return bytes
        }
        return String(decoding: copied, as: UTF8.self)
    }

    private static func isRealDirectory(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }
}
