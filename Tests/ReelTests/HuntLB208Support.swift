import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// Lane LB208: Edit Details whose process ends, or whose disk stops taking data, at every single step; a big Library; what is kept.
enum LB208 {
    static func say(_ text: String) { print("LB208 " + text); fflush(stdout) }

    /// Put into the debug Reel by DYLD_INSERT_LIBRARIES. Counts every call that touches the hidden copy (or the rename over the film), and at the
    /// chosen one ends the process (before the call, or after half of a write), or lets it and all later ones that add data fail.
    /// LB_MODE: count, exit, half, fail (from the N-th on), once (only the N-th), after (N microseconds after the first call). LB_AT: N. LB_ERRNO: what a failed call says. LB_LOG: the list of calls.
    static let library = #"""
    #include <copyfile.h>
    #include <errno.h>
    #include <pthread.h>
    #include <fcntl.h>
    #include <removefile.h>
    #include <stdarg.h>
    #include <stdio.h>
    #include <stdlib.h>
    #include <string.h>
    #include <sys/attr.h>
    #include <sys/param.h>
    #include <sys/stat.h>
    #include <sys/uio.h>
    #include <unistd.h>
    #define SWAP(mine, theirs) __attribute__((used)) static struct { const void *a, *b; } swap_##mine __attribute__((section("__DATA,__interpose"))) = { (const void *)&mine, (const void *)&theirs };
    static int count = 0, at = -1, mode = 0, code = ENOSPC, logfd = -1;
    __attribute__((constructor)) static void start(void) {
        const char *m = getenv("LB_MODE"), *n = getenv("LB_AT"), *e = getenv("LB_ERRNO"), *l = getenv("LB_LOG");
        if (m) mode = !strcmp(m, "exit") ? 1 : !strcmp(m, "half") ? 2 : !strcmp(m, "fail") ? 3 : !strcmp(m, "once") ? 4 : !strcmp(m, "after") ? 5 : 0;
        if (n) at = atoi(n);
        if (e) code = atoi(e);
        if (l) logfd = open(l, O_WRONLY | O_CREAT | O_APPEND, 0644);
    }
    static int ours(const char *p) { return p && strstr(p, ".reel-edit-") != NULL; }
    static int oursfd(int fd) { char p[MAXPATHLEN]; int keep = errno; int r = fd > 2 && fcntl(fd, F_GETPATH, p) == 0 && ours(p); errno = keep; return r; }
    static void *later(void *p) { usleep((useconds_t)at); _exit(77); return NULL; }
    // 1: this call must fail. 2: half of it, then the end.
    static int stepat(const char *what, int adds, const char *path) {
        int n = __sync_add_and_fetch(&count, 1);
        if (logfd >= 0) { char line[MAXPATHLEN + 96]; int len = snprintf(line, sizeof line, path ? "%d %s\t%s\n" : "%d %s\n", n, what, path); write(logfd, line, len); }
        if (mode == 5 && n == 1) { pthread_t t; pthread_create(&t, NULL, later, NULL); }
        if (mode == 1 && n == at) _exit(77);
        if (mode == 2 && n == at) return 2;
        if (mode == 3 && n >= at && adds) return 1;
        if (mode == 4 && n == at) return 1;
        return 0;
    }
    static int step(const char *what, int adds) { return stepat(what, adds, NULL); }
    static ssize_t my_write(int fd, const void *b, size_t n) {
        if (fd != logfd && oursfd(fd)) switch (step("write", 1)) {
            case 1: errno = code; return -1;
            case 2: write(fd, b, n / 2); _exit(77);
        }
        return write(fd, b, n);
    }
    SWAP(my_write, write)
    static ssize_t my_pwrite(int fd, const void *b, size_t n, off_t o) {
        if (oursfd(fd)) switch (step("pwrite", 1)) { case 1: errno = code; return -1; case 2: pwrite(fd, b, n / 2, o); _exit(77); }
        return pwrite(fd, b, n, o);
    }
    SWAP(my_pwrite, pwrite)
    static int my_fsync(int fd) {
        if (oursfd(fd)) switch (step("fsync", 1)) { case 1: errno = code; return -1; case 2: _exit(77); }
        return fsync(fd);
    }
    SWAP(my_fsync, fsync)
    static int my_fcntl(int fd, int c, ...) {
        va_list v; va_start(v, c); void *arg = va_arg(v, void *); va_end(v);
        if ((c == F_FULLFSYNC || c == F_BARRIERFSYNC) && oursfd(fd)) switch (step(c == F_FULLFSYNC ? "full sync" : "barrier", 1)) { case 1: errno = code; return -1; case 2: _exit(77); }
        return fcntl(fd, c, arg);
    }
    SWAP(my_fcntl, fcntl)
    static int my_open(const char *p, int f, ...) {
        int perms = 0; if (f & O_CREAT) { va_list v; va_start(v, f); perms = va_arg(v, int); va_end(v); }
        if (ours(p) && (f & (O_CREAT | O_WRONLY | O_RDWR))) switch (stepat("open to write", 1, p)) { case 1: errno = code; return -1; case 2: { int d = open(p, f, perms); (void)d; _exit(77); } }
        return open(p, f, perms);
    }
    SWAP(my_open, open)
    static int my_copyfile(const char *from, const char *to, copyfile_state_t s, copyfile_flags_t f) {
        if (ours(to)) switch (step("copyfile", 1)) { case 1: errno = code; return -1; case 2: copyfile(from, to, s, COPYFILE_XATTR); _exit(77); }
        return copyfile(from, to, s, f);
    }
    SWAP(my_copyfile, copyfile)
    static int my_chown(const char *p, uid_t u, gid_t g) {
        if (ours(p)) switch (step("chown", 1)) { case 1: errno = code; return -1; case 2: _exit(77); }
        return chown(p, u, g);
    }
    SWAP(my_chown, chown)
    static int my_setattrlist(const char *p, void *l, void *b, size_t n, unsigned int o) {
        if (ours(p)) switch (step("dates", 1)) { case 1: errno = code; return -1; case 2: _exit(77); }
        return setattrlist(p, l, b, n, o);
    }
    SWAP(my_setattrlist, setattrlist)
    static int my_rename(const char *a, const char *b) {
        if (ours(a)) switch (step("rename", 1)) { case 1: errno = code; return -1; case 2: rename(a, b); _exit(77); }
        return rename(a, b);
    }
    SWAP(my_rename, rename)
    // The debug flag clears its folder at the end: the test wants to look into it first.
    static void clearing(int fd, const char *p) {
        char dir[MAXPATHLEN]; dir[0] = 0;
        if (!p || ours(p)) return;
        if (p[0] != '/' && (fd < 0 || fcntl(fd, F_GETPATH, dir) != 0)) return;
        if (strstr(p, "reel-metadata-test-") || strstr(dir, "reel-metadata-test-")) { fflush(NULL); _exit(0); }
    }
    static int my_unlink(const char *p) {
        clearing(-1, p);
        if (ours(p)) switch (step("unlink", 0)) { case 1: errno = code; return -1; case 2: _exit(77); }
        return unlink(p);
    }
    SWAP(my_unlink, unlink)
    static int my_unlinkat(int fd, const char *p, int f) { clearing(fd, p); return unlinkat(fd, p, f); }
    SWAP(my_unlinkat, unlinkat)
    static int my_rmdir(const char *p) { clearing(-1, p); return rmdir(p); }
    SWAP(my_rmdir, rmdir)
    static int my_removefile(const char *p, removefile_state_t s, removefile_flags_t f) { clearing(-1, p); return removefile(p, s, f); }
    SWAP(my_removefile, removefile)
    static int my_removefileat(int fd, const char *p, removefile_state_t s, removefile_flags_t f) { clearing(fd, p); return removefileat(fd, p, s, f); }
    SWAP(my_removefileat, removefileat)
    """#

    /// The library, made once per test process.
    nonisolated(unsafe) private static var made: URL?
    static func dylib() throws -> URL {
        if let made { return made }
        let folder = Fixtures.dir.appendingPathComponent("lb208-tool", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent("steps.c"), out = folder.appendingPathComponent("steps.dylib")
        try library.write(to: source, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        p.arguments = ["clang", "-dynamiclib", "-O1", "-Wno-deprecated-declarations", "-o", out.path, source.path]
        try p.run(); p.waitUntilExit()
        try reelSkipUnless(p.terminationStatus == 0, "no C compiler")
        made = out
        return out
    }

    /// The debug app beside the test bundle.
    static var app: URL { Bundle(for: AdvO1Case.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Reel") }

    /// The folder one run left behind for the test to look into.
    static func clear(_ run: Run) { if let f = run.folder, f.lastPathComponent.hasPrefix("reel-metadata-test-") { try? FileManager.default.removeItem(at: f) } }

    struct Run { var status: Int32; var bySignal: Bool; var text: String; var folder: URL?; var calls: [String] }

    /// One edit in a process of its own. The copy it edits stays (`clear`).
    static func edit(_ film: URL, _ arguments: [String], mode: String = "count", at: Int = 0, code: Int32 = ENOSPC, in room: URL, ending: ((Process) -> Void)? = nil) throws -> Run {
        let place = room.appendingPathComponent("run-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        let log = place.appendingPathComponent("calls.txt"), out = place.appendingPathComponent("out.txt")
        FileManager.default.createFile(atPath: out.path, contents: nil)
        let p = Process()
        p.executableURL = app
        p.arguments = ["--metadata-test", film.path] + arguments
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("XCTest") && !$0.key.hasPrefix("DYLD_") }
        environment["DYLD_INSERT_LIBRARIES"] = try dylib().path
        environment["LB_MODE"] = mode; environment["LB_AT"] = String(at); environment["LB_ERRNO"] = String(code); environment["LB_LOG"] = log.path
        p.environment = environment
        let handle = try FileHandle(forWritingTo: out)
        p.standardOutput = handle; p.standardError = handle; p.standardInput = FileHandle.nullDevice
        try p.run()
        ending?(p)
        let limit = Date().addingTimeInterval(40)
        while p.isRunning, Date() < limit { usleep(3000) }
        if p.isRunning { p.terminate(); XCTFail("an edit hung (\(mode) at \(at))"); p.waitUntilExit() }
        let lines = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map { $0.split(separator: "\t").map(String.init) }
        let calls = lines.map { $0[0] }
        // (The app's temporary folder is the user's own, whatever TMPDIR says: the first call names it.)
        let inside = lines.first { $0.count > 1 }.map { URL(fileURLWithPath: $0[1]).deletingLastPathComponent() }.flatMap { $0.lastPathComponent.hasPrefix("reel-metadata-test-") ? $0 : nil }
        let text = (try? String(contentsOf: out, encoding: .utf8)) ?? ""
        try? FileManager.default.removeItem(at: place)
        return Run(status: p.terminationStatus, bySignal: p.terminationReason == .uncaughtSignal, text: text, folder: inside, calls: calls)
    }

    /// A Library of its own in `room`, with nothing shared.
    @MainActor static func library(in room: URL, history: LibraryHistory? = nil, preferences: Preferences? = nil) -> LibraryModel {
        func sub(_ name: String) -> URL { let u = room.appendingPathComponent(name, isDirectory: true); try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true); return u }
        return LibraryModel(store: LibraryStore(directory: sub("support")), history: history ?? LibraryHistory(directory: sub("history")), durations: LibraryDurations(directory: sub("cache")),
                            posters: LibraryPosters(directory: sub("cache/Posters")), preferences: preferences ?? Preferences(defaults: MemoryDefaults()), defaults: MemoryDefaults(),
                            facts: LibraryFactsStore(directory: sub("facts")), smartFolders: SmartFolderStore(directory: sub("smart")), exclusions: LibraryExclusions(directory: sub("excl")))
    }

    /// The longest the main thread stood, looked at from another thread.
    final class Heartbeat: @unchecked Sendable {
        private let lock = NSLock()
        private var longest = 0.0, total = 0.0, stopped = false
        func start() {
            let thread = Thread { [self] in
                while true {
                    if lock.withLock({ stopped }) { return }
                    let asked = DispatchTime.now().uptimeNanoseconds, came = DispatchSemaphore(value: 0)
                    DispatchQueue.main.async { came.signal() }
                    came.wait()
                    let took = Double(DispatchTime.now().uptimeNanoseconds - asked) / 1e9
                    lock.withLock { longest = max(longest, took); if took > 0.05 { total += took } }
                    usleep(2000)
                }
            }
            thread.qualityOfService = .userInteractive
            thread.start()
        }
        /// The longest stand, and the sum of all over 50 ms, since the last question.
        func take() -> (longest: Double, over50: Double) { lock.withLock { defer { longest = 0; total = 0 }; return (longest, total) } }
        func stop() { lock.withLock { stopped = true } }
    }

    static func seconds(_ body: () throws -> Void) rethrows -> Double { let s = DispatchTime.now().uptimeNanoseconds; try body(); return Double(DispatchTime.now().uptimeNanoseconds - s) / 1e9 }
    static func ms(_ s: Double) -> String { String(format: "%.0f ms", s * 1000) }

    /// A view as it is drawn, in a window that is never put on the screen.
    @MainActor static func picture(_ view: some View, size: CGSize, settle: Double = 0.6, before: (NSWindow) -> Void = { _ in }) -> (NSBitmapImageRep?, NSWindow) {
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -4000, y: -4000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height).background(Color.black).environment(\.colorScheme, .dark))
        host.frame = CGRect(origin: .zero, size: size)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        K6.spin(settle) { false }
        before(window)
        host.layoutSubtreeIfNeeded()
        let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)
        if let rep { host.cacheDisplay(in: host.bounds, to: rep) }
        return (rep, window)
    }

    static let shots = X5.root.deletingLastPathComponent().appendingPathComponent("shots", isDirectory: true)
    static func write(_ rep: NSBitmapImageRep?, _ name: String) {
        guard let data = rep?.representation(using: .png, properties: [:]) else { say("no picture for \(name)"); return }
        try? FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
        try? data.write(to: shots.appendingPathComponent(name + ".png"))
    }
}
