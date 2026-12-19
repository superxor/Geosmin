/*
 * MIT License
 * Copyright (c) 2026 superxor
 *
 * Clean-room ISO/IEC 14496-3 Subpart 10 (DST - Direct Stream Transfer) decoder
 * outputting raw 1-bit stereo DSD64 frames (4704 bytes/channel, MSB-first).
 */

#include "include/csacd.h"
#include <stdlib.h>
#include <string.h>

#define DST_MAX_CH          6
#define DST_MAX_FSEGS       4
#define DST_MAX_PSEGS       8
#define DST_MIN_FSEG_LEN    1024
#define DST_MIN_PSEG_LEN    32
#define DST_MAX_FTABLES     (2 * DST_MAX_CH)
#define DST_MAX_PTABLES     (2 * DST_MAX_CH)
#define DST_MAX_PRED_ORDER  128
#define DST_MAX_PTABLE_LEN  64
#define DST_FRAME_BITS      (CSACD_DSD_FRAME_BYTES * 8) /* 37632 */

typedef struct {
    const uint8_t *data;
    size_t total_bits;
    size_t bit_pos;
} bitreader_t;

static inline void br_init(bitreader_t *br, const uint8_t *data, size_t size) {
    br->data = data;
    br->total_bits = size * 8;
    br->bit_pos = 0;
}

static inline int br_read1(bitreader_t *br) {
    if (br->bit_pos >= br->total_bits) return 0;
    size_t byte_idx = br->bit_pos >> 3;
    int bit_idx = 7 - (int)(br->bit_pos & 7);
    br->bit_pos++;
    return (br->data[byte_idx] >> bit_idx) & 1;
}

static inline uint32_t br_read(bitreader_t *br, int count) {
    uint32_t v = 0;
    for (int i = 0; i < count; i++) {
        v = (v << 1) | (uint32_t)br_read1(br);
    }
    return v;
}

static inline int32_t br_read_signed(bitreader_t *br, int count) {
    uint32_t v = br_read(br, count);
    if (count > 0 && count < 32 && (v & (1u << (count - 1)))) {
        v |= (~0u << count);
    }
    return (int32_t)v;
}

static inline int log2_round_up(int x) {
    int bits = 0;
    int val = 1;
    while (val < x) {
        val <<= 1;
        bits++;
    }
    return bits;
}

/* Rice decoding per ISO/IEC 14496-3 Subpart 10 */
static int rice_decode(bitreader_t *br, int m) {
    int unary = 0;
    while (br->bit_pos < br->total_bits && br_read1(br) == 0) {
        unary++;
        if (unary > 1024) return 0;
    }
    int lsb = (m > 0) ? (int)br_read(br, m) : 0;
    int val = (unary << m) | lsb;
    if (val != 0) {
        int sign = br_read1(br);
        if (sign) val = -val;
    }
    return val;
}

typedef struct {
    int resolution;
    int nr_of_segs[DST_MAX_CH];
    int seg_len[DST_MAX_CH][DST_MAX_PSEGS];
    int table_map[DST_MAX_CH][DST_MAX_PSEGS];
} segment_info_t;

typedef struct {
    int nr_of_channels;
    int nr_of_filters;
    int nr_of_ptables;
    int half_prob[DST_MAX_CH];
    segment_info_t fseg;
    segment_info_t pseg;
    int pred_order[DST_MAX_FTABLES];
    int16_t coef[DST_MAX_FTABLES][DST_MAX_PRED_ORDER];
    int ptable_len[DST_MAX_PTABLES];
    uint8_t ptable[DST_MAX_PTABLES][DST_MAX_PTABLE_LEN];
    /* Precomputed 8-bit FIR lookup tables: 16 groups of 8 taps */
    int16_t fir_lut[DST_MAX_FTABLES][16][256];
} dst_frame_t;

static int read_table_segment_data(
    bitreader_t *br,
    int nr_of_channels,
    int frame_len,
    int max_nr_of_segs,
    int min_seg_len,
    segment_info_t *seg,
    int same_segm_all_ch
) {
    int defined_bits = 0;
    int max_bits = log2_round_up(frame_len / 8 - min_seg_len / 8 + 1);
    seg->resolution = 1;

    int ch_limit = same_segm_all_ch ? 1 : nr_of_channels;
    for (int ch = 0; ch < ch_limit; ch++) {
        int seg_nr = 0;
        int end_of_ch = 0;
        int remaining = frame_len;

        while (!end_of_ch) {
            if (seg_nr >= max_nr_of_segs) return -1;

            if (seg_nr < max_nr_of_segs - 1 && remaining >= 2 * min_seg_len) {
                end_of_ch = br_read1(br);
            } else {
                end_of_ch = 1;
            }

            if (!end_of_ch) {
                if (!defined_bits) {
                    int has_res = br_read1(br);
                    if (has_res) {
                        int res_bits = log2_round_up(max_bits);
                        seg->resolution = (int)br_read(br, res_bits) + 1;
                    } else {
                        seg->resolution = 1;
                    }
                    defined_bits = 1;
                }
                int len_bits = log2_round_up((remaining - min_seg_len) / (seg->resolution * 8) + 1);
                int seg_len_coded = (len_bits > 0) ? (int)br_read(br, len_bits) : 0;
                int actual_len = seg_len_coded * seg->resolution * 8 + min_seg_len;
                if (actual_len <= 0 || actual_len >= remaining) return -1;
                seg->seg_len[ch][seg_nr] = actual_len;
                remaining -= actual_len;
            } else {
                seg->seg_len[ch][seg_nr] = remaining;
            }
            seg_nr++;
        }
        seg->nr_of_segs[ch] = seg_nr;
    }

    if (same_segm_all_ch) {
        for (int ch = 1; ch < nr_of_channels; ch++) {
            seg->nr_of_segs[ch] = seg->nr_of_segs[0];
            for (int s = 0; s < seg->nr_of_segs[0]; s++) {
                seg->seg_len[ch][s] = seg->seg_len[0][s];
            }
        }
    }
    return 0;
}

static int read_table_mapping_data(
    bitreader_t *br,
    int nr_of_channels,
    int max_nr_of_tables,
    segment_info_t *seg,
    int *out_nr_of_tables
) {
    int same_map_all_ch = br_read1(br);
    int nr_tables = 1;

    if (same_map_all_ch) {
        seg->table_map[0][0] = 0;
        for (int s = 1; s < seg->nr_of_segs[0]; s++) {
            int bits = log2_round_up(nr_tables + 1);
            int idx = (int)br_read(br, bits);
            if (idx == nr_tables) {
                if (nr_tables >= max_nr_of_tables) return -1;
                nr_tables++;
            } else if (idx > nr_tables) {
                return -1;
            }
            seg->table_map[0][s] = idx;
        }
        for (int ch = 1; ch < nr_of_channels; ch++) {
            if (seg->nr_of_segs[ch] != seg->nr_of_segs[0]) return -1;
            for (int s = 0; s < seg->nr_of_segs[ch]; s++) {
                seg->table_map[ch][s] = seg->table_map[0][s];
            }
        }
    } else {
        for (int ch = 0; ch < nr_of_channels; ch++) {
            for (int s = 0; s < seg->nr_of_segs[ch]; s++) {
                if (ch == 0 && s == 0) {
                    seg->table_map[0][0] = 0;
                } else {
                    int bits = log2_round_up(nr_tables + 1);
                    int idx = (int)br_read(br, bits);
                    if (idx == nr_tables) {
                        if (nr_tables >= max_nr_of_tables) return -1;
                        nr_tables++;
                    } else if (idx > nr_tables) {
                        return -1;
                    }
                    seg->table_map[ch][s] = idx;
                }
            }
        }
    }

    *out_nr_of_tables = nr_tables;
    return 0;
}

/* Clean coded/uncoded filter coef reader */
static int read_filter_coef_sets_v2(bitreader_t *br, dst_frame_t *f) {
    static const int cpred_order[3] = { 1, 2, 3 };
    static const int cpred_coef[3][3] = {
        { -8,   0,  0 },
        { -16,  8,  0 },
        { -9,  -5,  6 }
    };

    for (int t = 0; t < f->nr_of_filters; t++) {
        int order = (int)br_read(br, 7) + 1;
        if (order > DST_MAX_PRED_ORDER) return -1;
        f->pred_order[t] = order;
        memset(f->coef[t], 0, sizeof(f->coef[t]));

        int coded = br_read1(br);
        if (!coded) {
            for (int k = 0; k < order; k++) {
                f->coef[t][k] = (int16_t)br_read_signed(br, 9);
            }
        } else {
            int method = (int)br_read(br, 2);
            if (method >= 3) return -1;
            int po = cpred_order[method];
            for (int k = 0; k < po && k < order; k++) {
                f->coef[t][k] = (int16_t)br_read_signed(br, 9);
            }
            int m = (int)br_read(br, 3);
            for (int k = po; k < order; k++) {
                int x = 0;
                for (int j = 0; j < po; j++) {
                    x += cpred_coef[method][j] * (int)f->coef[t][k - 1 - j];
                }
                int pred = (x >= 0) ? -((x + 4) / 8) : ((-x + 3) / 8);
                int resid = rice_decode(br, m);
                f->coef[t][k] = (int16_t)(pred + resid);
            }
        }
    }
    return 0;
}

static int read_probability_tables(bitreader_t *br, dst_frame_t *f) {
    static const int ppred_order[3] = { 1, 2, 3 };
    static const int ppred_coef[3][3] = {
        { -8,   0,  0 },
        { -16,  8,  0 },
        { -24, 24, -8 }
    };

    for (int t = 0; t < f->nr_of_ptables; t++) {
        int len = (int)br_read(br, 6) + 1;
        if (len > DST_MAX_PTABLE_LEN) return -1;
        f->ptable_len[t] = len;

        if (len == 1) {
            f->ptable[t][0] = 128;
            continue;
        }

        int coded = br_read1(br);
        if (!coded) {
            for (int k = 0; k < len; k++) {
                f->ptable[t][k] = (uint8_t)(br_read(br, 7) + 1);
            }
        } else {
            int method = (int)br_read(br, 2);
            if (method >= 3) return -1;
            int po = ppred_order[method];
            if (po >= len) return -1;
            for (int k = 0; k < po; k++) {
                f->ptable[t][k] = (uint8_t)(br_read(br, 7) + 1);
            }
            int m = (int)br_read(br, 3);
            for (int k = po; k < len; k++) {
                int x = 0;
                for (int j = 0; j < po; j++) {
                    x += ppred_coef[method][j] * (int)f->ptable[t][k - 1 - j];
                }
                int pred = (x >= 0) ? -((x + 4) / 8) : ((-x + 3) / 8);
                int resid = rice_decode(br, m);
                int p = pred + resid;
                if (p < 1 || p > 128) return -1;
                f->ptable[t][k] = (uint8_t)p;
            }
        }
    }
    return 0;
}

static void build_fir_luts(dst_frame_t *f) {
    for (int t = 0; t < f->nr_of_filters; t++) {
        int order = f->pred_order[t];
        int groups = (order + 7) >> 3;
        for (int g = 0; g < groups; g++) {
            int base = g * 8;
            for (int pattern = 0; pattern < 256; pattern++) {
                int sum = 0;
                /* Bit 7 of pattern is the most recent tap in this group (base + 0),
                   bit 0 is (base + 7). */
                for (int b = 0; b < 8; b++) {
                    int idx = base + b;
                    if (idx < order) {
                        int bit = (pattern >> (7 - b)) & 1;
                        sum += bit ? (int)f->coef[t][idx] : -(int)f->coef[t][idx];
                    }
                }
                f->fir_lut[t][g][pattern] = (int16_t)sum;
            }
        }
    }
}

typedef struct {
    uint32_t A;
    uint32_t C;
    bitreader_t *br;
} ac_decoder_t;

static inline void ac_init(ac_decoder_t *ac, bitreader_t *br) {
    ac->br = br;
    ac->A = 4095;
    (void)br_read1(br); /* ISO/IEC 14496-3 §10.6.4: skip leading arithmetic bit cb[0], load cb[1..12] */
    ac->C = br_read(br, 12);
}

static inline int ac_decode_bit(ac_decoder_t *ac, int p) {
    uint32_t ap = (ac->A * (uint32_t)p) >> 8;
    uint32_t h = ac->A - ap;
    int bit;
    if (ac->C >= h) {
        bit = 1;
        ac->C -= h;
        ac->A = ap;
    } else {
        bit = 0;
        ac->A = h;
    }
    while (ac->A < 2048) {
        ac->A <<= 1;
        ac->C = (ac->C << 1) | (uint32_t)br_read1(ac->br);
    }
    return bit;
}

int csacd_dst_decode_frame(
    const uint8_t *dst_data,
    size_t dst_size,
    int channels,
    uint8_t *out_left,
    uint8_t *out_right
) {
    if (!dst_data || dst_size < 2 || channels < 1 || channels > DST_MAX_CH) return -1;

    bitreader_t br;
    br_init(&br, dst_data, dst_size);

    int dst_coded = br_read1(&br);
    if (!dst_coded) {
        /* Uncompressed DSD frame inside DST stream: 7 stuffing bits, then interleaved bytes */
        (void)br_read(&br, 7);
        size_t need = (size_t)CSACD_DSD_FRAME_BYTES * (size_t)channels;
        if (dst_size < 1 + need) return -1;
        const uint8_t *src = dst_data + 1;
        for (int i = 0; i < CSACD_DSD_FRAME_BYTES; i++) {
            out_left[i] = src[i * channels];
            out_right[i] = (channels > 1) ? src[i * channels + 1] : out_left[i];
        }
        return 0;
    }

    dst_frame_t *f = (dst_frame_t *)calloc(1, sizeof(dst_frame_t));
    if (!f) return -1;
    f->nr_of_channels = channels;

    /* 1. Segment data (ISO/IEC 14496-3 Table 10.6): PSameSegAsF comes FIRST */
    int pseg_same_as_fseg = br_read1(&br);
    int same_fseg_all_ch = br_read1(&br);
    if (read_table_segment_data(&br, channels, DST_FRAME_BITS, DST_MAX_FSEGS, DST_MIN_FSEG_LEN, &f->fseg, same_fseg_all_ch) != 0) {
        free(f);
        return -2;
    }
    if (pseg_same_as_fseg) {
        f->pseg = f->fseg;
    } else {
        int same_pseg_all_ch = br_read1(&br);
        if (read_table_segment_data(&br, channels, DST_FRAME_BITS, DST_MAX_PSEGS, DST_MIN_PSEG_LEN, &f->pseg, same_pseg_all_ch) != 0) {
            free(f);
            return -4;
        }
    }

    /* 2. Mapping data (ISO/IEC 14496-3 Table 10.7): PSameMapAsF comes FIRST */
    int pmap_same_as_fmap = br_read1(&br);
    if (read_table_mapping_data(&br, channels, 2 * channels, &f->fseg, &f->nr_of_filters) != 0) {
        free(f);
        return -3;
    }
    if (pmap_same_as_fmap) {
        f->nr_of_ptables = f->nr_of_filters;
        for (int ch = 0; ch < channels; ch++) {
            for (int s = 0; s < f->pseg.nr_of_segs[ch]; s++) {
                f->pseg.table_map[ch][s] = f->fseg.table_map[ch][s];
            }
        }
    } else {
        if (read_table_mapping_data(&br, channels, 2 * channels, &f->pseg, &f->nr_of_ptables) != 0) {
            free(f);
            return -5;
        }
    }

    /* 5. Half-probability flags */
    for (int ch = 0; ch < channels; ch++) {
        f->half_prob[ch] = br_read1(&br);
    }

    /* 6. Filter coefficients & probability tables */
    if (read_filter_coef_sets_v2(&br, f) != 0) {
        free(f);
        return -6;
    }
    if (read_probability_tables(&br, f) != 0) {
        free(f);
        return -7;
    }

    build_fir_luts(f);

    /* 7. Arithmetic decoding */
    ac_decoder_t ac;
    ac_init(&ac, &br);

    /* ISO/IEC 14496-3 Subpart 10 §10.6.4: decode initial dummy bit using bit-reversed 7 LSBs of coef[0][0] + 1 */
    int c0 = ((int)f->coef[0][0] + 512) & 0x7F;
    int rev7 = 0;
    for (int b = 0; b < 7; b++) {
        rev7 = (rev7 << 1) | ((c0 >> b) & 1);
    }
    (void)ac_decode_bit(&ac, rev7 + 1);

    /* Per-channel state: 128-bit shift register initialized to alternating 0x55 (MSB-first = LSB-first 0xAA) */
    uint8_t history[DST_MAX_CH][16];
    memset(history, 0x55, sizeof(history));
    int fseg_idx[DST_MAX_CH] = {0};
    int fseg_rem[DST_MAX_CH] = {0};
    int pseg_idx[DST_MAX_CH] = {0};
    int pseg_rem[DST_MAX_CH] = {0};
    int cur_ftab[DST_MAX_CH] = {0};
    int cur_ptab[DST_MAX_CH] = {0};
    int nr_of_half_bits[DST_MAX_CH] = {0};

    for (int ch = 0; ch < channels; ch++) {
        fseg_rem[ch] = f->fseg.seg_len[ch][0];
        pseg_rem[ch] = f->pseg.seg_len[ch][0];
        cur_ftab[ch] = f->fseg.table_map[ch][0];
        cur_ptab[ch] = f->pseg.table_map[ch][0];
        nr_of_half_bits[ch] = f->pred_order[cur_ftab[ch]];
    }

    memset(out_left, 0, CSACD_DSD_FRAME_BYTES);
    memset(out_right, 0, CSACD_DSD_FRAME_BYTES);

    for (int bit_idx = 0; bit_idx < DST_FRAME_BITS; bit_idx++) {
        int byte_pos = bit_idx >> 3;
        int bit_shift = 7 - (bit_idx & 7);

        for (int ch = 0; ch < channels; ch++) {
            if (fseg_rem[ch] == 0) {
                fseg_idx[ch]++;
                fseg_rem[ch] = f->fseg.seg_len[ch][fseg_idx[ch]];
                cur_ftab[ch] = f->fseg.table_map[ch][fseg_idx[ch]];
            }
            if (pseg_rem[ch] == 0) {
                pseg_idx[ch]++;
                pseg_rem[ch] = f->pseg.seg_len[ch][pseg_idx[ch]];
                cur_ptab[ch] = f->pseg.table_map[ch][pseg_idx[ch]];
            }
            fseg_rem[ch]--;
            pseg_rem[ch]--;

            int ftab = cur_ftab[ch];
            int order = f->pred_order[ftab];
            int groups = (order + 7) >> 3;

            int16_t sum16 = 0;
            const uint8_t *h = history[ch];
            for (int g = 0; g < groups; g++) {
                sum16 = (int16_t)(sum16 + f->fir_lut[ftab][g][h[g]]);
            }
            int sum = (int)sum16;

            int pred = (sum >= 0) ? 1 : 0;
            int p;
            if (f->half_prob[ch] && bit_idx < nr_of_half_bits[ch]) {
                p = 128;
            } else {
                int ptab = cur_ptab[ch];
                int idx = (sum >= 0 ? sum : -sum) >> 3;
                if (idx >= f->ptable_len[ptab]) idx = f->ptable_len[ptab] - 1;
                p = f->ptable[ptab][idx];
            }

            int resid = ac_decode_bit(&ac, p);
            int actual = pred ^ resid;

            if (ch == 0) {
                out_left[byte_pos] |= (uint8_t)(actual << bit_shift);
            } else if (ch == 1) {
                out_right[byte_pos] |= (uint8_t)(actual << bit_shift);
            }

            /* Shift the full 128-bit history right by 1 bit and insert
               `actual` at MSB of history[ch][0]. Shifting only `groups`
               bytes would leave stale taps beyond the current filter's
               order, corrupting the prediction once a later segment uses
               a larger order. */
            uint8_t carry = (uint8_t)actual;
            for (int g = 0; g < 16; g++) {
                uint8_t old = history[ch][g];
                history[ch][g] = (uint8_t)((old >> 1) | (carry << 7));
                carry = old & 1;
            }
        }
    }

    free(f);
    return 0;
}
