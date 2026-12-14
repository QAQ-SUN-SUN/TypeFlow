#!/usr/bin/env python3
"""Build zero-copy mmap binary dictionaries for TypeFlow iOS keyboard extension.

Generates two compact Little-Endian binary files in `ios/Shared/Resources/`:
1. `typeflow_dict.bin` (Magic: "TFDICT01"):
   - Full `8105` single chars + full `base.dict.yaml` (2-6 chars)
   - High-frequency `ext.dict.yaml` (2-6 chars) + unambiguous `tencent.dict.yaml` (3-5 chars)
     ranked by Wanxiang language model score + 8105 character frequency
   - Everyday `CONVERSATIONAL_BOOST` spoken phrase weights preserved
   - 100% of valid English keys from `en.dict.yaml` + `en_ext.dict.yaml` + `CURATED_EN_WORDS`
   - Exact Pinyin index (with exact log2 weights), Initials Abbr index (2-5 char top ~150k,
     zero-copy references to exact table with packed 3-bit syllable lengths for mixed initials),
     T9 digit index (top ~150k), English exact/prefix index, and Single-Syllable index.

2. `typeflow_bigram.bin` (Magic: "TFBIGM01"):
   - Extracts top 2-, 3-, and 4-character pure CJK collocations directly from
     `wanxiang-lts-zh-hans.gram` (Rime::Grammar/1.0 Darts-Clone Double-Array) using an
     auto-compiled native C scanner in `/tmp`.
   - Per-length linear normalization into UInt16 (1..65535), stored as 10-byte records
     `(fnv1a_64: UInt64, score: UInt16)` strictly sorted by hash ascending.
"""

from __future__ import annotations

import argparse
from collections import defaultdict
import math
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from build_core_dict import (  # noqa: E402
    CONVERSATIONAL_BOOST,
    CURATED_EN_WORDS,
    INFLECTION_SUFFIXES,
    VALID_EN_KEY_RE,
    VALID_PINYIN_RE,
    _is_inflection,
    parse_en_rime_dict,
    parse_rime_dict,
)

T9_MAP = str.maketrans(
    "abcdefghijklmnopqrstuvwxyz",
    "22233344455566677778889999",
)

VALID_EN_KEY_EXT_RE = re.compile(r"^[a-z]{2,24}$")

FNV64_OFFSET_BASIS = 0xCBF29CE484222325
FNV64_PRIME = 0x100000001B3
FNV64_MASK = 0xFFFFFFFFFFFFFFFF


def fnv1a_64(data: bytes) -> int:
    h = FNV64_OFFSET_BASIS
    for b in data:
        h ^= b
        h = (h * FNV64_PRIME) & FNV64_MASK
    return h


def encode_weight_log(weight: int) -> int:
    if weight <= 0:
        return 1
    val = int(round(math.log2(weight + 1.0) * 1024.0))
    return max(1, min(65535, val))


def is_pure_cjk(text: str) -> bool:
    if not text:
        return False
    for ch in text:
        cp = ord(ch)
        if not (0x4E00 <= cp <= 0x9FFF):
            return False
    return True


def pack_syllable_lengths(parts: list[str]) -> int:
    """Pack up to 5 syllable lengths (each 1..7) into 15 bits of a UInt16."""
    packed = 0
    for idx, p in enumerate(parts[:5]):
        ln = len(p)
        if ln < 1 or ln > 7:
            return 0
        packed |= (ln & 0x7) << (idx * 3)
    return packed


# ---------------------------------------------------------------------------
# Native C Wanxiang Grammar Scanner & Batch Scorer
# ---------------------------------------------------------------------------

WANXIANG_C_SOURCE = r"""
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>

typedef struct {
    uint64_t hash;
    uint32_t raw_score;
    uint32_t priority;
} GramItem;

typedef struct {
    GramItem *data;
    size_t size;
    size_t cap;
} MinHeap;

static inline uint32_t da_offset(uint32_t u) {
    return (u >> 10) << ((u & (1u << 9)) >> 6);
}

static inline uint32_t da_label(uint32_t u) {
    return u & ((1u << 31) | 0xFFu);
}

static inline uint32_t da_has_leaf(uint32_t u) {
    return (u >> 8) & 1u;
}

static inline uint32_t da_value(uint32_t u) {
    return u & 0x7FFFFFFFu;
}

static inline uint64_t fnv1a_utf8_cjk(const uint16_t *cps, int len) {
    uint64_t h = 0xcbf29ce484222325ULL;
    for (int i = 0; i < len; i++) {
        uint16_t cp = cps[i];
        uint8_t b0 = (uint8_t)(0xE0 | (cp >> 12));
        uint8_t b1 = (uint8_t)(0x80 | ((cp >> 6) & 0x3F));
        uint8_t b2 = (uint8_t)(0x80 | (cp & 0x3F));
        h ^= b0; h *= 0x100000001b3ULL;
        h ^= b1; h *= 0x100000001b3ULL;
        h ^= b2; h *= 0x100000001b3ULL;
    }
    return h;
}

static void heap_init(MinHeap *hp, size_t cap) {
    hp->data = (GramItem *)malloc(cap * sizeof(GramItem));
    hp->size = 0;
    hp->cap = cap;
}

static void heap_push(MinHeap *hp, uint64_t hash, uint32_t raw_score, uint32_t priority) {
    if (hp->cap == 0) return;
    if (hp->size < hp->cap) {
        size_t i = hp->size++;
        hp->data[i].hash = hash;
        hp->data[i].raw_score = raw_score;
        hp->data[i].priority = priority;
        while (i > 0) {
            size_t p = (i - 1) >> 1;
            if (hp->data[p].priority <= hp->data[i].priority) break;
            GramItem tmp = hp->data[p];
            hp->data[p] = hp->data[i];
            hp->data[i] = tmp;
            i = p;
        }
    } else if (priority > hp->data[0].priority) {
        hp->data[0].hash = hash;
        hp->data[0].raw_score = raw_score;
        hp->data[0].priority = priority;
        size_t i = 0;
        for (;;) {
            size_t l = (i << 1) + 1;
            size_t r = l + 1;
            size_t smallest = i;
            if (l < hp->size && hp->data[l].priority < hp->data[smallest].priority) smallest = l;
            if (r < hp->size && hp->data[r].priority < hp->data[smallest].priority) smallest = r;
            if (smallest == i) break;
            GramItem tmp = hp->data[i];
            hp->data[i] = hp->data[smallest];
            hp->data[smallest] = tmp;
            i = smallest;
        }
    }
}

static const uint32_t *g_arr = NULL;
static uint32_t g_count = 0;
static uint16_t g_char_wlog[0x5200]; /* CJK 0x4E00..0x9FFF weightLog from 8105 */

/* Open-addressing hash tables for real 2-char (key = (cp0<<16)|cp1) and 3-char (key = fnv1a64) words */
#define W2_TABLE_SIZE (1u << 19) /* 524,288 slots for ~140k 2-char words */
#define W2_TABLE_MASK (W2_TABLE_SIZE - 1u)
static uint32_t g_w2_keys[W2_TABLE_SIZE];
static uint16_t g_w2_vals[W2_TABLE_SIZE];

#define W3_TABLE_SIZE (1u << 19) /* 524,288 slots for ~160k 3-char words */
#define W3_TABLE_MASK (W3_TABLE_SIZE - 1u)
static uint64_t g_w3_keys[W3_TABLE_SIZE];
static uint16_t g_w3_vals[W3_TABLE_SIZE];

static inline void w2_insert(uint32_t key, uint16_t val) {
    if (key == 0) return;
    uint32_t idx = (key * 2654435761u) & W2_TABLE_MASK;
    while (g_w2_keys[idx] != 0 && g_w2_keys[idx] != key) {
        idx = (idx + 1u) & W2_TABLE_MASK;
    }
    if (g_w2_keys[idx] == 0 || val > g_w2_vals[idx]) {
        g_w2_keys[idx] = key;
        g_w2_vals[idx] = val;
    }
}

static inline uint16_t w2_lookup(uint16_t cp0, uint16_t cp1) {
    uint32_t key = ((uint32_t)cp0 << 16) | (uint32_t)cp1;
    uint32_t idx = (key * 2654435761u) & W2_TABLE_MASK;
    while (g_w2_keys[idx] != 0) {
        if (g_w2_keys[idx] == key) return g_w2_vals[idx];
        idx = (idx + 1u) & W2_TABLE_MASK;
    }
    return 0;
}

static inline void w3_insert(uint64_t key, uint16_t val) {
    if (key == 0) return;
    uint32_t idx = (uint32_t)(key ^ (key >> 32)) & W3_TABLE_MASK;
    while (g_w3_keys[idx] != 0 && g_w3_keys[idx] != key) {
        idx = (idx + 1u) & W3_TABLE_MASK;
    }
    if (g_w3_keys[idx] == 0 || val > g_w3_vals[idx]) {
        g_w3_keys[idx] = key;
        g_w3_vals[idx] = val;
    }
}

static inline uint16_t w3_lookup(const uint16_t *cps) {
    uint64_t key = fnv1a_utf8_cjk(cps, 3);
    uint32_t idx = (uint32_t)(key ^ (key >> 32)) & W3_TABLE_MASK;
    while (g_w3_keys[idx] != 0) {
        if (g_w3_keys[idx] == key) return g_w3_vals[idx];
        idx = (idx + 1u) & W3_TABLE_MASK;
    }
    return 0;
}

static MinHeap g_heaps[5];
static uint64_t g_total_seen[5] = {0, 0, 0, 0, 0};
static uint16_t g_path[4];

/* Returns 0 to skip non-word-aligned noise in len=4; otherwise returns selection priority. */
static inline uint32_t compute_priority(int depth, uint32_t score) {
    if (depth == 2) return score;

    if (depth == 3) {
        uint16_t w_left  = w2_lookup(g_path[0], g_path[1]);
        uint16_t w_right = w2_lookup(g_path[1], g_path[2]);
        uint16_t w_whole = w3_lookup(g_path);
        uint32_t c0 = g_char_wlog[g_path[0] - 0x4E00u];
        uint32_t c2 = g_char_wlog[g_path[2] - 0x4E00u];
        uint32_t align_bonus = 0;
        if (w_left > 0 && c2 > 0) {
            uint32_t b = (uint32_t)w_left + (c2 > 22000u ? 22000u : c2) / 2u;
            if (b > align_bonus) align_bonus = b;
        }
        if (w_right > 0 && c0 > 0) {
            uint32_t b = (uint32_t)w_right + (c0 > 22000u ? 22000u : c0) / 2u;
            if (b > align_bonus) align_bonus = b;
        }
        if (w_whole > 0) {
            uint32_t b = (uint32_t)w_whole + 8000u;
            if (b > align_bonus) align_bonus = b;
        }
        uint32_t capped = score > 163000u ? 163000u : score;
        return capped + align_bonus;
    }

    /* depth == 4: keep ONLY real word-aligned collocations (2+2, 1+3, 3+1) and reject
     * non-word-aligned PMI substrings (> 184206 garbage like "不想买但"/"不会死也"). */
    uint16_t left2  = w2_lookup(g_path[0], g_path[1]);
    uint16_t right2 = w2_lookup(g_path[2], g_path[3]);
    uint16_t left3  = w3_lookup(g_path);
    uint16_t right3 = w3_lookup(g_path + 1);

    uint32_t align_bonus = 0;
    if (left2 > 0 && right2 > 0) {
        /* 2+2 word bigram (e.g. 今天+天气, 天气+真好, 明天+晚上, 这个+方案, 没有+问题) */
        uint32_t b = (uint32_t)left2 + (uint32_t)right2;
        if (b > align_bonus) align_bonus = b;
    }
    if (left3 > 0) {
        uint32_t c3 = g_char_wlog[g_path[3] - 0x4E00u];
        if (c3 >= 14000u) {
            uint32_t b = (uint32_t)left3 + (c3 > 22000u ? 22000u : c3);
            if (b > align_bonus) align_bonus = b;
        }
    }
    if (right3 > 0) {
        uint32_t c0 = g_char_wlog[g_path[0] - 0x4E00u];
        if (c0 >= 14000u) {
            uint32_t b = (uint32_t)right3 + (c0 > 22000u ? 22000u : c0);
            if (b > align_bonus) align_bonus = b;
        }
    }
    if (align_bonus == 0) return 0;

    /* Cap raw Wanxiang score at 184206 so 2+2 word bigrams compete on Wanxiang + natural word freq */
    uint32_t capped = score > 184206u ? 184206u : score;
    return capped + align_bonus;
}

static void dfs_cjk(uint32_t pos, int depth) {
    uint32_t u0 = g_arr[pos];
    if (depth >= 2 && da_has_leaf(u0)) {
        uint32_t leaf_pos = pos ^ da_offset(u0);
        if (leaf_pos < g_count) {
            uint32_t score = da_value(g_arr[leaf_pos]);
            if (score > 0) {
                g_total_seen[depth]++;
                uint32_t prio = compute_priority(depth, score);
                if (prio > 0 && (g_heaps[depth].size < g_heaps[depth].cap || prio > g_heaps[depth].data[0].priority)) {
                    uint64_t h = fnv1a_utf8_cjk(g_path, depth);
                    heap_push(&g_heaps[depth], h, score, prio);
                }
            }
        }
    }
    if (depth >= 4) return;

    uint32_t base0 = pos ^ da_offset(u0);

    /* Case 1: regular CJK hi in 0x8E..0xDF, lo in 0x01..0xFF */
    for (uint32_t hi = 0x8E; hi <= 0xDF; hi++) {
        uint32_t p1 = base0 ^ hi;
        if (p1 >= g_count) continue;
        uint32_t u1 = g_arr[p1];
        if (da_label(u1) != hi) continue;

        uint32_t base1 = p1 ^ da_offset(u1);
        for (uint32_t lo = 1; lo <= 0xFF; lo++) {
            uint32_t p2 = base1 ^ lo;
            if (p2 >= g_count) continue;
            uint32_t u2 = g_arr[p2];
            if (da_label(u2) != lo) continue;

            uint16_t cp = (uint16_t)(((hi << 8) | lo) - 0x4000u);
            g_path[depth] = cp;
            dfs_cjk(p2, depth + 1);
        }
    }

    /* Case 2: escaped low-zero CJK [0xE1, hi] where hi in 0x8E..0xDF (e.g. '一'=0x4E00) */
    uint32_t pe = base0 ^ 0xE1u;
    if (pe < g_count) {
        uint32_t ue = g_arr[pe];
        if (da_label(ue) == 0xE1u) {
            uint32_t base_e = pe ^ da_offset(ue);
            for (uint32_t hi = 0x8E; hi <= 0xDF; hi++) {
                uint32_t p2 = base_e ^ hi;
                if (p2 >= g_count) continue;
                uint32_t u2 = g_arr[p2];
                if (da_label(u2) != hi) continue;

                uint16_t cp = (uint16_t)((hi << 8) - 0x4000u);
                g_path[depth] = cp;
                dfs_cjk(p2, depth + 1);
            }
        }
    }
}

typedef struct {
    uint64_t hash;
    uint16_t score;
} OutItem;

static int cmp_out_item(const void *a, const void *b) {
    const OutItem *ia = (const OutItem *)a;
    const OutItem *ib = (const OutItem *)b;
    if (ia->hash < ib->hash) return -1;
    if (ia->hash > ib->hash) return 1;
    if (ia->score > ib->score) return -1;
    if (ia->score < ib->score) return 1;
    return 0;
}

static uint32_t lookup_cjk_exact(const uint16_t *cps, int len) {
    uint32_t pos = 0;
    for (int i = 0; i < len; i++) {
        uint32_t v = (uint32_t)cps[i] + 0x4000u;
        uint32_t hi = (v >> 8) & 0xFFu;
        uint32_t lo = v & 0xFFu;
        uint32_t b0 = (lo == 0) ? 0xE1u : hi;
        uint32_t b1 = (lo == 0) ? hi : lo;

        uint32_t u = g_arr[pos];
        uint32_t p1 = pos ^ da_offset(u) ^ b0;
        if (p1 >= g_count || da_label(g_arr[p1]) != b0) return 0;

        u = g_arr[p1];
        uint32_t p2 = p1 ^ da_offset(u) ^ b1;
        if (p2 >= g_count || da_label(g_arr[p2]) != b1) return 0;

        pos = p2;
    }
    uint32_t u = g_arr[pos];
    if (!da_has_leaf(u)) return 0;
    uint32_t leaf_pos = pos ^ da_offset(u);
    if (leaf_pos >= g_count) return 0;
    return da_value(g_arr[leaf_pos]);
}

static int decode_utf8_cjk(const char *s, size_t n, uint16_t *out, int max_out) {
    size_t i = 0;
    int k = 0;
    while (i < n) {
        uint8_t c = (uint8_t)s[i];
        if ((c & 0xF0) != 0xE0 || i + 2 >= n) return -1;
        uint32_t cp = ((uint32_t)(c & 0x0F) << 12)
                    | ((uint32_t)((uint8_t)s[i + 1] & 0x3F) << 6)
                    | ((uint32_t)((uint8_t)s[i + 2] & 0x3F));
        if (cp < 0x4E00 || cp > 0x9FFF) return -1;
        if (k >= max_out) return -1;
        out[k++] = (uint16_t)cp;
        i += 3;
    }
    return k;
}

static int cmd_extract(const char *gram_path, const char *priors_path, const char *out_path,
                       size_t cap2, size_t cap3, size_t cap4) {
    memset(g_char_wlog, 0, sizeof(g_char_wlog));
    memset(g_w2_keys, 0, sizeof(g_w2_keys));
    memset(g_w2_vals, 0, sizeof(g_w2_vals));
    memset(g_w3_keys, 0, sizeof(g_w3_keys));
    memset(g_w3_vals, 0, sizeof(g_w3_vals));

    FILE *fp_pri = fopen(priors_path, "rb");
    if (fp_pri) {
        size_t got = fread(g_char_wlog, sizeof(uint16_t), 0x5200, fp_pri);
        (void)got;
        uint32_t n2 = 0, n3 = 0;
        if (fread(&n2, 4, 1, fp_pri) == 1) {
            for (uint32_t i = 0; i < n2; i++) {
                uint32_t k = 0;
                uint16_t v = 0;
                if (fread(&k, 4, 1, fp_pri) != 1 || fread(&v, 2, 1, fp_pri) != 1) break;
                w2_insert(k, v);
            }
        }
        if (fread(&n3, 4, 1, fp_pri) == 1) {
            for (uint32_t i = 0; i < n3; i++) {
                uint64_t k = 0;
                uint16_t v = 0;
                if (fread(&k, 8, 1, fp_pri) != 1 || fread(&v, 2, 1, fp_pri) != 1) break;
                w3_insert(k, v);
            }
        }
        fclose(fp_pri);
        fprintf(stderr, "  loaded word-alignment priors: w2=%u, w3=%u\n", n2, n3);
    }

    int fd = open(gram_path, O_RDONLY);
    if (fd < 0) { perror("open gram"); return 1; }
    struct stat st;
    if (fstat(fd, &st) != 0) { perror("fstat"); close(fd); return 1; }
    uint8_t *base = (uint8_t *)mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
    if (base == MAP_FAILED) { perror("mmap"); close(fd); return 1; }

    if (st.st_size < 48 || memcmp(base, "Rime::Grammar/1.0", 17) != 0) {
        fprintf(stderr, "Invalid gram header\n");
        munmap(base, (size_t)st.st_size);
        close(fd);
        return 1;
    }

    uint32_t count = 0;
    memcpy(&count, base + 36, 4);
    if ((size_t)44 + (size_t)count * 4 > (size_t)st.st_size) {
        fprintf(stderr, "Truncated gram file\n");
        munmap(base, (size_t)st.st_size);
        close(fd);
        return 1;
    }

    g_arr = (const uint32_t *)(base + 44);
    g_count = count;
    heap_init(&g_heaps[2], cap2);
    heap_init(&g_heaps[3], cap3);
    heap_init(&g_heaps[4], cap4);

    dfs_cjk(0, 0);

    size_t total = g_heaps[2].size + g_heaps[3].size + g_heaps[4].size;
    OutItem *merged = (OutItem *)malloc(total * sizeof(OutItem));
    size_t out_idx = 0;
    uint32_t global_min = 0xFFFFFFFFu;
    uint32_t global_max = 0;

    /* Clamped per-length normalization windows matching Wanxiang's main score clusters
     * so extreme PMI outliers don't compress everyday collocations into a narrow band. */
    const uint32_t norm_lo[5] = {0, 0,  96000u, 135000u, 160000u};
    const uint32_t norm_hi[5] = {0, 0, 118000u, 163000u, 184206u};

    for (int len = 2; len <= 4; len++) {
        MinHeap *hp = &g_heaps[len];
        if (hp->size == 0) continue;
        uint32_t min_s = 0xFFFFFFFFu;
        uint32_t max_s = 0;
        for (size_t i = 0; i < hp->size; i++) {
            uint32_t s = hp->data[i].raw_score;
            if (s < min_s) min_s = s;
            if (s > max_s) max_s = s;
        }
        if (min_s < global_min) global_min = min_s;
        if (max_s > global_max) global_max = max_s;

        uint32_t lo = norm_lo[len];
        uint32_t hi = norm_hi[len];
        double denom = (double)(hi - lo);
        fprintf(stderr, "  len=%d: seen=%llu kept=%zu raw_range=[%u..%u] norm=[%u..%u]\n",
                len, (unsigned long long)g_total_seen[len], hp->size, min_s, max_s, lo, hi);

        for (size_t i = 0; i < hp->size; i++) {
            uint32_t s = hp->data[i].raw_score;
            if (s < lo) s = lo;
            if (s > hi) s = hi;
            double norm = ((double)(s - lo) / denom) * 65534.0;
            uint32_t q = 1u + (uint32_t)(norm + 0.5);
            if (q > 65535u) q = 65535u;
            merged[out_idx].hash = hp->data[i].hash;
            merged[out_idx].score = (uint16_t)q;
            out_idx++;
        }
        free(hp->data);
    }

    qsort(merged, out_idx, sizeof(OutItem), cmp_out_item);

    /* Deduplicate identical hashes keeping highest score */
    size_t unique = 0;
    for (size_t i = 0; i < out_idx; i++) {
        if (unique > 0 && merged[i].hash == merged[unique - 1].hash) {
            continue;
        }
        merged[unique++] = merged[i];
    }

    FILE *fp = fopen(out_path, "wb");
    if (!fp) { perror("fopen out"); return 1; }

    uint8_t header[32];
    memset(header, 0, sizeof(header));
    memcpy(header, "TFBIGM01", 8);
    uint32_t version = 1;
    uint32_t cnt32 = (uint32_t)unique;
    memcpy(header + 8, &version, 4);
    memcpy(header + 12, &cnt32, 4);
    memcpy(header + 16, &global_min, 4);
    memcpy(header + 20, &global_max, 4);
    fwrite(header, 1, 32, fp);

    /* Write tightly packed 10-byte records (<QH) */
    uint8_t buf[10 * 4096];
    size_t buffered = 0;
    for (size_t i = 0; i < unique; i++) {
        memcpy(buf + buffered * 10, &merged[i].hash, 8);
        memcpy(buf + buffered * 10 + 8, &merged[i].score, 2);
        buffered++;
        if (buffered == 4096) {
            fwrite(buf, 10, buffered, fp);
            buffered = 0;
        }
    }
    if (buffered > 0) {
        fwrite(buf, 10, buffered, fp);
    }
    fclose(fp);
    free(merged);
    munmap(base, (size_t)st.st_size);
    close(fd);
    fprintf(stderr, "  wrote %zu unique bigram records to %s\n", unique, out_path);
    return 0;
}

static int cmd_score_words(const char *gram_path, const char *words_in, const char *scores_out) {
    int fd = open(gram_path, O_RDONLY);
    if (fd < 0) { perror("open gram"); return 1; }
    struct stat st;
    if (fstat(fd, &st) != 0) { perror("fstat"); close(fd); return 1; }
    uint8_t *base = (uint8_t *)mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
    if (base == MAP_FAILED) { perror("mmap"); close(fd); return 1; }

    uint32_t count = 0;
    memcpy(&count, base + 36, 4);
    g_arr = (const uint32_t *)(base + 44);
    g_count = count;

    FILE *fin = fopen(words_in, "rb");
    FILE *fout = fopen(scores_out, "wb");
    if (!fin || !fout) { perror("fopen score io"); return 1; }

    char line[256];
    uint16_t cps[16];
    while (fgets(line, sizeof(line), fin)) {
        size_t n = strlen(line);
        while (n > 0 && (line[n - 1] == '\n' || line[n - 1] == '\r')) n--;
        int k = decode_utf8_cjk(line, n, cps, 16);
        uint32_t best = 0;
        if (k >= 2 && k <= 4) {
            best = lookup_cjk_exact(cps, k);
            if (best == 0 && k == 4) {
                uint32_t s1 = lookup_cjk_exact(cps, 3);
                uint32_t s2 = lookup_cjk_exact(cps + 1, 3);
                if (s1 > 0 && s2 > 0) best = ((s1 < s2 ? s1 : s2) * 3u) / 4u;
            }
        } else if (k >= 5 && k <= 6) {
            uint32_t s_exact = lookup_cjk_exact(cps, k);
            if (s_exact > 0) {
                best = s_exact;
            } else {
                uint32_t s_min = 0xFFFFFFFFu;
                int windows = k - 3;
                for (int w = 0; w < windows; w++) {
                    uint32_t sw = lookup_cjk_exact(cps + w, 4);
                    if (sw < s_min) s_min = sw;
                }
                if (s_min != 0xFFFFFFFFu && s_min > 0) best = s_min;
            }
        }
        fwrite(&best, sizeof(uint32_t), 1, fout);
    }

    fclose(fin);
    fclose(fout);
    munmap(base, (size_t)st.st_size);
    close(fd);
    return 0;
}

int main(int argc, char **argv) {
    if (argc >= 2 && strcmp(argv[1], "extract") == 0 && argc == 8) {
        return cmd_extract(argv[2], argv[3], argv[4],
                           (size_t)strtoull(argv[5], NULL, 10),
                           (size_t)strtoull(argv[6], NULL, 10),
                           (size_t)strtoull(argv[7], NULL, 10));
    }
    if (argc >= 2 && strcmp(argv[1], "score") == 0 && argc == 5) {
        return cmd_score_words(argv[2], argv[3], argv[4]);
    }
    fprintf(stderr, "Usage:\n  %s extract <gram> <char_wlog.bin> <out.bin> <cap2> <cap3> <cap4>\n  %s score <gram> <words.txt> <scores.u32>\n",
            argv[0], argv[0]);
    return 2;
}
"""


def compile_wanxiang_helper(tmp_dir: Path) -> Path:
    src = tmp_dir / "wanxiang_tool.c"
    exe = tmp_dir / "wanxiang_tool"
    src.write_text(WANXIANG_C_SOURCE, encoding="utf-8")
    compiler = shutil.which("clang") or shutil.which("cc") or shutil.which("gcc")
    if not compiler:
        raise RuntimeError("No C compiler (clang/cc/gcc) found to compile Wanxiang gram extractor")
    subprocess.run(
        [compiler, "-O3", "-Wall", "-Wextra", str(src), "-o", str(exe)],
        check=True,
    )
    return exe


def score_words_with_wanxiang(
    helper_exe: Path,
    gram_path: Path,
    words: list[str],
    tmp_dir: Path,
) -> list[int]:
    if not words:
        return []
    words_file = tmp_dir / "candidate_words.txt"
    scores_file = tmp_dir / "candidate_scores.u32"
    words_file.write_text("\n".join(words) + "\n", encoding="utf-8")
    subprocess.run(
        [str(helper_exe), "score", str(gram_path), str(words_file), str(scores_file)],
        check=True,
    )
    raw = scores_file.read_bytes()
    if len(raw) != len(words) * 4:
        raise RuntimeError(f"Expected {len(words) * 4} score bytes, got {len(raw)}")
    return list(struct.unpack(f"<{len(words)}I", raw))


def build_wanxiang_bigram_bin(
    helper_exe: Path,
    gram_path: Path,
    char_best_weight: dict[str, int],
    word_best_weight: dict[str, int],
    tmp_dir: Path,
    out_path: Path,
    cap2: int = 180000,
    cap3: int = 220000,
    cap4: int = 300000,
) -> dict[str, int]:
    t0 = time.monotonic()
    out_path.parent.mkdir(parents=True, exist_ok=True)
    cw_arr = [0] * 0x5200
    for ch, w in char_best_weight.items():
        cp = ord(ch)
        if 0x4E00 <= cp <= 0x9FFF:
            cw_arr[cp - 0x4E00] = encode_weight_log(w)

    w2_items: list[tuple[int, int]] = []
    w3_items: list[tuple[int, int]] = []
    for term, w in word_best_weight.items():
        tlen = len(term)
        if tlen == 2 and is_pure_cjk(term):
            k = (ord(term[0]) << 16) | ord(term[1])
            w2_items.append((k, encode_weight_log(w)))
        elif tlen == 3 and is_pure_cjk(term):
            h = fnv1a_64(term.encode("utf-8"))
            w3_items.append((h, encode_weight_log(w)))

    priors_buf = bytearray()
    priors_buf.extend(struct.pack(f"<{len(cw_arr)}H", *cw_arr))
    priors_buf.extend(struct.pack("<I", len(w2_items)))
    for k, v in w2_items:
        priors_buf.extend(struct.pack("<IH", k, v))
    priors_buf.extend(struct.pack("<I", len(w3_items)))
    for k, v in w3_items:
        priors_buf.extend(struct.pack("<QH", k, v))

    priors_file = tmp_dir / "word_priors.bin"
    priors_file.write_bytes(priors_buf)

    subprocess.run(
        [
            str(helper_exe),
            "extract",
            str(gram_path),
            str(priors_file),
            str(out_path),
            str(cap2),
            str(cap3),
            str(cap4),
        ],
        check=True,
    )
    elapsed = time.monotonic() - t0
    raw_hdr = out_path.read_bytes()[:32]
    magic, version, count, min_s, max_s = struct.unpack_from("<8sIIII", raw_hdr, 0)
    assert magic == b"TFBIGM01" and version == 1
    size_bytes = out_path.stat().st_size
    assert size_bytes == 32 + count * 10
    print(
        f"[Bigram] Wrote {out_path}: {count:,} entries, "
        f"{size_bytes / (1024 * 1024):.2f} MiB ({size_bytes:,} B) in {elapsed:.2f}s"
    )
    return {
        "count": count,
        "size_bytes": size_bytes,
        "min_score": min_s,
        "max_score": max_s,
    }


def parse_tencent_dict(path: Path) -> list[tuple[str, int]]:
    entries: list[tuple[str, int]] = []
    in_body = False
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not in_body:
            if line == "...":
                in_body = True
            continue
        if not line or line.startswith("#"):
            continue
        parts = line.split("\t")
        if not parts:
            continue
        term = parts[0].strip()
        if not term:
            continue
        weight = 100
        if len(parts) >= 2:
            try:
                weight = max(1, int(parts[1].strip()))
            except ValueError:
                weight = 100
        entries.append((term, weight))
    return entries


def build_english_catalog(
    en_dict: Path,
    en_ext_dict: Path | None,
) -> list[tuple[str, list[tuple[str, int, int]]]]:
    """Collect 100% of valid English keys from CURATED + en_ext + en.dict.yaml.

    Returns sorted list of `(lowercase_key, [(display, priority, weight_log), ...])`.
    """
    buckets: dict[str, list[tuple[str, int, int]]] = {}

    def add_variant(key: str, display: str, prio: int, weight: int, max_variants: int = 4) -> None:
        if not VALID_EN_KEY_EXT_RE.match(key):
            return
        disp_bytes = display.encode("utf-8")
        if not display or "," in display or "\t" in display or len(disp_bytes) > 40:
            return
        lst = buckets.setdefault(key, [])
        for i, (existing_disp, existing_prio, existing_w) in enumerate(lst):
            if existing_disp == display:
                if prio < existing_prio or weight > existing_w:
                    lst[i] = (display, min(prio, existing_prio), max(weight, existing_w))
                return
        if len(lst) < max_variants:
            lst.append((display, prio, weight))

    # 1. Curated core developer / brand / daily words (highest priority = 0)
    for key, displays in CURATED_EN_WORDS.items():
        if not VALID_EN_KEY_EXT_RE.match(key):
            continue
        for idx, disp in enumerate(displays[:4]):
            add_variant(key, disp, prio=0, weight=100000 - idx * 5000)

    def parse_en_full(path: Path) -> list[tuple[str, str]]:
        entries: list[tuple[str, str]] = []
        in_body = False
        for raw in path.read_text(encoding="utf-8").splitlines():
            line = raw.strip()
            if not in_body:
                if line == "...":
                    in_body = True
                continue
            if not line or line.startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) < 2:
                continue
            disp = parts[0].strip()
            code = parts[1].strip().lower()
            if not disp or "," in disp or "\t" in disp:
                continue
            if not VALID_EN_KEY_EXT_RE.match(code):
                continue
            entries.append((disp, code))
        return entries

    # 2. Parse en_ext.dict.yaml (tech, brands, abbreviations)
    if en_ext_dict is not None and en_ext_dict.exists():
        ext_grouped: dict[str, list[str]] = defaultdict(list)
        for display, code in parse_en_full(en_ext_dict):
            if display.count(" ") > 1 or len(display) > 28:
                continue
            if display not in ext_grouped[code]:
                ext_grouped[code].append(display)
        for code, displays in ext_grouped.items():
            displays.sort(key=lambda d: (0 if d.lower() == code else 1, len(d), d))
            has_curated = code in buckets and any(p == 0 for _, p, _ in buckets[code])
            for idx, disp in enumerate(displays[:3]):
                is_exact = disp.lower() == code
                if has_curated and not is_exact:
                    continue
                add_variant(
                    code,
                    disp,
                    prio=1 if is_exact else 2,
                    weight=(50000 if is_exact else 20000) - idx * 1000,
                )

    # 3. Parse ALL valid entries from en.dict.yaml
    en_grouped: dict[str, list[str]] = defaultdict(list)
    if en_dict.exists():
        for display, code in parse_en_full(en_dict):
            if display.count(" ") > 0:
                continue
            if display not in en_grouped[code]:
                en_grouped[code].append(display)

    all_stems = set(en_grouped.keys())
    for code, displays in en_grouped.items():
        primary = displays[0]
        is_mixed_case = any(c.isupper() for c in primary[1:])
        is_all_upper = primary.isupper() and 2 <= len(primary) <= 5
        is_lower = primary.islower()
        inflected = _is_inflection(code, all_stems)

        if is_mixed_case or is_all_upper:
            prio = 3
            base_w = 15000
        elif is_lower and not inflected and 3 <= len(code) <= 6:
            prio = 4
            base_w = 10000 - len(code) * 300
        elif is_lower and not inflected:
            prio = 5
            base_w = 6000 - min(len(code), 15) * 150
        elif is_lower and inflected:
            prio = 6
            base_w = 3000 - min(len(code), 15) * 80
        else:
            prio = 6
            base_w = 4000 - min(len(code), 15) * 100

        for idx, disp in enumerate(displays[:2]):
            add_variant(code, disp, prio=prio, weight=max(100, base_w - idx * 300))

    # Sort variants within each key by (priority asc, weight desc, display asc)
    catalog: list[tuple[str, list[tuple[str, int, int]]]] = []
    for key in sorted(buckets.keys(), key=lambda k: k.encode("utf-8")):
        variants = buckets[key]
        variants.sort(key=lambda v: (v[1], -v[2], v[0]))
        catalog.append(
            (
                key,
                [(disp, prio, encode_weight_log(w)) for disp, prio, w in variants[:4]],
            )
        )
    return catalog


def build_dict_bin(
    rime_assets_dir: Path,
    out_path: Path,
    helper_exe: Path | None,
    tmp_dir: Path,
    max_ext_words: int = 55000,
    max_tencent_words: int = 55000,
    max_abbr_entries: int = 120000,
    max_t9_entries: int = 80000,
) -> tuple[dict[str, int], dict[str, int], dict[str, int]]:
    t0 = time.monotonic()
    cn_dir = rime_assets_dir / "cn_dicts"
    en_dir = rime_assets_dir / "en_dicts"
    gram_path = rime_assets_dir / "wanxiang-lts-zh-hans.gram"

    char_dict = cn_dir / "8105.dict.yaml"
    base_dict = cn_dir / "base.dict.yaml"
    ext_dict = cn_dir / "ext.dict.yaml"
    tencent_dict = cn_dir / "tencent.dict.yaml"
    en_dict = en_dir / "en.dict.yaml"
    en_ext_dict = en_dir / "en_ext.dict.yaml"

    if not char_dict.exists() or not base_dict.exists():
        raise FileNotFoundError(f"Missing 8105/base dicts in {cn_dir}")

    # 1. Load 8105 single characters & compute unambiguous primary reading map (5% rule)
    # exact_buckets[compact_py][word] = (weight, spaced_py)
    exact_buckets: dict[str, dict[str, tuple[int, str]]] = defaultdict(dict)
    single_syllables: set[str] = set()
    char_readings: dict[str, list[tuple[str, int]]] = defaultdict(list)

    for term, py, weight in parse_rime_dict(char_dict):
        if len(term) != 1 or " " in py:
            continue
        if len(term.encode("utf-8")) > 255 or len(py.encode("utf-8")) > 255:
            continue
        single_syllables.add(py)
        prev = exact_buckets[py].get(term)
        if prev is None or weight > prev[0]:
            exact_buckets[py][term] = (weight, py)
        char_readings[term].append((py, weight))

    char_primary_py: dict[str, tuple[str, int]] = {}
    char_best_weight: dict[str, int] = {}
    for ch, readings in char_readings.items():
        # Deduplicate same pinyin keeping max weight
        dedup: dict[str, int] = {}
        for py, w in readings:
            if w > dedup.get(py, -1):
                dedup[py] = w
        ranked = sorted(dedup.items(), key=lambda kv: (-kv[1], kv[0]))
        top_py, top_w = ranked[0]
        char_best_weight[ch] = max(1, top_w)
        # 5% polyphone rule: unambiguous if only 1 reading OR second reading <= 5% of primary
        if len(ranked) == 1 or ranked[1][1] <= top_w * 0.05:
            char_primary_py[ch] = (top_py, top_w)

    print(
        f"[Dict] Loaded 8105: {len(single_syllables)} syllables, "
        f"{sum(len(v) for v in exact_buckets.values()):,} char entries, "
        f"{len(char_primary_py):,} unambiguous auto-pinyin chars"
    )

    # 2. Load ALL 2..6-char words from base.dict.yaml
    existing_words: set[str] = set()
    base_added = 0
    for term, py, weight in parse_rime_dict(base_dict):
        tlen = len(term)
        if not (2 <= tlen <= 6):
            continue
        parts = py.split(" ")
        if len(parts) != tlen:
            continue
        compact = "".join(parts)
        if len(term.encode("utf-8")) > 255 or len(compact.encode("utf-8")) > 255:
            continue
        existing_words.add(term)
        w_eff = max(1, weight)
        prev = exact_buckets[compact].get(term)
        if prev is None or w_eff > prev[0]:
            exact_buckets[compact][term] = (w_eff, py)
            if prev is None:
                base_added += 1

    print(f"[Dict] Loaded base.dict.yaml (2..6 chars): {base_added:,} entries")

    # 3. Load high-frequency 2..6-char words from ext.dict.yaml ranked by Wanxiang score
    ext_candidates: list[tuple[str, str, str, int]] = []
    if ext_dict.exists() and max_ext_words > 0:
        seen_ext: set[tuple[str, str]] = set()
        for term, py, weight in parse_rime_dict(ext_dict):
            tlen = len(term)
            if not (2 <= tlen <= 6):
                continue
            if not is_pure_cjk(term):
                continue
            parts = py.split(" ")
            if len(parts) != tlen:
                continue
            compact = "".join(parts)
            if len(term.encode("utf-8")) > 255 or len(compact.encode("utf-8")) > 255:
                continue
            if term in exact_buckets.get(compact, {}):
                continue
            pair = (compact, term)
            if pair in seen_ext:
                continue
            seen_ext.add(pair)
            ext_candidates.append((term, py, compact, max(1, weight)))

        ext_gram_scores: list[int] = [0] * len(ext_candidates)
        if helper_exe is not None and gram_path.exists() and ext_candidates:
            ext_gram_scores = score_words_with_wanxiang(
                helper_exe,
                gram_path,
                [c[0] for c in ext_candidates],
                tmp_dir,
            )

        ranked_ext: list[tuple[tuple[int, float, int, str], str, str, str, int]] = []
        for idx, (term, py, compact, raw_w) in enumerate(ext_candidates):
            gs = ext_gram_scores[idx]
            # Length-adjusted Wanxiang score so 3/4/5/6-char words compete fairly
            len_base = {2: 95000, 3: 135000, 4: 155000, 5: 155000, 6: 155000}.get(len(term), 150000)
            adj_gs = (gs - len_base) if gs > 0 else -1_000_000
            char_log_avg = sum(math.log2(char_best_weight.get(ch, 1) + 1.0) for ch in term) / len(term)
            # Calibrated weight for ranking relative to base.dict.yaml
            if gs > 0:
                cal_w = max(raw_w, min(4000, 120 + max(0, adj_gs) // 10))
            else:
                cal_w = max(50, int(raw_w * 0.8 + char_log_avg * 4))
            ranked_ext.append(((1 if gs > 0 else 0, adj_gs + char_log_avg * 500.0, -len(term), term), term, py, compact, cal_w))

        ranked_ext.sort(key=lambda item: (-item[0][0], -item[0][1], -item[0][2], item[0][3]))
        ext_added = 0
        for _, term, py, compact, cal_w in ranked_ext[:max_ext_words]:
            exact_buckets[compact][term] = (cal_w, py)
            existing_words.add(term)
            ext_added += 1
        print(
            f"[Dict] Selected ext.dict.yaml: {ext_added:,} / {len(ext_candidates):,} "
            f"(Wanxiang-scored hits: {sum(1 for s in ext_gram_scores if s > 0):,})"
        )

    # 4. Load unambiguous 3..5-char words from tencent.dict.yaml auto-annotated via 8105 (5% rule)
    if tencent_dict.exists() and max_tencent_words > 0:
        tc_candidates: list[tuple[str, str, str, int]] = []
        seen_tc: set[str] = set()
        for term, raw_w in parse_tencent_dict(tencent_dict):
            tlen = len(term)
            if not (3 <= tlen <= 5):
                continue
            if term in existing_words or term in seen_tc:
                continue
            if not is_pure_cjk(term):
                continue
            pys: list[str] = []
            ok = True
            for ch in term:
                info = char_primary_py.get(ch)
                if info is None:
                    ok = False
                    break
                pys.append(info[0])
            if not ok:
                continue
            spaced = " ".join(pys)
            compact = "".join(pys)
            if len(term.encode("utf-8")) > 255 or len(compact.encode("utf-8")) > 255:
                continue
            if term in exact_buckets.get(compact, {}):
                continue
            seen_tc.add(term)
            tc_candidates.append((term, spaced, compact, raw_w))

        tc_gram_scores: list[int] = [0] * len(tc_candidates)
        if helper_exe is not None and gram_path.exists() and tc_candidates:
            tc_gram_scores = score_words_with_wanxiang(
                helper_exe,
                gram_path,
                [c[0] for c in tc_candidates],
                tmp_dir,
            )

        ranked_tc: list[tuple[tuple[int, float, int, str], str, str, str, int]] = []
        for idx, (term, py, compact, raw_w) in enumerate(tc_candidates):
            gs = tc_gram_scores[idx]
            len_base = {3: 135000, 4: 155000, 5: 155000}.get(len(term), 150000)
            adj_gs = (gs - len_base) if gs > 0 else -1_000_000
            char_log_avg = sum(math.log2(char_best_weight.get(ch, 1) + 1.0) for ch in term) / len(term)
            if gs > 0:
                cal_w = max(raw_w, min(3500, 110 + max(0, adj_gs) // 12))
            else:
                cal_w = max(40, int(raw_w * 0.7 + char_log_avg * 3))
            ranked_tc.append(((1 if gs > 0 else 0, adj_gs + char_log_avg * 500.0, -len(term), term), term, py, compact, cal_w))

        ranked_tc.sort(key=lambda item: (-item[0][0], -item[0][1], -item[0][2], item[0][3]))
        tc_added = 0
        for _, term, py, compact, cal_w in ranked_tc[:max_tencent_words]:
            exact_buckets[compact][term] = (cal_w, py)
            existing_words.add(term)
            tc_added += 1
        print(
            f"[Dict] Selected tencent.dict.yaml: {tc_added:,} / {len(tc_candidates):,} unambiguous "
            f"(Wanxiang-scored hits: {sum(1 for s in tc_gram_scores if s > 0):,})"
        )

    # Snapshot natural 2..3-char word weights for word-aligned Wanxiang 3/4-gram extraction,
    # giving everyday spoken CONVERSATIONAL_BOOST phrases a gentle spoken-corpus prior (capped at 1.5M)
    # so daily chat collocations (e.g. 明天晚上/不去吃饭/我不知道) aren't crowded out by news clichés.
    word_best_weight: dict[str, int] = {}
    for bucket in exact_buckets.values():
        for term, (w, _) in bucket.items():
            if 2 <= len(term) <= 3:
                if w > word_best_weight.get(term, 0):
                    word_best_weight[term] = w
    for term, _, boost_weight in CONVERSATIONAL_BOOST:
        if 2 <= len(term) <= 3:
            word_best_weight[term] = max(word_best_weight.get(term, 0), min(1_500_000, boost_weight + 500_000))

    # 5. Apply everyday spoken Chinese boost so daily chat phrases rank #1
    for term, spaced_py, boost_weight in CONVERSATIONAL_BOOST:
        compact = spaced_py.replace(" ", "")
        boosted = boost_weight + 25_000_000
        prev = exact_buckets[compact].get(term)
        if prev is None or boosted > prev[0]:
            exact_buckets[compact][term] = (boosted, spaced_py)

    # 6. Build sorted Exact Index + Exact Entries + Deduplicated Word Pool
    sorted_exact_keys = sorted(exact_buckets.keys(), key=lambda k: k.encode("utf-8"))
    exact_key_to_id: dict[str, int] = {k: idx for idx, k in enumerate(sorted_exact_keys)}

    word_pool = bytearray()
    word_offsets: dict[bytes, int] = {}

    def intern_word(word: str) -> tuple[int, int]:
        b = word.encode("utf-8")
        off = word_offsets.get(b)
        if off is None:
            off = len(word_pool)
            word_offsets[b] = off
            word_pool.extend(b)
        return off, len(b)

    exact_key_pool = bytearray()
    exact_index_records: list[tuple[int, int]] = []  # (keyOffset, entryStart)
    exact_entry_records: list[tuple[int, int, int]] = []  # (wordOffset, wordLen, weightLog)
    single_syl_meta: list[tuple[int, int, str]] = []  # (maxWeightLog, exactId, syl)

    # Track high-frequency multi-syllable entries for Abbr and T9 indices
    # abbr_pool_items: (weightLog, exactIndexId, exactEntryIdx, abbr, sylLensPacked, spacedPy)
    abbr_candidates: list[tuple[int, int, int, str, int, str]] = []
    # t9_key_candidates: (maxWeightLog, exactIndexId, digits)
    t9_candidates: list[tuple[int, int, str]] = []

    for exact_id, compact_key in enumerate(sorted_exact_keys):
        key_bytes = compact_key.encode("utf-8")
        key_off = len(exact_key_pool)
        exact_key_pool.extend(key_bytes)
        entry_start = len(exact_entry_records)
        exact_index_records.append((key_off, entry_start))

        is_single = compact_key in single_syllables
        per_key_cap = 200 if is_single else 48
        bucket_items = sorted(
            exact_buckets[compact_key].items(),
            key=lambda kv: (-kv[1][0], kv[0]),
        )[:per_key_cap]

        max_wlog = 0
        for rank_in_key, (term, (weight, spaced_py)) in enumerate(bucket_items):
            w_off, w_len = intern_word(term)
            if w_len > 255:
                continue
            wlog = encode_weight_log(weight)
            if wlog > max_wlog:
                max_wlog = wlog
            entry_idx = len(exact_entry_records)
            exact_entry_records.append((w_off, w_len, wlog))

            if not is_single:
                parts = spaced_py.split(" ")
                if 2 <= len(parts) <= 5 and rank_in_key < 3:
                    packed = pack_syllable_lengths(parts)
                    if packed != 0:
                        abbr = "".join(p[0] for p in parts)
                        abbr_candidates.append((wlog, exact_id, entry_idx, abbr, packed, spaced_py))

        if is_single:
            single_syl_meta.append((max_wlog, exact_id, compact_key))
        else:
            # Multi-syllable 2..4-char words for T9 index (mobile 9-key sweet spot)
            first_spaced = bucket_items[0][1][1] if bucket_items else ""
            syl_cnt = first_spaced.count(" ") + 1 if first_spaced else 0
            if 2 <= syl_cnt <= 4:
                digits = compact_key.translate(T9_MAP)
                if digits and len(digits) == len(compact_key) and len(digits) <= 24:
                    t9_candidates.append((max_wlog, exact_id, digits))

    # Sentinel record for exactIndex
    exact_index_records.append((len(exact_key_pool), len(exact_entry_records)))

    if len(word_pool) >= (1 << 24):
        raise RuntimeError(
            f"word_pool ({len(word_pool):,} bytes) exceeds 24-bit offset limit (16,777,216 B)"
        )

    # 7. Build Initials Abbr Index (top `max_abbr_entries` high-frequency 2..5-char words)
    abbr_candidates.sort(key=lambda item: (-item[0], item[3], item[1], item[2]))
    abbr_buckets: dict[str, list[tuple[int, int, int]]] = defaultdict(list)
    abbr_per_py_count: dict[tuple[str, str], int] = defaultdict(int)
    abbr_total = 0
    for wlog, exact_id, entry_idx, abbr, packed, spaced_py in abbr_candidates:
        if abbr_total >= max_abbr_entries:
            break
        bucket = abbr_buckets[abbr]
        if len(bucket) >= 32:
            continue
        py_key = (abbr, spaced_py)
        if abbr_per_py_count[py_key] >= 2:
            continue
        abbr_per_py_count[py_key] += 1
        bucket.append((exact_id, entry_idx, packed))
        abbr_total += 1

    sorted_abbr_keys = sorted(abbr_buckets.keys(), key=lambda k: k.encode("utf-8"))
    abbr_key_pool = bytearray()
    abbr_index_records: list[tuple[int, int]] = []
    abbr_entry_records: list[tuple[int, int, int]] = []
    for abbr in sorted_abbr_keys:
        ab = abbr.encode("utf-8")
        abbr_index_records.append((len(abbr_key_pool), len(abbr_entry_records)))
        abbr_key_pool.extend(ab)
        abbr_entry_records.extend(abbr_buckets[abbr])
    abbr_index_records.append((len(abbr_key_pool), len(abbr_entry_records)))

    # 8. Build T9 Digit Index (top `max_t9_entries` high-frequency multi-syllable keys)
    t9_candidates.sort(key=lambda item: (-item[0], item[2], item[1]))
    t9_buckets: dict[str, list[int]] = defaultdict(list)
    t9_total = 0
    for _, exact_id, digits in t9_candidates:
        if t9_total >= max_t9_entries:
            break
        bucket = t9_buckets[digits]
        if len(bucket) >= 10:
            continue
        bucket.append(exact_id)
        t9_total += 1

    sorted_t9_keys = sorted(t9_buckets.keys(), key=lambda k: k.encode("utf-8"))
    t9_key_pool = bytearray()
    t9_index_records: list[tuple[int, int]] = []
    t9_refs: list[int] = []
    for digits in sorted_t9_keys:
        db = digits.encode("utf-8")
        t9_index_records.append((len(t9_key_pool), len(t9_refs)))
        t9_key_pool.extend(db)
        t9_refs.extend(t9_buckets[digits])
    t9_index_records.append((len(t9_key_pool), len(t9_refs)))

    # 9. Build English Exact/Prefix Index (100% of en.dict.yaml + en_ext.dict.yaml + CURATED)
    en_catalog = build_english_catalog(en_dict, en_ext_dict)
    en_key_pool = bytearray()
    en_display_pool = bytearray()
    en_disp_offsets: dict[bytes, int] = {}
    en_index_records: list[tuple[int, int]] = []
    en_entry_records: list[tuple[int, int, int, int]] = []  # (dispOff, dispLen, prio, wlog)

    for en_key, variants in en_catalog:
        kb = en_key.encode("utf-8")
        en_index_records.append((len(en_key_pool), len(en_entry_records)))
        en_key_pool.extend(kb)
        for disp, prio, wlog in variants:
            db = disp.encode("utf-8")
            off = en_disp_offsets.get(db)
            if off is None:
                off = len(en_display_pool)
                en_disp_offsets[db] = off
                en_display_pool.extend(db)
            en_entry_records.append((off, len(db), prio, wlog))
    en_index_records.append((len(en_key_pool), len(en_entry_records)))

    # 10. Single-syllable refs sorted by highest weight descending (then syllable asc)
    single_syl_meta.sort(key=lambda item: (-item[0], item[2]))
    single_syl_refs = [item[1] for item in single_syl_meta]

    # 11. Serialize all sections with 4-byte alignment
    blob = bytearray(144)  # Header placeholder

    def align4() -> None:
        rem = len(blob) & 3
        if rem:
            blob.extend(b"\x00" * (4 - rem))

    exact_index_off = len(blob)
    for k_off, e_start in exact_index_records:
        blob.extend(struct.pack("<II", k_off, e_start))

    align4()
    exact_key_pool_off = len(blob)
    blob.extend(exact_key_pool)

    align4()
    exact_entries_off = len(blob)
    for w_off, w_len, wlog in exact_entry_records:
        blob.extend(struct.pack("<IH", (w_off & 0xFFFFFF) | ((w_len & 0xFF) << 24), wlog))

    align4()
    word_pool_off = len(blob)
    blob.extend(word_pool)

    align4()
    abbr_index_off = len(blob)
    for k_off, e_start in abbr_index_records:
        blob.extend(struct.pack("<II", k_off, e_start))

    align4()
    abbr_key_pool_off = len(blob)
    blob.extend(abbr_key_pool)

    align4()
    abbr_entries_off = len(blob)
    for ex_id, ex_ent_idx, packed in abbr_entry_records:
        blob.extend(struct.pack("<IIH", ex_id, ex_ent_idx, packed))

    align4()
    t9_index_off = len(blob)
    for k_off, r_start in t9_index_records:
        blob.extend(struct.pack("<II", k_off, r_start))

    align4()
    t9_key_pool_off = len(blob)
    blob.extend(t9_key_pool)

    align4()
    t9_refs_off = len(blob)
    for ex_id in t9_refs:
        blob.extend(struct.pack("<I", ex_id))

    align4()
    en_index_off = len(blob)
    for k_off, e_start in en_index_records:
        blob.extend(struct.pack("<II", k_off, e_start))

    align4()
    en_key_pool_off = len(blob)
    blob.extend(en_key_pool)

    align4()
    en_entries_off = len(blob)
    for d_off, d_len, prio, wlog in en_entry_records:
        blob.extend(struct.pack("<IBBH", d_off, d_len, prio, wlog))

    align4()
    en_display_pool_off = len(blob)
    blob.extend(en_display_pool)

    align4()
    single_syl_refs_off = len(blob)
    for ex_id in single_syl_refs:
        blob.extend(struct.pack("<I", ex_id))

    # Write 144-byte Header
    struct.pack_into(
        "<8sII" + "II" * 15 + "Q",
        blob,
        0,
        b"TFDICT01",
        1,  # version
        0,  # flags
        exact_index_off, len(sorted_exact_keys),
        exact_key_pool_off, len(exact_key_pool),
        exact_entries_off, len(exact_entry_records),
        word_pool_off, len(word_pool),
        abbr_index_off, len(sorted_abbr_keys),
        abbr_key_pool_off, len(abbr_key_pool),
        abbr_entries_off, len(abbr_entry_records),
        t9_index_off, len(sorted_t9_keys),
        t9_key_pool_off, len(t9_key_pool),
        t9_refs_off, len(t9_refs),
        en_index_off, len(en_catalog),
        en_key_pool_off, len(en_key_pool),
        en_entries_off, len(en_entry_records),
        en_display_pool_off, len(en_display_pool),
        single_syl_refs_off, len(single_syl_refs),
        0,  # reserved
    )

    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(blob)
    elapsed = time.monotonic() - t0
    size_bytes = len(blob)

    print(
        f"[Dict] Wrote {out_path}: {size_bytes / (1024 * 1024):.2f} MiB ({size_bytes:,} B) in {elapsed:.2f}s\n"
        f"       Chinese exact keys={len(sorted_exact_keys):,}, terms={len(exact_entry_records):,}, "
        f"single_syls={len(single_syl_refs)}, word_pool={len(word_pool) / 1e6:.2f} MB\n"
        f"       Abbr keys={len(sorted_abbr_keys):,}, entries={len(abbr_entry_records):,}\n"
        f"       T9 keys={len(sorted_t9_keys):,}, refs={len(t9_refs):,}\n"
        f"       English keys={len(en_catalog):,}, entries={len(en_entry_records):,}"
    )

    return (
        {
            "size_bytes": size_bytes,
            "exact_keys": len(sorted_exact_keys),
            "exact_entries": len(exact_entry_records),
            "single_syllables": len(single_syl_refs),
            "abbr_keys": len(sorted_abbr_keys),
            "abbr_entries": len(abbr_entry_records),
            "t9_keys": len(sorted_t9_keys),
            "t9_refs": len(t9_refs),
            "en_keys": len(en_catalog),
            "en_entries": len(en_entry_records),
        },
        char_best_weight,
        word_best_weight,
    )


def main(argv: list[str] | None = None) -> int:
    repo = Path(__file__).resolve().parents[2]
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--rime-assets-dir",
        type=Path,
        default=repo / "build/rime-assets",
        help="Path to rime-assets directory containing cn_dicts/, en_dicts/, wanxiang-lts-zh-hans.gram",
    )
    parser.add_argument(
        "--output-dir",
        type=Path,
        default=repo / "ios/Shared/Resources",
        help="Output directory for typeflow_dict.bin and typeflow_bigram.bin",
    )
    parser.add_argument("--max-ext-words", type=int, default=38000)
    parser.add_argument("--max-tencent-words", type=int, default=38000)
    parser.add_argument("--max-abbr-entries", type=int, default=120000)
    parser.add_argument("--max-t9-entries", type=int, default=80000)
    parser.add_argument("--bigram-cap2", type=int, default=180000)
    parser.add_argument("--bigram-cap3", type=int, default=220000)
    parser.add_argument("--bigram-cap4", type=int, default=300000)
    parser.add_argument("--skip-bigram", action="store_true")
    args = parser.parse_args(argv)

    assets = args.rime_assets_dir
    if not assets.exists():
        print(f"Error: rime-assets directory not found: {assets}", file=sys.stderr)
        return 1

    gram_path = assets / "wanxiang-lts-zh-hans.gram"
    dict_out = args.output_dir / "typeflow_dict.bin"
    bigram_out = args.output_dir / "typeflow_bigram.bin"

    with tempfile.TemporaryDirectory(prefix="typeflow_dict_build_") as tmp_str:
        tmp_dir = Path(tmp_str)
        helper_exe: Path | None = None
        if gram_path.exists():
            helper_exe = compile_wanxiang_helper(tmp_dir)
        elif not args.skip_bigram:
            print(
                f"Warning: {gram_path} not found; skipping typeflow_bigram.bin generation",
                file=sys.stderr,
            )

        dict_stats, char_best_weight, word_best_weight = build_dict_bin(
            rime_assets_dir=assets,
            out_path=dict_out,
            helper_exe=helper_exe,
            tmp_dir=tmp_dir,
            max_ext_words=args.max_ext_words,
            max_tencent_words=args.max_tencent_words,
            max_abbr_entries=args.max_abbr_entries,
            max_t9_entries=args.max_t9_entries,
        )

        bigram_stats: dict[str, int] | None = None
        if not args.skip_bigram and helper_exe is not None and gram_path.exists():
            bigram_stats = build_wanxiang_bigram_bin(
                helper_exe=helper_exe,
                gram_path=gram_path,
                char_best_weight=char_best_weight,
                word_best_weight=word_best_weight,
                tmp_dir=tmp_dir,
                out_path=bigram_out,
                cap2=args.bigram_cap2,
                cap3=args.bigram_cap3,
                cap4=args.bigram_cap4,
            )

        total_bytes = dict_stats["size_bytes"] + (bigram_stats["size_bytes"] if bigram_stats else 0)
        print(
            f"[Summary] Combined binary assets: {total_bytes / (1024 * 1024):.2f} MiB "
            f"({total_bytes / 1_000_000:.2f} MB)"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
