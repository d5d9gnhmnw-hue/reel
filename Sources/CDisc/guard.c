// libdvdnav checks what a disc tells it with assert(): one command the standard does not allow in that place (a title that jumps with JumpTT, a program
// chain that is not there) ends the whole app, with every window and every recording. Here such a stop ends the disc only.
//
// Every call goes through a guard of its own. libdvdnav is linked statically, so its __assert_rtn and abort are the two below: inside a guarded call they
// jump back to it, the disc is marked as stopped and the call reports an error; anywhere else they do what the system's do. A stop leaves libdvdnav's own
// lock taken, so each disc has a lock here, taken around every call (for as long as libdvdnav takes its own): nobody can wait for the lost one. For the same
// reason a stopped disc is not closed by dvdnav_close (it takes that lock): its files, which shim.c opened, are closed here, so that the disc can be
// ejected, and a little memory is left.
#include "shim.h"
#include <assert.h>
#include <dlfcn.h>
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

struct reel_dvdnav_s {
    dvdnav_t *nav;
    pthread_mutex_t lock;
    int stopped;
    char reason[240];
    int files[64];                 // open files of this disc
    int file_count;
};

static _Thread_local reel_dvdnav_t *inside;
static _Thread_local jmp_buf way_back;

// Called by the sector reader (shim.c), which runs inside the guarded call and so under the disc's lock.
void reel_guard_opened(int fd) {
    if (inside && inside->file_count < 64) inside->files[inside->file_count++] = fd;
}

void reel_guard_closed(int fd) {
    if (!inside) return;
    for (int i = 0; i < inside->file_count; i++) {
        if (inside->files[i] == fd) { inside->files[i] = inside->files[--inside->file_count]; return; }
    }
}

static void stop_disc(const char *where, const char *what) {
    reel_dvdnav_t *d = inside;
    if (!d) return;
    inside = NULL;
    d->stopped = 1;
    snprintf(d->reason, sizeof(d->reason), "%s: %s", where ? where : "libdvdnav", what ? what : "stopped");
    _longjmp(way_back, 1);
}

/// The system's own, by its library: a plain lookup would find the two below again. (They cannot be hidden: the build joins this module's objects first, which
/// makes hidden names private to it. No other library is affected, each is bound to the system's by name and library.)
static void *system_symbol(const char *name) {
    void *library = dlopen("/usr/lib/libSystem.B.dylib", RTLD_LAZY | RTLD_NOLOAD);
    void *symbol = library ? dlsym(library, name) : NULL;
    return symbol == (void *)__assert_rtn || symbol == (void *)abort ? NULL : symbol;
}

__attribute__((noreturn)) void __assert_rtn(const char *function, const char *file, int line, const char *expression) {
    stop_disc(function, expression);
    void (*system_assert)(const char *, const char *, int, const char *) = (void (*)(const char *, const char *, int, const char *))system_symbol("__assert_rtn");
    if (system_assert) system_assert(function, file, line, expression);
    __builtin_trap();
}

__attribute__((noreturn)) void abort(void) {
    stop_disc("libdvdnav", "abort");
    void (*system_abort)(void) = (void (*)(void))system_symbol("abort");
    if (system_abort) system_abort();
    __builtin_trap();
}

#define GUARDED(TYPE, FAILED, CALL)                    \
    if (!d) return FAILED;                             \
    pthread_mutex_lock(&d->lock);                      \
    if (!d->stopped && _setjmp(way_back) == 0) {       \
        inside = d;                                    \
        TYPE result = CALL;                            \
        inside = NULL;                                 \
        pthread_mutex_unlock(&d->lock);                \
        return result;                                 \
    }                                                  \
    pthread_mutex_unlock(&d->lock);                    \
    return FAILED;

static dvdnav_status_t open_guarded(reel_dvdnav_t *d, const char *path, const dvdnav_logger_cb *logger) {
    GUARDED(dvdnav_status_t, DVDNAV_STATUS_ERR, dvdnav_open2(&d->nav, NULL, logger, path))
}

static dvdnav_status_t close_guarded(reel_dvdnav_t *d) { GUARDED(dvdnav_status_t, DVDNAV_STATUS_ERR, dvdnav_close(d->nav)) }

static void discard(reel_dvdnav_t *d) {
    if (d->stopped) for (int i = 0; i < d->file_count; i++) close(d->files[i]);
    pthread_mutex_destroy(&d->lock);
    free(d);
}

reel_dvdnav_t *reel_dvdnav_open(const char *path, const dvdnav_logger_cb *logger) {
    reel_dvdnav_t *d = calloc(1, sizeof(*d));
    if (!d) return NULL;
    // Fair: the reading thread takes the lock again at once, and with the usual kind a key or a click in a menu waited for many reads of a slow drive, not one.
    pthread_mutexattr_t fair;
    pthread_mutexattr_init(&fair);
    pthread_mutexattr_setpolicy_np(&fair, PTHREAD_MUTEX_POLICY_FAIRSHARE_NP);
    pthread_mutex_init(&d->lock, &fair);
    pthread_mutexattr_destroy(&fair);
    if (open_guarded(d, path, logger) == DVDNAV_STATUS_OK && d->nav) return d;
    discard(d);
    return NULL;
}

void reel_dvdnav_close(reel_dvdnav_t *d) {
    if (!d) return;
    close_guarded(d);
    discard(d);
}

int reel_dvdnav_stopped(reel_dvdnav_t *d, char *reason, int capacity) {
    if (!d) return 0;
    pthread_mutex_lock(&d->lock);
    int stopped = d->stopped;
    if (stopped && reason && capacity > 0) strlcpy(reason, d->reason, (size_t)capacity);
    pthread_mutex_unlock(&d->lock);
    return stopped;
}

/// No lock and no check in the library either; the packet stays readable after a stop. The same for a button under the pointer: the window asks for it
/// at every move of the mouse and must not wait for a slow drive.
pci_t *reel_dvdnav_get_current_nav_pci(reel_dvdnav_t *d) { return d ? dvdnav_get_current_nav_pci(d->nav) : NULL; }
dvdnav_status_t reel_dvdnav_button_select(reel_dvdnav_t *d, pci_t *pci, int32_t button) { return d ? dvdnav_button_select(d->nav, pci, button) : DVDNAV_STATUS_ERR; }

#define STATUS(CALL) { GUARDED(dvdnav_status_t, DVDNAV_STATUS_ERR, CALL) }
dvdnav_status_t reel_dvdnav_set_readahead_flag(reel_dvdnav_t *d, int32_t on) STATUS(dvdnav_set_readahead_flag(d->nav, on))
dvdnav_status_t reel_dvdnav_set_PGC_positioning_flag(reel_dvdnav_t *d, int32_t on) STATUS(dvdnav_set_PGC_positioning_flag(d->nav, on))
dvdnav_status_t reel_dvdnav_get_title_string(reel_dvdnav_t *d, const char **text) STATUS(dvdnav_get_title_string(d->nav, text))
dvdnav_status_t reel_dvdnav_get_next_block(reel_dvdnav_t *d, uint8_t *block, int32_t *event, int32_t *length) STATUS(dvdnav_get_next_block(d->nav, block, event, length))
dvdnav_status_t reel_dvdnav_reset(reel_dvdnav_t *d) STATUS(dvdnav_reset(d->nav))
dvdnav_status_t reel_dvdnav_title_play(reel_dvdnav_t *d, int32_t title) STATUS(dvdnav_title_play(d->nav, title))
dvdnav_status_t reel_dvdnav_top_pg_search(reel_dvdnav_t *d) STATUS(dvdnav_top_pg_search(d->nav))
dvdnav_status_t reel_dvdnav_menu_call(reel_dvdnav_t *d, DVDMenuID_t menu) STATUS(dvdnav_menu_call(d->nav, menu))
dvdnav_status_t reel_dvdnav_go_up(reel_dvdnav_t *d) STATUS(dvdnav_go_up(d->nav))
dvdnav_status_t reel_dvdnav_get_position(reel_dvdnav_t *d, uint32_t *position, uint32_t *total) STATUS(dvdnav_get_position(d->nav, position, total))
dvdnav_status_t reel_dvdnav_sector_search(reel_dvdnav_t *d, int64_t offset, int32_t origin) STATUS(dvdnav_sector_search(d->nav, offset, origin))
dvdnav_status_t reel_dvdnav_time_search(reel_dvdnav_t *d, uint64_t time) STATUS(dvdnav_time_search(d->nav, time))
dvdnav_status_t reel_dvdnav_wait_skip(reel_dvdnav_t *d) STATUS(dvdnav_wait_skip(d->nav))
dvdnav_status_t reel_dvdnav_still_skip(reel_dvdnav_t *d) STATUS(dvdnav_still_skip(d->nav))
dvdnav_status_t reel_dvdnav_current_title_info(reel_dvdnav_t *d, int32_t *title, int32_t *part) STATUS(dvdnav_current_title_info(d->nav, title, part))
dvdnav_status_t reel_dvdnav_get_current_highlight(reel_dvdnav_t *d, int32_t *button) STATUS(dvdnav_get_current_highlight(d->nav, button))
dvdnav_status_t reel_dvdnav_get_number_of_angles(reel_dvdnav_t *d, int32_t title, int32_t *angles) STATUS(dvdnav_get_number_of_angles(d->nav, title, angles))
dvdnav_status_t reel_dvdnav_get_angle_info(reel_dvdnav_t *d, int32_t *current, int32_t *total) STATUS(dvdnav_get_angle_info(d->nav, current, total))
dvdnav_status_t reel_dvdnav_angle_change(reel_dvdnav_t *d, int32_t angle) STATUS(dvdnav_angle_change(d->nav, angle))
dvdnav_status_t reel_dvdnav_upper_button_select(reel_dvdnav_t *d, pci_t *pci) STATUS(dvdnav_upper_button_select(d->nav, pci))
dvdnav_status_t reel_dvdnav_lower_button_select(reel_dvdnav_t *d, pci_t *pci) STATUS(dvdnav_lower_button_select(d->nav, pci))
dvdnav_status_t reel_dvdnav_left_button_select(reel_dvdnav_t *d, pci_t *pci) STATUS(dvdnav_left_button_select(d->nav, pci))
dvdnav_status_t reel_dvdnav_right_button_select(reel_dvdnav_t *d, pci_t *pci) STATUS(dvdnav_right_button_select(d->nav, pci))
dvdnav_status_t reel_dvdnav_button_activate(reel_dvdnav_t *d, pci_t *pci) STATUS(dvdnav_button_activate(d->nav, pci))
dvdnav_status_t reel_dvdnav_button_select_and_activate(reel_dvdnav_t *d, pci_t *pci, int32_t button) STATUS(dvdnav_button_select_and_activate(d->nav, pci, button))
dvdnav_status_t reel_dvdnav_mouse_select(reel_dvdnav_t *d, pci_t *pci, int32_t x, int32_t y) STATUS(dvdnav_mouse_select(d->nav, pci, x, y))
dvdnav_status_t reel_dvdnav_mouse_activate(reel_dvdnav_t *d, pci_t *pci, int32_t x, int32_t y) STATUS(dvdnav_mouse_activate(d->nav, pci, x, y))

int64_t reel_dvdnav_get_current_time(reel_dvdnav_t *d) { GUARDED(int64_t, 0, dvdnav_get_current_time(d->nav)) }
uint32_t reel_dvdnav_describe_title_chapters(reel_dvdnav_t *d, int32_t title, uint64_t **times, uint64_t *duration) {
    GUARDED(uint32_t, 0, dvdnav_describe_title_chapters(d->nav, title, times, duration))
}
int8_t reel_dvdnav_is_domain_fp(reel_dvdnav_t *d) { GUARDED(int8_t, 0, dvdnav_is_domain_fp(d->nav)) }
int8_t reel_dvdnav_is_domain_vmgm(reel_dvdnav_t *d) { GUARDED(int8_t, 0, dvdnav_is_domain_vmgm(d->nav)) }
int8_t reel_dvdnav_is_domain_vtsm(reel_dvdnav_t *d) { GUARDED(int8_t, 0, dvdnav_is_domain_vtsm(d->nav)) }
int8_t reel_dvdnav_is_domain_vts(reel_dvdnav_t *d) { GUARDED(int8_t, 0, dvdnav_is_domain_vts(d->nav)) }
