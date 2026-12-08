// -----------------------------------------------------------------------------
// vijtag_stream: see vijtag_stream.h
//
// the sequence is the Programmer's "embFlash Erase, Program" as captured with the U2X
// cable (captures/jtag/embFlash_erase_program.dsl), from the instruction after
// its opening reads to the last Reprogram, the reads included (they are harmless, and
// this keeps the replay the capture op for op). The instructions are followed by as many
// Run-Test/Idle clocks as the capture has, and where the cable stopped TCK for a while
// the stream stops it for at least as long (black frames)
// -----------------------------------------------------------------------------
#include "vijtag_stream.h"

#include <stdio.h>
#include <string.h>

// ---- the sequence's steps
typedef enum {
    OP_RESET,       // TMS high 8 clocks: Test-Logic-Reset
    OP_IR,          // an instruction (8 bits)
    OP_DR,          // a data shift of `len` bits of `value` (LSB first)
    OP_PAUSE,       // TCK stops for `idle` ms
    OP_PAGES,       // the X-pages: the bitstream
    OP_END
} op_kind_t;

typedef struct {
    uint8_t  kind;
    uint8_t  len;
    uint32_t value;
    uint32_t idle;   // Run-Test/Idle clocks after it (OP_PAUSE: milliseconds)
} op_t;

#define IR(v)        { OP_IR, 8, (v), 7 }
#define IR_IDLE(v, n) { OP_IR, 8, (v), (n) }
#define READ56       { OP_DR, 56, 0, 7 }
#define PAUSE(ms)    { OP_PAUSE, 0, 0, (ms) }

// instructions (UG290 7.2)
#define NOOP            0x02
#define SRAM_ERASE      0x05
#define SRAM_ERASE_DONE 0x09
#define READ_ID         0x11
#define CONFIG_ENABLE   0x15
#define CONFIG_DISABLE  0x3A
#define REPROGRAM       0x3C
#define READ_STATUS     0x41
#define EF_PROGRAM      0x71
#define EFLASH_ERASE    0x75

// the capture's ops 11 .. 50, the X-pages, and the end. Comments: the capture's op numbers
static const op_t program[] = {
    { OP_RESET, 0, 0, 7 },
    // SRAM erase, twice (11 - 26)
    IR(READ_ID), IR(CONFIG_ENABLE), IR(SRAM_ERASE), IR_IDLE(NOOP, 7991), IR(SRAM_ERASE_DONE),
    IR(NOOP), IR(CONFIG_DISABLE), IR(NOOP), PAUSE(100),
    IR(READ_ID), IR(CONFIG_ENABLE), IR(SRAM_ERASE), IR_IDLE(NOOP, 7991), IR(SRAM_ERASE_DONE),
    IR(NOOP), IR(CONFIG_DISABLE), IR(NOOP), PAUSE(200),
    // status and ID (27 - 30)
    IR(READ_STATUS), READ56, IR(READ_ID), READ56, PAUSE(10),
    // the flash erase (31 - 40): 199,511 clocks of Run-Test/Idle, then Reprogram
    IR(CONFIG_ENABLE), IR(EFLASH_ERASE), { OP_DR, 32, 0, 199511 }, IR(CONFIG_DISABLE), IR(NOOP),
    IR(READ_ID), IR(CONFIG_DISABLE), IR(NOOP), IR(REPROGRAM), IR(NOOP), PAUSE(500),
    // ID and status (41 - 50)
    IR(READ_ID), READ56, IR(READ_ID), READ56, IR(READ_STATUS), READ56, IR(READ_STATUS), READ56,
    IR(READ_STATUS), READ56, PAUSE(61),
    // the bitstream (51 ...)
    { OP_PAGES, 0, 0, 0 },
    // the end: Reprogram, so the part boots from the flash
    PAUSE(604), IR(CONFIG_DISABLE), IR(NOOP), IR(REPROGRAM), IR(NOOP), PAUSE(501),
    { OP_END, 0, 0, 0 },
};

// the capture's Run-Test/Idle clocks after an instruction, and after a flash word
#define IR_IDLE_CLOCKS    7
#define WORD_IDLE_CLOCKS  31

// name, bytes a clock, TCK low, data change, idle x and +, starts a line, where, page lines
const vj_profile_t vj_standard = { "standard", 40, 20, 8, 1, 0, 0, { 0, 0 }, 0 };
// 67 lines: ConfigEnable and EF-Program, the address, 64 words, Config Disable and Noop
const vj_profile_t vj_fast     = { "fast", 3, 2, 0, 14, 64, 1, { 0, 0 }, 3 + VJ_PAGE_WORDS };
// 35 lines: the 64 words take 32. The second start is half a line period on: (1280 + 436
// blanking) / 2 = 858 bytes = 286 clocks
const vj_profile_t vj_turbo    = { "turbo", 3, 2, 0, 14, 64, 2, { 0, 286 }, 3 + VJ_PAGE_WORDS / 2 };

const vj_profile_t *vj_profile(const char *name) {
    if (name && strcmp(name, vj_fast.name) == 0) {
        return &vj_fast;
    }
    if (name && strcmp(name, vj_turbo.name) == 0) {
        return &vj_turbo;
    }
    return &vj_standard;
}

// whole clocks in a line; a line's last bytes, if a clock doesn't divide it, keep TCK low
static uint32_t clocks_per_line(const vj_profile_t *p) {
    return VJ_LINE_BYTES / p->bytes_per_clock;
}

// Run-Test/Idle clocks for a wait the capture has `clocks` of
static uint32_t idle_clocks(const vj_profile_t *p, uint32_t clocks) {
    return clocks * p->idle_mul + p->idle_add;
}

// clock slots of one X-page: by lines, or ConfigEnable, EF-Program (4 + 8 + 1 clocks and
// the wait, each), the address and 64 words (3 + 32 + 1 and the wait), Config Disable, Noop
static uint32_t page_clocks(const vj_profile_t *p) {
    if (p->line_starts) {
        return p->page_lines * clocks_per_line(p);
    }
    return 4 * (4 + 8 + 1 + idle_clocks(p, IR_IDLE_CLOCKS)) +
           (1 + VJ_PAGE_WORDS) * (3 + 32 + 1 + idle_clocks(p, WORD_IDLE_CLOCKS));
}

// TCK held low before each step outside the X-pages: 24,000 bytes, 444 us. The cable
// left 0.1 - 0.43 ms between them (USB turnarounds); inside the X-pages its steps follow
// each other at once (9 us), and so do ours
#define HOLD_BYTES    24000

// the first flash word, in place of the .fs's first 32 bits (ones): "GW1N"
#define FLASH_HEADER  0x4757314Eu

// ============================================================ the .fs
uint32_t vj_fs_bit(const uint8_t *bits, uint32_t i) {
    return (bits[i >> 3] >> (7 - (i & 7))) & 1u;
}

static void set_bit(uint8_t *bits, uint32_t i, uint32_t v) {
    if (v) {
        bits[i >> 3] |= (uint8_t)(0x80u >> (i & 7));
    } else {
        bits[i >> 3] &= (uint8_t)~(0x80u >> (i & 7));
    }
}

int vj_fs_parse(const char *text, size_t len, uint8_t *bits, uint32_t max_bits, uint32_t *nbits,
                char *err, size_t err_len) {
    uint32_t n = 0;
    uint32_t line = 1;
    size_t i = 0;
    memset(bits, 0, (max_bits + 7) / 8);
    while (i < len) {
        // a line: a comment, or 0s and 1s
        int comment = (i + 1 < len && text[i] == '/' && text[i + 1] == '/');
        while (i < len && text[i] != '\n') {
            char c = text[i++];
            if (comment || c == '\r' || c == ' ' || c == '\t') {
                continue;
            }
            if (c != '0' && c != '1') {
                snprintf(err, err_len, "line %u: '%c' is not a bit", (unsigned)line, c);
                return -1;
            }
            if (n >= max_bits) {
                snprintf(err, err_len, "more than %u bits", (unsigned)max_bits);
                return -1;
            }
            set_bit(bits, n++, (uint32_t)(c - '0'));
        }
        i++;
        line++;
    }
    *nbits = n;
    return 0;
}

static uint32_t field(const uint8_t *bits, uint32_t first, uint32_t count) {
    uint32_t v = 0;
    for (uint32_t k = 0; k < count; k++) {
        v = (v << 1) | vj_fs_bit(bits, first + k);
    }
    return v;
}

int vj_fs_check(const uint8_t *bits, uint32_t nbits, char *err, size_t err_len) {
    if (nbits != VJ_FS_BITS) {
        snprintf(err, err_len, "%u bits, not %u (a GW1NR-9 .fs without compression)",
                 (unsigned)nbits, (unsigned)VJ_FS_BITS);
        return -1;
    }
    for (uint32_t k = 0; k < 176; k++) {
        if (!vj_fs_bit(bits, k)) {
            snprintf(err, err_len, "bit %u of the preamble isn't 1", (unsigned)k);
            return -1;
        }
    }
    if (field(bits, 176, 16) != 0xA5C3u) {
        snprintf(err, err_len, "no A5C3 after the preamble");
        return -1;
    }
    if (field(bits, 224, 32) != 0x1100481Bu) {
        snprintf(err, err_len, "ID code %08X, not 1100481B (GW1NR-9C)", (unsigned)field(bits, 224, 32));
        return -1;
    }
    return 0;
}

void vj_fs_synthetic(uint8_t *bits) {
    // the real header's first 256 bits, then a pseudo-random body
    uint32_t x = 12345;
    memset(bits, 0, VJ_FS_BYTES);
    for (uint32_t k = 0; k < VJ_FS_BITS; k++) {
        x = x * 1103515245u + 12345u;
        set_bit(bits, k, (x >> 16) & 1u);
    }
    for (uint32_t k = 0; k < 176; k++) {
        set_bit(bits, k, 1);
    }
    for (uint32_t k = 0; k < 16; k++) {
        set_bit(bits, 176 + k, (0xA5C3u >> (15 - k)) & 1u);
    }
    for (uint32_t k = 0; k < 64; k++) {
        uint64_t v = 0x060000001100481BULL;
        set_bit(bits, 192 + k, (uint32_t)(v >> (63 - k)) & 1u);
    }
}

// CRC-32 (as zlib's), a table at a time: a frame is 614 KB, every 16.7 ms
uint32_t vj_crc32(uint32_t crc, const uint8_t *data, size_t len) {
    static uint32_t table[256];
    if (!table[1]) {
        for (uint32_t n = 0; n < 256; n++) {
            uint32_t c = n;
            for (int k = 0; k < 8; k++) {
                c = (c >> 1) ^ (0xEDB88320u & (0u - (c & 1u)));
            }
            table[n] = c;
        }
    }
    crc = ~crc;
    for (size_t i = 0; i < len; i++) {
        crc = (crc >> 8) ^ table[(crc ^ data[i]) & 0xFFu];
    }
    return ~crc;
}

// ============================================================ the stream
// bit i of the flash's data: "GW1N", the .fs from bit 32 on, then ones to the page's end
static uint32_t flash_bit(const vj_stream_t *s, uint32_t i) {
    if (i < 32) {
        return (FLASH_HEADER >> (31 - i)) & 1u;
    }
    if (i < VJ_FS_BITS) {
        return vj_fs_bit(s->bits, i);
    }
    return 1;
}

static void seq_add(vj_stream_t *s, uint32_t tms, uint32_t tdi) {
    s->seq_tms[s->seq_len] = (uint8_t)tms;
    s->seq_tdi[s->seq_len] = (uint8_t)tdi;
    s->seq_len++;
}

// from Run-Test/Idle: Shift-IR or Shift-DR, the bits (TMS high with the last), Update,
// then `idle` clocks in Run-Test/Idle
static void load_shift(vj_stream_t *s, int ir, uint32_t len, const uint8_t *tdi_bits, uint32_t idle) {
    s->seq_len = 0;
    s->seq_pos = 0;
    seq_add(s, 1, 0);                  // Select-DR-Scan
    if (ir) {
        seq_add(s, 1, 0);              // Select-IR-Scan
    }
    seq_add(s, 0, 0);                  // Capture
    seq_add(s, 0, 0);                  // Shift
    for (uint32_t k = 0; k < len; k++) {
        seq_add(s, k == len - 1, tdi_bits[k]);
    }
    seq_add(s, 1, 0);                  // Exit1 -> Update
    s->idle_left = idle;
}

static void load_value(vj_stream_t *s, int ir, uint32_t len, uint32_t value, uint32_t idle) {
    uint8_t b[64];
    for (uint32_t k = 0; k < len; k++) {
        b[k] = (k < 32) ? (uint8_t)((value >> k) & 1u) : 0;
    }
    load_shift(s, ir, len, b, idle);
}

void vj_stream_init(vj_stream_t *s, const uint8_t *bits, const vj_profile_t *profile,
                    uint32_t pause_percent) {
    memset(s, 0, sizeof(*s));
    s->bits = bits;
    s->profile = profile;
    s->pause_percent = pause_percent;
    // Run-Test/Idle clocks (TMS 0, TDI 0): TCK low, then high
    for (uint32_t i = 0; i < VJ_LINE_BYTES; i++) {
        s->idle_line[i] = (i % profile->bytes_per_clock < profile->low_bytes) ? 0x10 : 0x12;
    }
}

// the next step of an X-page. Returns 0, or 1 when the page is done
static int load_page_step(vj_stream_t *s) {
    uint32_t step = s->page_step;
    uint32_t ir_idle = idle_clocks(s->profile, IR_IDLE_CLOCKS);
    // where steps start at set places of a line, a word's wait is the way to the next
    // place (and the blanking): the capture's count is only the least
    uint32_t word_idle = s->profile->line_starts ? WORD_IDLE_CLOCKS
                                                  : idle_clocks(s->profile, WORD_IDLE_CLOCKS);
    if (step == 0) {
        load_value(s, 1, 8, CONFIG_ENABLE, ir_idle);
    } else if (step == 1) {
        load_value(s, 1, 8, EF_PROGRAM, ir_idle);
    } else if (step == 2) {
        load_value(s, 0, 32, s->page * VJ_PAGE_WORDS, word_idle);
    } else if (step < 3 + VJ_PAGE_WORDS) {
        // a word: its value's MSB is the earlier bit, and it goes LSB first
        uint32_t first = (s->page * VJ_PAGE_WORDS + (step - 3)) * 32;
        uint8_t b[32];
        for (uint32_t k = 0; k < 32; k++) {
            b[k] = (uint8_t)flash_bit(s, first + 31 - k);
        }
        load_shift(s, 0, 32, b, word_idle);
    } else if (step == 3 + VJ_PAGE_WORDS) {
        load_value(s, 1, 8, CONFIG_DISABLE, ir_idle);
    } else {
        load_value(s, 1, 8, NOOP, ir_idle);
        s->page_step = 0;
        s->page++;
        return 1;
    }
    s->page_step++;
    return 0;
}

// the next clock: 1 (in *tms, *tdi), 2 for a clock's time with TCK held low, 0 for a stop
// (*pause_ms > 0: a pause; 0: the rest of the frame stays still, so an X-page starts on
// the next), -1 at the end
static int next_clock(vj_stream_t *s, uint32_t *tms, uint32_t *tdi, uint32_t *pause_ms) {
    for (;;) {
        if (s->hold_left) {
            s->hold_left--;
            return 2;
        }
        if (s->seq_pos < s->seq_len) {
            *tms = s->seq_tms[s->seq_pos];
            *tdi = s->seq_tdi[s->seq_pos];
            s->seq_pos++;
            return 1;
        }
        if (s->idle_left) {
            s->idle_left--;
            *tms = 0;
            *tdi = 0;
            return 1;
        }
        const op_t *op = &program[s->pc];
        const vj_profile_t *pr = s->profile;
        switch (op->kind) {
            case OP_RESET:
                s->seq_len = 0;
                s->seq_pos = 0;
                for (int k = 0; k < 8; k++) {
                    seq_add(s, 1, 0);
                }
                s->idle_left = idle_clocks(pr, op->idle);
                s->pc++;
                break;
            case OP_IR:
                load_value(s, 1, 8, op->value, idle_clocks(pr, op->idle));
                s->hold_left = HOLD_BYTES / pr->bytes_per_clock;
                s->pc++;
                break;
            case OP_DR:
                load_value(s, 0, op->len, op->value, idle_clocks(pr, op->idle));
                s->hold_left = HOLD_BYTES / pr->bytes_per_clock;
                s->pc++;
                break;
            case OP_PAUSE: {
                // the Programmer's pause, or the part of it asked for. Whole pauses, and
                // parts of a frame's time or more, are black frames; a shorter part is
                // TCK held low where it is (1 ms at least)
                uint32_t ms = op->idle * s->pause_percent / 100;
                s->pc++;
                if (s->pause_percent >= 100 || ms >= 17) {
                    *pause_ms = ms;
                    return 0;
                }
                if (ms < 1) {
                    ms = 1;
                }
                s->hold_left = ms * 54000 / pr->bytes_per_clock;
                break;
            }
            case OP_PAGES:
                if (s->page == VJ_PAGES) {
                    s->pc++;
                    break;
                }
                if (pr->line_starts && s->page_step != 1 && s->page_step != 4 + VJ_PAGE_WORDS) {
                    // this step starts at a set place of a line (EF-Program and Noop
                    // follow their instruction). The page and the first word, which
                    // comes after the address, start a line; the others at any of the
                    // places. Run-Test/Idle clocks up to there
                    uint32_t cpl = clocks_per_line(pr);
                    uint32_t pos = (cpl - s->frame_clocks_left % cpl) % cpl;
                    uint32_t target = (pos == 0) ? 0 : cpl;
                    if (pos != 0 && s->page_step != 0 && s->page_step != 3) {
                        for (uint32_t k = 0; k < pr->line_starts; k++) {
                            if (pr->start_slot[k] >= pos && pr->start_slot[k] < target) {
                                target = pr->start_slot[k];
                            }
                        }
                    }
                    if (s->page_step == 0 && s->frame_clocks_left < (target - pos) + page_clocks(pr)) {
                        *pause_ms = 0;
                        return 0;
                    }
                    if (target != pos) {
                        s->idle_left = target - pos;
                        break;
                    }
                } else if (s->page_step == 0 && s->frame_clocks_left < page_clocks(pr)) {
                    *pause_ms = 0;
                    return 0;
                }
                load_page_step(s);
                break;
            default:
                s->ended = 1;
                return -1;
        }
    }
}

// one clock's bytes: TCK low with the old data, low with the new, then high
static void put_clock(const vj_profile_t *pr, uint8_t *p, uint32_t old_tms, uint32_t old_tdi,
                      uint32_t tms, uint32_t tdi) {
    uint8_t before = (uint8_t)(0x10 | (old_tms << 2) | (old_tdi << 3));
    uint8_t low    = (uint8_t)(0x10 | (tms << 2) | (tdi << 3));
    uint32_t i = 0;
    for (; i < pr->change_at; i++) {
        p[i] = before;
    }
    for (; i < pr->low_bytes; i++) {
        p[i] = low;
    }
    for (; i < pr->bytes_per_clock; i++) {
        p[i] = low | 0x02;
    }
}

vj_frame_end_t vj_render_frame(vj_stream_t *s, uint8_t *frame, uint32_t *pause_ms) {
    const vj_profile_t *pr = s->profile;
    uint32_t bpc = pr->bytes_per_clock;
    uint32_t cpl = clocks_per_line(pr);
    vj_frame_end_t end = VJ_FRAME_MORE;
    int still = s->ended;                 // TCK stands still for the rest of the frame
    *pause_ms = 0;
    if (s->ended) {
        end = VJ_FRAME_LAST;
    }
    for (uint32_t line = 0; line < VJ_LINES; line++) {
        uint8_t *row = frame + line * VJ_LINE_BYTES;
        uint32_t c = 0;
        while (c < cpl && !still) {
            uint8_t *p = row + c * bpc;
            uint32_t tms = 0;
            uint32_t tdi = 0;
            uint32_t pause = 0;
            // a run of Run-Test/Idle clocks, to the line's end at most: copied whole
            if (!s->hold_left && s->seq_pos == s->seq_len && s->idle_left && !s->tms && !s->tdi) {
                uint32_t n = cpl - c;
                if (n > s->idle_left) {
                    n = s->idle_left;
                }
                memcpy(p, s->idle_line, n * bpc);
                s->idle_left -= n;
                s->clocks += n;
                c += n;
                continue;
            }
            s->frame_clocks_left = (VJ_LINES - line) * cpl - c;
            int r = next_clock(s, &tms, &tdi, &pause);
            if (r == 1) {
                put_clock(pr, p, s->tms, s->tdi, tms, tdi);
                s->tms = (uint8_t)tms;
                s->tdi = (uint8_t)tdi;
                s->clocks++;
                c++;
            } else if (r == 2) {
                memset(p, 0x10 | (s->tms << 2) | (s->tdi << 3), bpc);
                c++;
            } else {
                still = 1;
                if (r < 0) {
                    end = VJ_FRAME_LAST;
                } else if (pause) {
                    end = VJ_FRAME_PAUSE;
                    *pause_ms = pause;
                }
            }
        }
        // the rest of the line: TCK low, TMS and TDI as they are. That is the whole of
        // it once TCK stands still, and else the bytes a clock doesn't divide
        memset(row + c * bpc, 0x10 | (s->tms << 2) | (s->tdi << 3), VJ_LINE_BYTES - c * bpc);
    }
    return end;
}

uint32_t vj_pause_frames(uint32_t pause_ms) {
    // 59.94 frames a second: a frame is 16.7 ms
    return (pause_ms * 60u + 999u) / 1000u + 1u;
}
