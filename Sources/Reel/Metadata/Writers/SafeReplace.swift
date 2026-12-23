import Darwin
import Foundation

/// Puts a finished file in another's place so that a crash or a power cut at any moment leaves the old file or the complete new one.
enum SafeReplace {
    struct Failure: LocalizedError {
        let what: String
        let code: Int32
        var errorDescription: String? { "\(what) (\(String(cString: strerror(code))))." }
    }

    /// `checked` is the new file as it was verified: anything else under its name (nothing at all, a cut or rewritten file) is refused,
    /// before anything is done with it and again right before the rename. `stillSame` is asked about the original at the last moment.
    static func replace(_ original: URL, with new: URL, checked: EditStamp, stillSame: () -> Bool) throws {
        // Asked first: copyfile would make an empty file under a name that holds nothing.
        guard EditStamp(new) == checked else { throw MetadataEditError(copyChangedMessage) }
        var old = stat()
        guard stat(original.path, &old) == 0 else { throw Failure(what: "The original is gone", code: errno) }
        // Permissions, access list, extended attributes (Finder tags, where it came from) and file flags.
        if copyfile(original.path, new.path, nil, copyfile_flags_t(COPYFILE_SECURITY | COPYFILE_XATTR)) != 0, errno != ENOTSUP {
            throw Failure(what: "Its Finder tags and permissions could not be kept", code: errno)
        }
        _ = chown(new.path, old.st_uid, old.st_gid)   // only possible for one's own groups; the permissions are already kept
        // The creation date stays; the modification date is now, because the file did change.
        var values = URLResourceValues()
        values.contentModificationDate = Date()
        values.creationDate = Date(timeIntervalSince1970: Double(old.st_birthtimespec.tv_sec) + Double(old.st_birthtimespec.tv_nsec) / 1e9)
        var target = new
        try? target.setResourceValues(values)
        // The data was put on the drive when the copy was checked; a barrier keeps what was just added ahead of the rename.
        try barrier(new)
        guard stillSame() else { throw MetadataEditError(MetadataWriter.changedMessage) }
        guard let now = EditStamp(new), now.device == checked.device, now.file == checked.file, now.size == checked.size else { throw MetadataEditError(copyChangedMessage) }
        guard rename(new.path, original.path) == 0 else { throw Failure(what: "The new file could not take its place", code: errno) }
        try? barrier(original.deletingLastPathComponent())
    }

    static let copyChangedMessage = "The checked copy of this file was removed or changed before it could be used. The file was not changed. Try again."

    /// Removes a hidden copy, also one that was given the original's lock or an access list that forbids deleting.
    static func remove(_ copy: URL) {
        _ = chflags(copy.path, 0)
        if unlink(copy.path) == 0 || errno == ENOENT { return }
        if let empty = acl_init(0) {
            _ = acl_set_file(copy.path, ACL_TYPE_EXTENDED, empty)
            acl_free(UnsafeMutableRawPointer(empty))
        }
        _ = unlink(copy.path)
    }

    /// Writes before this reach the drive before writes made after it.
    private static func barrier(_ url: URL) throws {
        try sync(url) { fcntl($0, F_BARRIERFSYNC) != 0 && fsync($0) != 0 }
    }

    /// Waits until the drive itself holds the data. Slow on some disks: never on the main thread.
    static func flush(_ url: URL) throws {
        try sync(url) { fcntl($0, F_FULLFSYNC) != 0 && fsync($0) != 0 }
    }

    private static func sync(_ url: URL, failed: (Int32) -> Bool) throws {
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { throw Failure(what: "The new file could not be opened", code: errno) }
        defer { close(descriptor) }
        if failed(descriptor) { throw Failure(what: "The new file could not be written to the disk", code: errno) }
    }
}
