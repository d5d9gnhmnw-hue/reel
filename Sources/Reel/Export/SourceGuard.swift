import Darwin
import Foundation

/// A second handle on a local original, held while it is read. FFmpeg answers "end of file" for a disk that was pulled out, so a job that
/// read "to the end" asks here whether the end it saw was the real one. A renamed or deleted original still reads through the handle.
final class SourceGuard {
    static let message = "The original could not be read to the end. Is its disk still connected?"

    private var descriptor: Int32 = -1
    private var size: off_t = 0

    /// Watches nothing (and always answers yes) for anything that is not an ordinary local file.
    init(_ url: URL) {
        var status = stat()
        guard url.isFileURL, stat(url.path, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG, status.st_size > 0 else { return }
        descriptor = open(url.path, O_RDONLY | O_NONBLOCK)
        size = status.st_size
    }

    deinit { if descriptor >= 0 { close(descriptor) } }

    /// False when the last byte the file had at the start cannot be read any more (the disk is gone, or the file was cut short).
    var isStillWhole: Bool {
        guard descriptor >= 0 else { return true }
        var byte: UInt8 = 0
        return pread(descriptor, &byte, 1, size - 1) == 1
    }
}

/// An export writes a file. A folder named as its target (a slip on the command line) is refused, never replaced by the file.
enum ExportTarget {
    static func refuseFolder(_ url: URL) throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            throw ConvertError.cannot("\(url.lastPathComponent) is a folder. Choose a file name inside it.")
        }
    }
}
