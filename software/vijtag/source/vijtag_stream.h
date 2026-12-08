// -----------------------------------------------------------------------------
// vijtag_stream: the Gowin Programmer's embedded-flash sequence for the GW1NR-9
// as 480p frame-buffer bytes that put TCK, TMS and TDI on three
// bits of the VI's digital bus
//
// plain C99 with no libogc: the Wii app (main.c) and the host check (host/vijtag_host.c)
// build the same file
//
// the bus bits: TCK = bit 1, TMS = bit 2, TDI = bit 3, bit 4 = 1, the others 0. Every
// byte is 0x10 .. 0x1E: inside both the Y and C ranges the VI passes unchanged
// Bit 1 is 0 in all NTSC blanking, so TCK stands still there
//
// three profiles (vj_profile_t). The bus carries 54 million bytes a second at 480p:
//
//   standard  a JTAG clock is 40 bytes: TCK low for 20 (the data changes 8 bytes after
//             the fall), high for 20: 1.35 MHz while a line is drawn, the Programmer's
//             cable's rate; 32 clocks a line. Every Run-Test/Idle wait has the capture's
//             clock count. An X-page is 4435 clocks, 139 lines, 4.4 ms; three to a
//             frame. The one first proven on the board
//   fast      a clock is 3 bytes: 18 MHz (the part allows 25 MHz, UG290 table 7-9; two
//             bytes would be 27). TCK low for 2, with the data changing as it falls,
//             high for 1; 426 clocks a line. Every Run-Test/Idle wait keeps its time (14
//             times the clocks, and 64 more for the TAP moves that got shorter). In an
//             X-page each step starts a line: a word is shifted in 2 us and then has
//             the rest of the line and its blanking, 29 us (the Programmer leaves 23 us).
//             An X-page is 67 lines, 2.1 ms; seven to a frame
//   turbo     as fast, but two words a line, 15.9 us apart: 13.7 us of Run-Test/Idle
//             after each. UG290 7.2 asks 13 - 15 us for this part; openFPGALoader uses
//             16 us, the Programmer 23 us: at the documented minimum, not proven. The
//             address keeps a whole line (UG290: 16 us). An X-page is 35 lines, 1.1 ms;
//             thirteen to a frame
//
// what sets the pace is the flash, not TCK: each of the 111,168 words needs its
// programming time, and a 480p line (31.8 us) holds one comfortably, two barely
//
// an X-page (ConfigEnable .. Noop) is never split across frames, so the VI's vertical
// blanking or a late frame never falls inside one
// -----------------------------------------------------------------------------
#ifndef VIJTAG_STREAM_H
#define VIJTAG_STREAM_H

#include <stddef.h>
#include <stdint.h>

#define VJ_LINE_BYTES       1280                     // 640 pixels, Y and C
#define VJ_LINES            480
#define VJ_FRAME_BYTES      (VJ_LINE_BYTES * VJ_LINES)

#define VJ_FS_BITS          3555440u                 // a GW1NR-9 .fs body, uncompressed
#define VJ_FS_BYTES         ((VJ_FS_BITS + 7) / 8)
#define VJ_PAGE_WORDS       64
#define VJ_PAGE_BITS        (VJ_PAGE_WORDS * 32)
#define VJ_PAGES            ((VJ_FS_BITS + VJ_PAGE_BITS - 1) / VJ_PAGE_BITS)    // 1737

// ---- the .fs: its body bits in file order, bit i in byte i / 8, MSB first
// text -> bits. Returns 0, or -1 with a message in err
int vj_fs_parse(const char *text, size_t len, uint8_t *bits, uint32_t max_bits, uint32_t *nbits,
                char *err, size_t err_len);
// a GW1NR-9 bitstream? (length, preamble, A5C3, the ID code 0x1100481B). 0 or -1 + err
int vj_fs_check(const uint8_t *bits, uint32_t nbits, char *err, size_t err_len);
// a made-up bitstream with a real header, for Dolphin and the host check
void vj_fs_synthetic(uint8_t *bits);
uint32_t vj_fs_bit(const uint8_t *bits, uint32_t i);
uint32_t vj_crc32(uint32_t crc, const uint8_t *data, size_t len);

// ---- a profile: how fast, and how the waits are kept
typedef struct {
    const char *name;
    uint32_t bytes_per_clock;
    uint32_t low_bytes;        // TCK low for these, high for the rest
    uint32_t change_at;        // TMS and TDI change this many bytes after TCK falls
    uint32_t idle_mul;         // Run-Test/Idle clocks: the capture's count x idle_mul
    uint32_t idle_add;         // ... + idle_add
    uint32_t line_starts;      // 0, or in how many places of a line an X-page's step starts
    uint32_t start_slot[2];    // ... and where (clocks from the line's start)
    uint32_t page_lines;       // lines an X-page takes then
} vj_profile_t;

extern const vj_profile_t vj_standard;
extern const vj_profile_t vj_fast;
extern const vj_profile_t vj_turbo;
// by name; the standard one for any other
const vj_profile_t *vj_profile(const char *name);

// ---- the stream
typedef struct {
    const uint8_t *bits;       // the .fs body (VJ_FS_BITS)
    const vj_profile_t *profile;
    uint32_t pause_percent;    // of each of the Programmer's pauses
    uint8_t  idle_line[VJ_LINE_BYTES];    // a line of Run-Test/Idle clocks
    uint32_t pc;               // the step of the sequence
    uint32_t page;             // the X-page being written
    uint32_t page_step;        // its step: 0 ConfigEnable, 1 EF-Program, 2 address,
                               // 3 .. 66 words, 67 Config Disable, 68 Noop
    uint8_t  seq_tms[64];      // the clocks of the shift being sent
    uint8_t  seq_tdi[64];
    uint32_t seq_len;
    uint32_t seq_pos;
    uint32_t idle_left;        // Run-Test/Idle clocks after it
    uint32_t hold_left;        // clock slots with TCK held low before it
    uint8_t  tms;              // the last clock's TMS and TDI (held while TCK is low)
    uint8_t  tdi;
    uint32_t frame_clocks_left;
    uint64_t clocks;           // sent so far
    int      ended;
} vj_stream_t;

// what a frame ends with
typedef enum {
    VJ_FRAME_MORE,             // the next frame goes straight on
    VJ_FRAME_PAUSE,            // then TCK stops for *pause_ms (black frames)
    VJ_FRAME_LAST              // the sequence ended in this frame
} vj_frame_end_t;

// pause_percent: how much of each of the Programmer's pauses to keep (100: all; 0: 1 ms each)
void vj_stream_init(vj_stream_t *s, const uint8_t *bits, const vj_profile_t *profile,
                    uint32_t pause_percent);
// one frame (VJ_FRAME_BYTES) of bus bytes, in frame-buffer order
vj_frame_end_t vj_render_frame(vj_stream_t *s, uint8_t *frame, uint32_t *pause_ms);
// black frames for a pause: whole frames, and one more
uint32_t vj_pause_frames(uint32_t pause_ms);

#endif
