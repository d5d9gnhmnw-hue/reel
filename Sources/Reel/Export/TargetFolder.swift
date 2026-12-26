import Darwin
import Foundation

/// The folder a new file is going into, held from the start of the work, so that a new name or place in the meantime is followed: the finished file is not
/// thrown away, and no hidden file stays behind. The handle does not keep a drive from being ejected.
final class TargetFolder {
    /// Which folder, whatever it is called now.
    struct Identity: Equatable {
        let device: dev_t
        let number: ino_t
        var text: String { "\(device):\(number)" }
        init(_ status: stat) { device = status.st_dev; number = status.st_ino }
        init?(path: String) {
            var status = stat()
            guard stat(path, &status) == 0 else { return nil }
            self.init(status)
        }
    }

    let url: URL
    private let descriptor: Int32
    private let identity: Identity?

    init(_ url: URL) {
        self.url = url
        let descriptor = open(url.path, O_EVTONLY | O_DIRECTORY | O_CLOEXEC)
        self.descriptor = descriptor
        var status = stat()
        identity = descriptor >= 0 && fstat(descriptor, &status) == 0 ? Identity(status) : nil
    }

    deinit { if descriptor >= 0 { close(descriptor) } }

    /// The folder's address after a new name or a move. Nil while it is still at `url`, and when the system cannot tell (a drive that is gone).
    private var movedTo: URL? {
        guard let identity, Identity(path: url.path) != identity else { return nil }
        var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
        guard buffer.withUnsafeMutableBytes({ fcntl(descriptor, F_GETPATH, $0.baseAddress!) }) != -1 else { return nil }
        let path = String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
        return Identity(path: path) == identity ? URL(fileURLWithPath: path, isDirectory: true) : nil
    }

    /// Where a file of this name in the folder is now (for the clean-up, wherever the folder went).
    func file(_ file: URL) -> URL { movedTo?.appendingPathComponent(file.lastPathComponent) ?? file }

    /// The last step of a conversion and of a GIF: moves the finished file into place and says where it went. An existing file at the destination is
    /// replaced only because the save panel (or the caller) already agreed to it; any other file found there is left alone and the new one gets the next
    /// free name, and so it does when the file to be replaced refuses (locked). A folder that was thrown into the Trash is no place to save to.
    func moveIntoPlace(_ temporary: URL, as destination: URL, replaceable: Replaceable) throws -> URL {
        var temporary = temporary, destination = destination, replaceable = replaceable, folder = url
        var thrownAway = false
        if let moved = movedTo {
            folder = moved
            temporary = moved.appendingPathComponent(temporary.lastPathComponent)
            let there = moved.appendingPathComponent(destination.lastPathComponent)
            // The yes to "Replace" goes with the folder; size, date and file number must still be those of the file it was given for.
            if case .file(destination.path, let size, let modified, let number) = replaceable { replaceable = .file(path: there.path, size: size, modified: modified, number: number) }
            destination = there
            thrownAway = moved.pathComponents.contains { $0 == ".Trash" || $0 == ".Trashes" }
        }
        var isDirectory: ObjCBool = false
        if thrownAway || !FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory) || !isDirectory.boolValue {
            throw ConvertError.failed("The folder \(url.lastPathComponent) is gone, so the new file could not be saved.")
        }
        // A link that leads nowhere holds the name too, and is not a file anybody agreed to replace.
        if ConvertNaming.isTaken(destination) {
            if replaceable != .nothing, replaceable == .now(destination), FileManager.default.fileExists(atPath: destination.path) {
                do {
                    _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary, backupItemName: nil, options: [])
                    return destination
                } catch {
                    guard ConvertNaming.isTaken(temporary) else { throw error }
                    // The old file's lock or access list may have been copied onto our own hidden file.
                    PartialFiles.unlock(temporary)
                }
            }
            let free = ConvertNaming.uniqueURL(in: folder, base: destination.deletingPathExtension().lastPathComponent, ext: destination.pathExtension)
            try FileManager.default.moveItem(at: temporary, to: free)
            return free
        }
        try FileManager.default.moveItem(at: temporary, to: destination)
        return destination
    }
}
