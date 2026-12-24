// Swift-facing view of the disc libraries: libdvdread and libdvdnav (DVD-Video), libbluray (Blu-ray).
// libdvdread and libdvdnav are linked statically so that libdvdread's reads go through the plain-file
// reader in shim.c (see there) and nothing in the app can unscramble a protected disc.
#ifndef REEL_CDISC_SHIM_H
#define REEL_CDISC_SHIM_H

#include <stdint.h>
#include <dvdread/dvd_reader.h>
#include <dvdread/ifo_types.h>
#include <dvdread/ifo_read.h>
#include <dvdread/nav_types.h>
#include <dvdread/nav_read.h>
#include <dvdnav/dvdnav.h>
#include <dvdnav/dvdnav_events.h>
#include <libbluray/bluray.h>
#include <libbluray/clpi_data.h>
#include <libbluray/log_control.h>
#include <libbluray/meta_data.h>
#include <udfread/udfread.h>

/// Bytes of one DVD sector.
#define REEL_DVD_BLOCK 2048

/// A scrambled sector carries the "scrambling control" bits of its PES header (byte 20, bits 4-5; the sector's pack header and
/// system header precede it in navigation packs, which are never scrambled). 1 when this sector of a VOB is scrambled.
int reel_dvd_sector_is_scrambled(const uint8_t *sector);

/// Reads sectors of an image file or a VOB for the disc check without involving libdvdread (a plain pread loop).
/// Returns the number of whole sectors read, or -1.
int reel_pread_sectors(int fd, int64_t first_sector, int count, uint8_t *out);

/// libdvdread and libdvdnav log through va_list callbacks, which Swift cannot write; these C ones format the line and hand it to a sink.
typedef void (*reel_disc_log_sink_t)(const char *line);
void reel_disc_set_log_sink(reel_disc_log_sink_t sink);
const dvd_logger_cb *reel_dvdread_logger(void);
const dvdnav_logger_cb *reel_dvdnav_logger(void);

/// A disc open in libdvdnav, behind a guard (guard.c): where libdvdnav would end the app over a command it does not accept, the call fails and the disc is
/// stopped (every later call fails too). Swift uses only these, never the dvdnav_ calls that take a dvdnav_t.
typedef struct reel_dvdnav_s reel_dvdnav_t;
reel_dvdnav_t *reel_dvdnav_open(const char *path, const dvdnav_logger_cb *logger);
void reel_dvdnav_close(reel_dvdnav_t *d);
int reel_dvdnav_stopped(reel_dvdnav_t *d, char *reason, int capacity);
pci_t *reel_dvdnav_get_current_nav_pci(reel_dvdnav_t *d);
dvdnav_status_t reel_dvdnav_set_readahead_flag(reel_dvdnav_t *d, int32_t on);
dvdnav_status_t reel_dvdnav_set_PGC_positioning_flag(reel_dvdnav_t *d, int32_t on);
dvdnav_status_t reel_dvdnav_get_title_string(reel_dvdnav_t *d, const char **text);
dvdnav_status_t reel_dvdnav_get_next_block(reel_dvdnav_t *d, uint8_t *block, int32_t *event, int32_t *length);
dvdnav_status_t reel_dvdnav_reset(reel_dvdnav_t *d);
dvdnav_status_t reel_dvdnav_title_play(reel_dvdnav_t *d, int32_t title);
dvdnav_status_t reel_dvdnav_top_pg_search(reel_dvdnav_t *d);
dvdnav_status_t reel_dvdnav_menu_call(reel_dvdnav_t *d, DVDMenuID_t menu);
dvdnav_status_t reel_dvdnav_go_up(reel_dvdnav_t *d);
dvdnav_status_t reel_dvdnav_get_position(reel_dvdnav_t *d, uint32_t *position, uint32_t *total);
dvdnav_status_t reel_dvdnav_sector_search(reel_dvdnav_t *d, int64_t offset, int32_t origin);
dvdnav_status_t reel_dvdnav_time_search(reel_dvdnav_t *d, uint64_t time);
dvdnav_status_t reel_dvdnav_wait_skip(reel_dvdnav_t *d);
dvdnav_status_t reel_dvdnav_still_skip(reel_dvdnav_t *d);
dvdnav_status_t reel_dvdnav_current_title_info(reel_dvdnav_t *d, int32_t *title, int32_t *part);
dvdnav_status_t reel_dvdnav_get_current_highlight(reel_dvdnav_t *d, int32_t *button);
dvdnav_status_t reel_dvdnav_get_number_of_angles(reel_dvdnav_t *d, int32_t title, int32_t *angles);
dvdnav_status_t reel_dvdnav_get_angle_info(reel_dvdnav_t *d, int32_t *current, int32_t *total);
dvdnav_status_t reel_dvdnav_angle_change(reel_dvdnav_t *d, int32_t angle);
dvdnav_status_t reel_dvdnav_upper_button_select(reel_dvdnav_t *d, pci_t *pci);
dvdnav_status_t reel_dvdnav_lower_button_select(reel_dvdnav_t *d, pci_t *pci);
dvdnav_status_t reel_dvdnav_left_button_select(reel_dvdnav_t *d, pci_t *pci);
dvdnav_status_t reel_dvdnav_right_button_select(reel_dvdnav_t *d, pci_t *pci);
dvdnav_status_t reel_dvdnav_button_select(reel_dvdnav_t *d, pci_t *pci, int32_t button);
dvdnav_status_t reel_dvdnav_button_activate(reel_dvdnav_t *d, pci_t *pci);
dvdnav_status_t reel_dvdnav_button_select_and_activate(reel_dvdnav_t *d, pci_t *pci, int32_t button);
dvdnav_status_t reel_dvdnav_mouse_select(reel_dvdnav_t *d, pci_t *pci, int32_t x, int32_t y);
dvdnav_status_t reel_dvdnav_mouse_activate(reel_dvdnav_t *d, pci_t *pci, int32_t x, int32_t y);
int64_t reel_dvdnav_get_current_time(reel_dvdnav_t *d);
uint32_t reel_dvdnav_describe_title_chapters(reel_dvdnav_t *d, int32_t title, uint64_t **times, uint64_t *duration);
int8_t reel_dvdnav_is_domain_fp(reel_dvdnav_t *d);
int8_t reel_dvdnav_is_domain_vmgm(reel_dvdnav_t *d);
int8_t reel_dvdnav_is_domain_vtsm(reel_dvdnav_t *d);
int8_t reel_dvdnav_is_domain_vts(reel_dvdnav_t *d);

/// 1 when the Blu-ray library was kept from looking for helper libraries outside the app (done when this module loads).
int reel_disc_library_locked(void);

#endif
