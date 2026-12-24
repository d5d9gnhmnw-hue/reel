#include "shim.h"
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <stdarg.h>
#include <stdio.h>

// MARK: - Plain reader standing in for libdvdcss
//
// libdvdread (as Homebrew builds it) calls five libdvdcss functions to read sectors. Reel does not ship libdvdcss and
// never unscrambles anything: these five are a plain sector reader over a file (an image, a VOB or a device node)
// or over the caller's stream callbacks. A protected disc therefore reads as scrambled data, which Reel detects
// (reel_dvd_sector_is_scrambled) and refuses with a plain message.

// guard.c: the files of a disc that libdvdnav stopped are closed there.
void reel_guard_opened(int fd);
void reel_guard_closed(int fd);

typedef struct dvdcss_s {
    int fd;
    int64_t position;                 // in sectors
    void *stream;                     // stream callbacks (dvdcss_open_stream), or NULL for a file
    int (*stream_seek)(void *, uint64_t);
    int (*stream_read)(void *, void *, int);
} *dvdcss_t;

typedef struct dvdcss_stream_cb {
    int (*pf_seek)(void *p_stream, uint64_t i_pos);
    int (*pf_read)(void *p_stream, void *buffer, int i_read);
    int (*pf_readv)(void *p_stream, void *p_iovec, int i_blocks);
} dvdcss_stream_cb;

dvdcss_t dvdcss_open(const char *path) {
    if (!path) return NULL;
    struct stat st;
    if (stat(path, &st) != 0 || S_ISDIR(st.st_mode)) return NULL;
    int fd = open(path, O_RDONLY);
    if (fd < 0) return NULL;
    dvdcss_t h = calloc(1, sizeof(*h));
    if (!h) { close(fd); return NULL; }
    h->fd = fd;
    reel_guard_opened(fd);
    return h;
}

dvdcss_t dvdcss_open_stream(void *stream, dvdcss_stream_cb *cb) {
    if (!stream || !cb || !cb->pf_seek || !cb->pf_read) return NULL;
    dvdcss_t h = calloc(1, sizeof(*h));
    if (!h) return NULL;
    h->fd = -1;
    h->stream = stream;
    h->stream_seek = cb->pf_seek;
    h->stream_read = cb->pf_read;
    return h;
}

int dvdcss_close(dvdcss_t h) {
    if (!h) return -1;
    if (h->fd >= 0) { reel_guard_closed(h->fd); close(h->fd); }
    free(h);
    return 0;
}

int dvdcss_seek(dvdcss_t h, int blocks, int flags) {
    (void)flags;
    if (!h || blocks < 0) return -1;
    if (h->stream) {
        if (h->stream_seek(h->stream, (uint64_t)blocks) < 0) return -1;
    }
    h->position = blocks;
    return blocks;
}

int dvdcss_read(dvdcss_t h, void *buffer, int blocks, int flags) {
    (void)flags;
    if (!h || !buffer || blocks <= 0) return -1;
    int done = 0;
    if (h->stream) {
        int n = h->stream_read(h->stream, buffer, blocks);
        if (n > 0) { h->position += n; done = n; }
        return n < 0 ? -1 : done;
    }
    while (done < blocks) {
        ssize_t n = pread(h->fd, (uint8_t *)buffer + (size_t)done * REEL_DVD_BLOCK,
                          (size_t)(blocks - done) * REEL_DVD_BLOCK, (off_t)((h->position + done) * (int64_t)REEL_DVD_BLOCK));
        if (n < 0) { if (errno == EINTR) continue; return done > 0 ? done : -1; }
        if (n == 0) break;
        done += (int)(n / REEL_DVD_BLOCK);
        if (n % REEL_DVD_BLOCK) break;   // a partial last sector is not a sector
    }
    h->position += done;
    return done;
}

// libdvdread 7.1 also references the two entry points of libdvdcss's CPRM/CPPM reader (DVD-VR media). Reel has neither:
// "not protected that way" on init, and a read that always refuses.
int dvdcpxm_init(dvdcss_t h) { (void)h; return 0; }
int dvdcpxm_read(dvdcss_t h, void *buffer, int blocks, int flags) { (void)h; (void)buffer; (void)blocks; (void)flags; return -1; }

// MARK: - Disc checks

int reel_dvd_sector_is_scrambled(const uint8_t *s) {
    // Pack header 00 00 01 BA, then (in a data sector) the PES header at byte 14 or later; the scrambling bits live in the
    // first PES header's flags byte. A sector that does not start with a pack header cannot be judged.
    if (s[0] != 0 || s[1] != 0 || s[2] != 1 || s[3] != 0xBA) return 0;
    return (s[0x14] & 0x30) != 0;
}

int reel_pread_sectors(int fd, int64_t first_sector, int count, uint8_t *out) {
    int done = 0;
    while (done < count) {
        ssize_t n = pread(fd, out + (size_t)done * REEL_DVD_BLOCK, (size_t)(count - done) * REEL_DVD_BLOCK,
                          (off_t)((first_sector + done) * (int64_t)REEL_DVD_BLOCK));
        if (n < 0) { if (errno == EINTR) continue; return done > 0 ? done : -1; }
        if (n == 0) break;
        done += (int)(n / REEL_DVD_BLOCK);
        if (n % REEL_DVD_BLOCK) break;
    }
    return done;
}

// MARK: - Logging

static reel_disc_log_sink_t log_sink = NULL;
void reel_disc_set_log_sink(reel_disc_log_sink_t sink) { log_sink = sink; }

static void read_log(void *priv, dvd_logger_level_t level, const char *format, va_list args) {
    (void)priv; (void)level;
    char line[512];
    vsnprintf(line, sizeof(line), format, args);
    if (log_sink) log_sink(line);
}

static void nav_log(void *priv, dvdnav_logger_level_t level, const char *format, va_list args) {
    (void)priv; (void)level;
    char line[512];
    vsnprintf(line, sizeof(line), format, args);
    if (log_sink) log_sink(line);
}

static const dvd_logger_cb read_callbacks = { read_log };
static const dvdnav_logger_cb nav_callbacks = { nav_log };
const dvd_logger_cb *reel_dvdread_logger(void) { return &read_callbacks; }
const dvdnav_logger_cb *reel_dvdnav_logger(void) { return &nav_callbacks; }

// MARK: - The Blu-ray library loads nothing from outside the app

// libbluray looks for helper libraries on its own when a disc says it is protected or carries Java titles: by plain name, in a shared folder outside the app,
// and wherever a Java runtime is registered. Reel plays unprotected discs and no Java titles, and bundles none of these helpers, so anything found there would
// be somebody else's code running inside Reel. The library takes the place to look from these variables first and, given one, looks nowhere else; they are
// set here, when this module is loaded (before any disc is opened), to places only the system can write: a system library that is not such a helper, which
// the Blu-ray library opens, finds unsuitable and gives up on, and an empty system folder. A value inherited from the starting program is replaced.
// tools/bundle-dylibs.sh takes the shared folder out of the bundled library as well.
static int reel_disc_library_state = 0;

__attribute__((constructor)) static void reel_disc_library_lockdown(void) {
    int failed = setenv("LIBAACS_PATH", "/usr/lib/libSystem.B", 1);
    failed |= setenv("LIBBDPLUS_PATH", "/usr/lib/libSystem.B", 1);
    failed |= setenv("JAVA_HOME", "/var/empty", 1);
    // The Java part is given by this too; never a class path from outside.
    failed |= unsetenv("LIBBLURAY_CP");
    reel_disc_library_state = failed ? -1 : 1;
}

int reel_disc_library_locked(void) { return reel_disc_library_state; }
