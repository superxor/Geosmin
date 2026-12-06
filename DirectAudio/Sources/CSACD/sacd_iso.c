/*
 * MIT License
 * Copyright (c) 2026 superxor
 *
 * ScarletBook SACD ISO parser, 2-channel stereo Area TOC reader, audio sector
 * packet demuxer (uncompressed DSD and DST), and track-scoped streaming reader.
 */

#include "include/csacd.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define SACD_LSN_MTOC      510
#define SACD_SECTOR_DATA   2048
#define SACD_MAX_FRAME_BUF (65536 * 2)

static inline uint16_t be16(const uint8_t *p) {
    return (uint16_t)(((uint16_t)p[0] << 8) | p[1]);
}

static inline uint32_t be32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}

static int read_sector(FILE *fp, int sec_size, int hdr_off, uint32_t lsn, uint8_t *buf) {
    off_t offset = (off_t)lsn * (off_t)sec_size + (off_t)hdr_off;
    if (fseeko(fp, offset, SEEK_SET) != 0) return -1;
    if (fread(buf, 1, SACD_SECTOR_DATA, fp) != SACD_SECTOR_DATA) return -1;
    return 0;
}

static int detect_sector_layout(FILE *fp, int *out_sec_size, int *out_hdr_off) {
    uint8_t buf[SACD_SECTOR_DATA];
    const int sizes[2] = { 2048, 2064 };
    const int offs[2] = { 0, 12 };
    for (int i = 0; i < 2; i++) {
        if (read_sector(fp, sizes[i], offs[i], SACD_LSN_MTOC, buf) == 0 &&
            memcmp(buf, "SACDMTOC", 8) == 0) {
            *out_sec_size = sizes[i];
            *out_hdr_off = offs[i];
            return 0;
        }
    }
    return -1;
}

static void copy_cstr(char *dst, size_t dst_len, const uint8_t *src, size_t max_src) {
    if (!dst || dst_len == 0) return;
    dst[0] = '\0';
    if (!src || max_src == 0) return;
    size_t n = 0;
    while (n < max_src && n + 1 < dst_len && src[n] != '\0') {
        dst[n] = (char)src[n];
        n++;
    }
    /* Trim trailing spaces */
    while (n > 0 && dst[n - 1] == ' ') n--;
    dst[n] = '\0';
}

static double timecode_to_seconds(uint8_t mins, uint8_t secs, uint8_t frames) {
    return (double)mins * 60.0 + (double)secs + (double)frames / 75.0;
}

int csacd_is_sacd_iso(const char *path) {
    if (!path) return 0;
    FILE *fp = fopen(path, "rb");
    if (!fp) return 0;
    int sec_size = 0, hdr_off = 0;
    int ok = (detect_sector_layout(fp, &sec_size, &hdr_off) == 0);
    if (ok) {
        uint8_t mtoc[SACD_SECTOR_DATA];
        if (read_sector(fp, sec_size, hdr_off, SACD_LSN_MTOC, mtoc) == 0) {
            uint32_t area1 = be32(mtoc + 64);
            ok = (area1 != 0);
        } else {
            ok = 0;
        }
    }
    fclose(fp);
    return ok ? 1 : 0;
}

int csacd_probe_iso(const char *path, csacd_disc_info_t *out_info) {
    if (!path || !out_info) return -1;
    memset(out_info, 0, sizeof(*out_info));

    FILE *fp = fopen(path, "rb");
    if (!fp) return -1;

    int sec_size = 0, hdr_off = 0;
    if (detect_sector_layout(fp, &sec_size, &hdr_off) != 0) {
        fclose(fp);
        return -1;
    }
    out_info->sector_size = sec_size;
    out_info->sector_header_offset = hdr_off;

    uint8_t mtoc[SACD_SECTOR_DATA];
    if (read_sector(fp, sec_size, hdr_off, SACD_LSN_MTOC, mtoc) != 0) {
        fclose(fp);
        return -1;
    }

    /* Disc creation year at bytes 120..121 (big-endian) in Master TOC */
    int year = (int)be16(mtoc + 120);
    if (year >= 1900 && year <= 2100) {
        out_info->year = year;
    }

    /* Master Text at LSN 511 */
    uint8_t mtext[SACD_SECTOR_DATA];
    if (read_sector(fp, sec_size, hdr_off, SACD_LSN_MTOC + 1, mtext) == 0 &&
        memcmp(mtext, "SACDText", 8) == 0) {
        uint16_t album_title_ptr = be16(mtext + 16);
        uint16_t album_artist_ptr = be16(mtext + 18);
        uint16_t album_pub_ptr = be16(mtext + 20);
        uint16_t disc_title_ptr = be16(mtext + 24);
        uint16_t disc_artist_ptr = be16(mtext + 26);

        uint16_t title_ptr = album_title_ptr ? album_title_ptr : disc_title_ptr;
        uint16_t artist_ptr = album_artist_ptr ? album_artist_ptr : disc_artist_ptr;
        if (title_ptr > 0 && title_ptr < SACD_SECTOR_DATA) {
            copy_cstr(out_info->album_title, sizeof(out_info->album_title), mtext + title_ptr, SACD_SECTOR_DATA - title_ptr);
        }
        if (artist_ptr > 0 && artist_ptr < SACD_SECTOR_DATA) {
            copy_cstr(out_info->album_artist, sizeof(out_info->album_artist), mtext + artist_ptr, SACD_SECTOR_DATA - artist_ptr);
        }
        if (album_pub_ptr > 0 && album_pub_ptr < SACD_SECTOR_DATA) {
            copy_cstr(out_info->album_publisher, sizeof(out_info->album_publisher), mtext + album_pub_ptr, SACD_SECTOR_DATA - album_pub_ptr);
        }
    }

    /* 2-Channel Stereo Area TOC pointer in Master TOC */
    uint32_t area1_start = be32(mtoc + 64);
    if (area1_start == 0) {
        fclose(fp);
        return -2;
    }

    uint8_t atoc_hdr[SACD_SECTOR_DATA];
    if (read_sector(fp, sec_size, hdr_off, area1_start, atoc_hdr) != 0 ||
        memcmp(atoc_hdr, "TWOCHTOC", 8) != 0) {
        fclose(fp);
        return -3;
    }

    uint16_t atoc_sectors = be16(atoc_hdr + 10);
    if (atoc_sectors < 3 || atoc_sectors > 256) atoc_sectors = 40;

    uint8_t *atoc = (uint8_t *)calloc((size_t)atoc_sectors, SACD_SECTOR_DATA);
    if (!atoc) {
        fclose(fp);
        return -4;
    }
    memcpy(atoc, atoc_hdr, SACD_SECTOR_DATA);
    for (uint16_t s = 1; s < atoc_sectors; s++) {
        if (read_sector(fp, sec_size, hdr_off, area1_start + s, atoc + (size_t)s * SACD_SECTOR_DATA) != 0) {
            break;
        }
    }

    uint8_t fs_code = atoc[20];
    int frame_fmt = atoc[21] & 0x0F;
    int ch_count = atoc[32];
    int track_count = atoc[69];
    uint32_t track_start = be32(atoc + 72);
    uint32_t track_end = be32(atoc + 76);

    if (fs_code != 4 || ch_count != 2 || track_count <= 0 || track_count > CSACD_MAX_TRACKS) {
        free(atoc);
        fclose(fp);
        return -5;
    }

    out_info->sample_rate = 2822400;
    out_info->channels = 2;
    out_info->frame_format = frame_fmt;
    out_info->is_dst = (frame_fmt == 0) ? 1 : 0;
    out_info->track_count = track_count;
    out_info->area_start_lsn = track_start;
    out_info->area_end_lsn = track_end;

    for (int i = 0; i < track_count; i++) {
        out_info->tracks[i].track_number = i + 1;
    }

    /* Scan Area TOC sectors for SACDTRL1, SACDTRL2, and SACDTTxt */
    size_t atoc_bytes = (size_t)atoc_sectors * SACD_SECTOR_DATA;
    for (uint16_t s = 1; s < atoc_sectors; s++) {
        const uint8_t *sec = atoc + (size_t)s * SACD_SECTOR_DATA;
        if (memcmp(sec, "SACDTRL1", 8) == 0) {
            for (int i = 0; i < track_count; i++) {
                out_info->tracks[i].start_lsn = be32(sec + 8 + i * 4);
                out_info->tracks[i].length_lsn = be32(sec + 8 + 255 * 4 + i * 4);
            }
        } else if (memcmp(sec, "SACDTRL2", 8) == 0) {
            for (int i = 0; i < track_count; i++) {
                const uint8_t *st = sec + 8 + i * 4;
                const uint8_t *dt = sec + 8 + 255 * 4 + i * 4;
                out_info->tracks[i].start_seconds = timecode_to_seconds(st[0], st[1], st[2]);
                out_info->tracks[i].duration_seconds = timecode_to_seconds(dt[0], dt[1], dt[2]);
            }
        } else if (memcmp(sec, "SACDTTxt", 8) == 0) {
            size_t ttxt_base = (size_t)s * SACD_SECTOR_DATA;
            size_t ttxt_avail = atoc_bytes - ttxt_base;
            for (int i = 0; i < track_count; i++) {
                uint16_t ptr = be16(sec + 8 + i * 2);
                if (ptr == 0 || (size_t)ptr >= ttxt_avail) continue;
                const uint8_t *p = sec + ptr;
                const uint8_t *end = sec + ttxt_avail;
                if (p >= end) continue;
                int item_count = *p++;
                for (int item = 0; item < item_count && p < end; item++) {
                    while (p < end && *p == 0x00) p++;
                    if (p + 2 > end) break;
                    uint8_t item_type = p[0];
                    p += 2; /* skip item_type and 0x20 delimiter */
                    const uint8_t *str_start = p;
                    while (p < end && *p != '\0') p++;
                    size_t slen = (size_t)(p - str_start);
                    if (p < end) p++; /* skip NUL */

                    /* ScarletBook Track Text item types:
                       0x01 = Title, 0x02 = Performer, 0x03 = Songwriter,
                       0x04 = Composer, 0x05 = Arranger */
                    if (item_type == 0x01 && out_info->tracks[i].title[0] == '\0') {
                        copy_cstr(out_info->tracks[i].title, CSACD_TEXT_MAX, str_start, slen);
                    } else if (item_type == 0x02 && out_info->tracks[i].performer[0] == '\0') {
                        copy_cstr(out_info->tracks[i].performer, CSACD_TEXT_MAX, str_start, slen);
                    } else if (item_type == 0x04 && out_info->tracks[i].composer[0] == '\0') {
                        copy_cstr(out_info->tracks[i].composer, CSACD_TEXT_MAX, str_start, slen);
                    } else if (item_type == 0x05 && out_info->tracks[i].arranger[0] == '\0') {
                        copy_cstr(out_info->tracks[i].arranger, CSACD_TEXT_MAX, str_start, slen);
                    }
                }
            }
        }
    }

    free(atoc);
    fclose(fp);
    return 0;
}

/* ============================================================================
 * Streaming SACD Track Reader
 * ============================================================================ */

struct csacd_reader {
    FILE *fp;
    csacd_disc_info_t disc;
    csacd_track_info_t track;

    uint32_t cur_lsn;
    uint32_t end_lsn; /* exclusive */

    /* DST frame assembly buffer across sectors */
    uint8_t dst_buf[SACD_MAX_FRAME_BUF];
    size_t dst_len;
    int dst_in_frame;

    /* Pending packets in the current sector */
    uint8_t sector_buf[SACD_SECTOR_DATA];
    int pkt_count;
    int pkt_index;
    struct {
        int frame_start;
        int data_type;
        int offset;
        int length;
    } pkts[8];

    /* Decoded DSD64 output buffer (1 frame = 4704 bytes per channel) */
    uint8_t dsd_left[CSACD_DSD_FRAME_BYTES];
    uint8_t dsd_right[CSACD_DSD_FRAME_BYTES];
    int dsd_avail;
    int dsd_pos;

    /* For uncompressed DSD sectors (frame_format 2/3) */
    int raw_dsd_carry_valid;
    uint8_t raw_dsd_carry;

    /* Playback position tracking */
    int64_t bytes_emitted;
    int64_t total_track_bytes;
};

static int load_next_sector(csacd_reader_t *r) {
    if (r->cur_lsn >= r->end_lsn) return 0; /* EOF */
    if (read_sector(r->fp, r->disc.sector_size, r->disc.sector_header_offset, r->cur_lsn, r->sector_buf) != 0) {
        return -1;
    }
    r->cur_lsn++;

    const uint8_t *sec = r->sector_buf;
    uint8_t hdr0 = sec[0];
    int pkt_cnt = (hdr0 >> 5) & 0x07;
    int frm_cnt = (hdr0 >> 2) & 0x07;
    int dst_enc = hdr0 & 0x01;

    int pos = 1;
    for (int i = 0; i < pkt_cnt; i++) {
        uint8_t b0 = sec[pos];
        uint8_t b1 = sec[pos + 1];
        r->pkts[i].frame_start = (b0 >> 7) & 1;
        r->pkts[i].data_type = (b0 >> 3) & 0x07;
        r->pkts[i].length = ((int)(b0 & 0x07) << 8) | b1;
        pos += 2;
    }
    pos += frm_cnt * (dst_enc ? 4 : 3);

    for (int i = 0; i < pkt_cnt; i++) {
        r->pkts[i].offset = pos;
        pos += r->pkts[i].length;
        if (pos > SACD_SECTOR_DATA) {
            r->pkts[i].length = SACD_SECTOR_DATA - r->pkts[i].offset;
            if (r->pkts[i].length < 0) r->pkts[i].length = 0;
        }
    }

    r->pkt_count = pkt_cnt;
    r->pkt_index = 0;
    return 1;
}

static int decode_next_dst_frame(csacd_reader_t *r) {
    while (1) {
        if (r->pkt_index >= r->pkt_count) {
            int st = load_next_sector(r);
            if (st < 0) return -1;
            if (st == 0) {
                /* Flush final assembled DST frame if present */
                if (r->dst_in_frame && r->dst_len > 0) {
                    int rc = csacd_dst_decode_frame(r->dst_buf, r->dst_len, 2, r->dsd_left, r->dsd_right);
                    r->dst_len = 0;
                    r->dst_in_frame = 0;
                    if (rc == 0) {
                        r->dsd_avail = CSACD_DSD_FRAME_BYTES;
                        r->dsd_pos = 0;
                        return 1;
                    }
                }
                return 0; /* EOF */
            }
        }

        while (r->pkt_index < r->pkt_count) {
            int pi = r->pkt_index++;
            int fstart = r->pkts[pi].frame_start;
            int dtype = r->pkts[pi].data_type;
            int off = r->pkts[pi].offset;
            int len = r->pkts[pi].length;
            if (dtype != 2 || len <= 0) continue; /* type 2 = audio */

            if (fstart && r->dst_in_frame && r->dst_len > 0) {
                /* Complete previous DST frame before starting the new one */
                int rc = csacd_dst_decode_frame(r->dst_buf, r->dst_len, 2, r->dsd_left, r->dsd_right);
                /* Start accumulating the new frame */
                r->dst_len = 0;
                if ((size_t)len <= sizeof(r->dst_buf)) {
                    memcpy(r->dst_buf, r->sector_buf + off, (size_t)len);
                    r->dst_len = (size_t)len;
                }
                r->dst_in_frame = 1;
                if (rc == 0) {
                    r->dsd_avail = CSACD_DSD_FRAME_BYTES;
                    r->dsd_pos = 0;
                    return 1;
                }
                /* If a corrupt frame failed, keep advancing */
                continue;
            }

            if (fstart) {
                r->dst_len = 0;
                r->dst_in_frame = 1;
            }
            if (r->dst_in_frame && r->dst_len + (size_t)len <= sizeof(r->dst_buf)) {
                memcpy(r->dst_buf + r->dst_len, r->sector_buf + off, (size_t)len);
                r->dst_len += (size_t)len;
            }
        }
    }
}

static int decode_next_raw_dsd_chunk(csacd_reader_t *r) {
    while (1) {
        if (r->pkt_index >= r->pkt_count) {
            int st = load_next_sector(r);
            if (st <= 0) return st;
        }
        while (r->pkt_index < r->pkt_count) {
            int pi = r->pkt_index++;
            if (r->pkts[pi].data_type != 2 || r->pkts[pi].length <= 0) continue;
            const uint8_t *src = r->sector_buf + r->pkts[pi].offset;
            int len = r->pkts[pi].length;
            int out_n = 0;
            int i = 0;
            if (r->raw_dsd_carry_valid && len > 0) {
                r->dsd_left[out_n] = r->raw_dsd_carry;
                r->dsd_right[out_n] = src[0];
                out_n++;
                i = 1;
                r->raw_dsd_carry_valid = 0;
            }
            while (i + 1 < len && out_n < CSACD_DSD_FRAME_BYTES) {
                r->dsd_left[out_n] = src[i];
                r->dsd_right[out_n] = src[i + 1];
                out_n++;
                i += 2;
            }
            if (i < len) {
                r->raw_dsd_carry = src[i];
                r->raw_dsd_carry_valid = 1;
            }
            if (out_n > 0) {
                r->dsd_avail = out_n;
                r->dsd_pos = 0;
                return 1;
            }
        }
    }
}

csacd_reader_t *csacd_open_track(const char *path, int track_number, char *err_buf, size_t err_len) {
    csacd_reader_t *r = (csacd_reader_t *)calloc(1, sizeof(csacd_reader_t));
    if (!r) {
        if (err_buf && err_len > 0) snprintf(err_buf, err_len, "Out of memory");
        return NULL;
    }

    if (csacd_probe_iso(path, &r->disc) != 0) {
        free(r);
        if (err_buf && err_len > 0) snprintf(err_buf, err_len, "Not a valid 2-channel SACD ISO");
        return NULL;
    }
    if (track_number < 1 || track_number > r->disc.track_count) {
        int max_tracks = r->disc.track_count;
        free(r);
        if (err_buf && err_len > 0) snprintf(err_buf, err_len, "SACD track %d out of range (1..%d)", track_number, max_tracks);
        return NULL;
    }

    FILE *fp = fopen(path, "rb");
    if (!fp) {
        free(r);
        if (err_buf && err_len > 0) snprintf(err_buf, err_len, "Couldn't open SACD ISO");
        return NULL;
    }

    r->fp = fp;
    r->track = r->disc.tracks[track_number - 1];
    r->cur_lsn = r->track.start_lsn;
    r->end_lsn = r->track.start_lsn + r->track.length_lsn;
    if (r->end_lsn > r->disc.area_end_lsn + 1 && r->disc.area_end_lsn > 0) {
        r->end_lsn = r->disc.area_end_lsn + 1;
    }
    r->total_track_bytes = (int64_t)(r->track.duration_seconds * (2822400.0 / 8.0));
    r->bytes_emitted = 0;
    return r;
}

int csacd_read_dsd(csacd_reader_t *r, uint8_t *left, uint8_t *right, int max_bytes) {
    if (!r || !left || !right || max_bytes <= 0) return 0;
    int produced = 0;

    while (produced < max_bytes) {
        if (r->dsd_pos >= r->dsd_avail) {
            int st = r->disc.is_dst ? decode_next_dst_frame(r) : decode_next_raw_dsd_chunk(r);
            if (st < 0) return produced > 0 ? produced : -1;
            if (st == 0) break; /* EOF */
        }
        int take = r->dsd_avail - r->dsd_pos;
        if (take > max_bytes - produced) take = max_bytes - produced;
        memcpy(left + produced, r->dsd_left + r->dsd_pos, (size_t)take);
        memcpy(right + produced, r->dsd_right + r->dsd_pos, (size_t)take);
        r->dsd_pos += take;
        produced += take;
        r->bytes_emitted += take;
    }

    return produced;
}

static int sector_first_timecode(csacd_reader_t *r, uint32_t lsn, double *out_sec) {
    uint8_t sec[SACD_SECTOR_DATA];
    if (read_sector(r->fp, r->disc.sector_size, r->disc.sector_header_offset, lsn, sec) != 0) return -1;
    uint8_t hdr0 = sec[0];
    int pkt_cnt = (hdr0 >> 5) & 0x07;
    int frm_cnt = (hdr0 >> 2) & 0x07;
    if (frm_cnt == 0) return 0;
    int pos = 1 + pkt_cnt * 2;
    if (pos + 3 >= SACD_SECTOR_DATA) return 0;
    *out_sec = timecode_to_seconds(sec[pos], sec[pos + 1], sec[pos + 2]);
    return 1;
}

int csacd_seek(csacd_reader_t *r, double seconds) {
    if (!r) return -1;
    if (seconds < 0) seconds = 0;
    if (r->track.duration_seconds > 0 && seconds > r->track.duration_seconds) {
        seconds = r->track.duration_seconds;
    }

    uint32_t lo = r->track.start_lsn;
    uint32_t hi = r->end_lsn > lo ? r->end_lsn - 1 : lo;
    double target_disc_sec = r->track.start_seconds + seconds;

    uint32_t target_lsn = lo;
    if (seconds > 0 && hi > lo) {
        /* Binary search on sector frame timecodes within [lo, hi] */
        uint32_t a = lo, b = hi;
        while (a + 8 < b) {
            uint32_t mid = a + (b - a) / 2;
            double tc = -1;
            int found = 0;
            for (uint32_t probe = mid; probe <= b && probe < mid + 8; probe++) {
                int st = sector_first_timecode(r, probe, &tc);
                if (st == 1) { found = 1; break; }
            }
            if (!found) break;
            if (tc < target_disc_sec) {
                a = mid;
            } else {
                b = mid;
            }
        }
        target_lsn = a;
    }

    r->cur_lsn = target_lsn;
    r->pkt_count = 0;
    r->pkt_index = 0;
    r->dst_len = 0;
    r->dst_in_frame = 0;
    r->dsd_avail = 0;
    r->dsd_pos = 0;
    r->raw_dsd_carry_valid = 0;
    r->bytes_emitted = (int64_t)(seconds * (2822400.0 / 8.0));
    return 0;
}

double csacd_get_duration(const csacd_reader_t *r) {
    return r ? r->track.duration_seconds : 0;
}

double csacd_get_position(const csacd_reader_t *r) {
    if (!r) return 0;
    return (double)r->bytes_emitted / (2822400.0 / 8.0);
}

void csacd_close(csacd_reader_t *r) {
    if (!r) return;
    if (r->fp) fclose(r->fp);
    free(r);
}
