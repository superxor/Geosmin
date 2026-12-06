#ifndef CSACD_H
#define CSACD_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

#define CSACD_DSD_FRAME_BYTES 4704   /* 4704 bytes per channel per 1/75s DSD64 frame */
#define CSACD_MAX_TRACKS      255
#define CSACD_TEXT_MAX        256

typedef struct {
    int track_number;          /* 1-based */
    uint32_t start_lsn;
    uint32_t length_lsn;
    double start_seconds;
    double duration_seconds;
    char title[CSACD_TEXT_MAX];
    char performer[CSACD_TEXT_MAX];
    char composer[CSACD_TEXT_MAX];
    char arranger[CSACD_TEXT_MAX];
} csacd_track_info_t;

typedef struct {
    int sector_size;           /* 2048 or 2064 */
    int sector_header_offset;  /* 0 or 12 */
    int is_dst;                /* 1 if DST-compressed, 0 if raw DSD */
    int frame_format;          /* 0=DST, 2=DSD 3-in-14, 3=DSD 1-in-16 */
    int channels;              /* 2 for stereo area */
    int sample_rate;           /* 2822400 */
    int track_count;
    uint32_t area_start_lsn;
    uint32_t area_end_lsn;
    char album_title[CSACD_TEXT_MAX];
    char album_artist[CSACD_TEXT_MAX];
    char album_publisher[CSACD_TEXT_MAX];
    char disc_genre[64];
    int year;
    csacd_track_info_t tracks[CSACD_MAX_TRACKS];
} csacd_disc_info_t;

typedef struct csacd_reader csacd_reader_t;

/* Returns 1 if path is a valid SACD ISO with a 2-channel stereo area, else 0. */
int csacd_is_sacd_iso(const char *path);

/* Parses ScarletBook Master TOC and 2-channel stereo Area TOC. Returns 0 on success. */
int csacd_probe_iso(const char *path, csacd_disc_info_t *out_info);

/* Opens a specific 1-based stereo track from an SACD ISO for streaming DSD64. */
csacd_reader_t *csacd_open_track(const char *path, int track_number, char *err_buf, size_t err_len);

/* Reads up to `max_bytes` DSD bytes per channel into `left` and `right` (MSB-first).
   Returns bytes produced per channel (0 at track EOF, <0 on error). */
int csacd_read_dsd(csacd_reader_t *reader, uint8_t *left, uint8_t *right, int max_bytes);

/* Seeks within the opened track to `seconds` (track-relative). Returns 0 on success. */
int csacd_seek(csacd_reader_t *reader, double seconds);

/* Track duration and current position in seconds. */
double csacd_get_duration(const csacd_reader_t *reader);
double csacd_get_position(const csacd_reader_t *reader);

/* Closes reader and frees resources. */
void csacd_close(csacd_reader_t *reader);

/* Low-level DST frame decoder (ISO/IEC 14496-3 Subpart 10):
   Decodes one DST frame (stereo, 2 channels) into planar DSD64 buffers
   `left[4704]` and `right[4704]` (MSB-first). Returns 0 on success. */
int csacd_dst_decode_frame(
    const uint8_t *dst_data,
    size_t dst_size,
    int channels,
    uint8_t *out_left,
    uint8_t *out_right
);

#ifdef __cplusplus
}
#endif

#endif /* CSACD_H */
