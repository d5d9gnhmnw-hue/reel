import CDisc
import Foundation

/// The one place a Blu-ray folder or image is handed to libbluray. Reel plays unprotected discs only and no disc menus, so libbluray needs no helper for
/// either and must not look for one: nothing that is not part of Reel may come into the app because of what a disc says. So a protected disc is
/// refused before libbluray sees it, exactly by the mark libbluray itself goes by, and the location of a Java runtime (for discs with BD-J titles) is
/// fixed to a place that is always empty. Nothing a person could play before is refused now: a protected disc was always refused, one step later.
enum BlurayDisc {
    /// A folder that is owned by the system, empty, and not writable by anybody, whatever folder is put in front of it (libbluray tries several):
    /// the steps up end at the root of the disk from everywhere, and the result is always the same empty folder.
    static let noJava = String(repeating: "/..", count: 64) + "/var/empty"

    /// libbluray's own test for a protected disc, made without libbluray: the key file of the protection is there and can be opened.
    /// (The same path, opened the same way, so a disc is judged the same on every kind of volume.)
    static func isProtected(root: String) -> Bool {
        var info = stat()
        guard stat(root, &info) == 0 else { return false }
        if (info.st_mode & S_IFMT) == S_IFDIR {
            let fd = Darwin.open(root + "/AACS/Unit_Key_RO.inf", O_RDONLY | O_NONBLOCK)
            guard fd >= 0 else { return false }
            close(fd)
            return true
        }
        guard (info.st_mode & S_IFMT) == S_IFREG, let udf = udfread_init() else { return false }
        defer { udfread_close(udf) }
        guard udfread_open(udf, root) == 0, let file = udfread_file_open(udf, "/AACS/Unit_Key_RO.inf") else { return false }
        udfread_file_close(file)
        return true
    }

    /// An open disc (the caller closes it with `bd_close`). Throws `copyProtected` for a protected disc, without libbluray having looked at it.
    static func open(_ root: String) throws -> OpaquePointer {
        var info = stat()
        // A folder or an image file, nothing else: libbluray would take a device node too and look for its mount point.
        guard stat(root, &info) == 0, [S_IFDIR, S_IFREG].contains(info.st_mode & S_IFMT) else { throw DiscError.damaged("libbluray could not open it") }
        if isProtected(root: root) { throw DiscError.copyProtected }
        guard let bd = bd_init() else { throw DiscError.damaged("libbluray could not open it") }
        // Without the fixed Java location the disc is not opened at all.
        guard bd_set_player_setting_str(bd, UInt32(BLURAY_PLAYER_JAVA_HOME.rawValue), noJava) != 0, bd_open_disc(bd, root, nil) != 0 else {
            bd_close(bd)
            throw DiscError.damaged(DiscLog.shared.lastError ?? "libbluray could not open it")
        }
        return bd
    }
}
