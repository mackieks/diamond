// -----------------------------------------------------------------------------
// vijtag_host: the host check of vijtag_stream (tools/vijtag_check.py runs it)
//
//   vijtag_host <file.fs | --synthetic> <out prefix> [standard | fast | turbo] [pause percent]
//
// renders every frame the Wii app would show, puts each on a model of the 480p bus
// (54 MHz bytes: 1280 active and 436 blanking bytes a line, 480 active and 45 blanking
// lines a frame, blanking with random TMS / TDI bits and TCK 0), and reads the JTAG
// clocks back off the bus the way the TAP would: TMS and TDI at each rise of TCK.
// Independently of the encoder it checks that every byte is one the VI passes
// unchanged (0x10 .. 0x1E), and that TMS and TDI are steady from where the profile
// changes them to the end of TCK's high time (12 bytes before each rise and 20 after in
// the standard profile; 2 and 1 at 18 MHz). Writes <prefix>.clk (a byte per clock: TMS | TDI << 1) and
// <prefix>.time (the bus byte of each rise, uint32), and prints the frame count, the
// clocks and the CRC32 of all frames as the Wii app computes it
// -----------------------------------------------------------------------------
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../source/vijtag_stream.h"

#define BLANK_BYTES   436
#define BLANK_LINES   45
#define LINE_TOTAL    (VJ_LINE_BYTES + BLANK_BYTES)

static uint32_t rng = 1;
static uint8_t random_blank(void) {
    // blanking: Y 0x00 and the flag bytes, whose bits 2 and 3 vary; bit 1 is 0
    static const uint8_t blank[4] = { 0x00, 0x2D, 0xB5, 0xBD };
    rng = rng * 1664525u + 1013904223u;
    return blank[(rng >> 24) & 3];
}

static FILE *f_clk, *f_time;
static uint32_t bus_byte;          // the bus byte being looked at
static uint8_t prev_byte;
static uint64_t clocks, bad_range, bad_setup;
static int check_range;            // the stream's frames (not black)
static int setup_bytes, hold_bytes;  // TMS and TDI steady this long before and after a rise

// one line of the active picture, as the TAP sees it
static void bus_line(const uint8_t *line) {
    for (uint32_t i = 0; i < VJ_LINE_BYTES; i++) {
        uint8_t b = line[i];
        if (check_range && (b < 0x10 || b > 0x1E)) {
            bad_range++;
        }
        if (!(prev_byte & 2) && (b & 2)) {
            uint8_t code = (uint8_t)(((b >> 2) & 1) | (((b >> 3) & 1) << 1));
            // steady from the change to the end of the high time (inside this line)
            for (int k = -setup_bytes; k < hold_bytes; k++) {
                int j = (int)i + k;
                if (j < 0 || j >= VJ_LINE_BYTES || ((line[j] >> 2) & 3) != ((b >> 2) & 3)) {
                    bad_setup++;
                    break;
                }
            }
            fputc(code, f_clk);
            fwrite(&bus_byte, 4, 1, f_time);
            clocks++;
        }
        prev_byte = b;
        bus_byte++;
    }
    for (uint32_t i = 0; i < BLANK_BYTES; i++) {
        prev_byte = random_blank();
        bus_byte++;
    }
}

static void bus_frame(const uint8_t *frame, int ours) {
    check_range = ours;
    for (uint32_t l = 0; l < VJ_LINES; l++) {
        bus_line(frame + l * VJ_LINE_BYTES);
    }
    for (uint32_t i = 0; i < BLANK_LINES * LINE_TOTAL; i++) {
        prev_byte = random_blank();
        bus_byte++;
    }
}

int main(int argc, char **argv) {
    if (argc < 3 || argc > 5) {
        fprintf(stderr, "usage: vijtag_host <file.fs | --synthetic> <out prefix> [standard | fast | turbo] [pause percent]\n");
        return 2;
    }
    const vj_profile_t *profile = vj_profile(argc >= 4 ? argv[3] : "standard");
    uint32_t pause_percent = (argc == 5) ? (uint32_t)atoi(argv[4]) : 100;
    // what each profile has to keep, written down here and not taken from the profile:
    // 12 bytes before a rise and 20 after at 1.35 MHz; 2 (37 ns) and 1 (18.5 ns) at 18 MHz
    int slow = (profile == &vj_standard);
    setup_bytes = slow ? 12 : 2;
    hold_bytes = slow ? 20 : 1;
    static uint8_t bits[(VJ_FS_BITS + 64 + 7) / 8];      // room for the parser to find it too long
    uint32_t nbits = VJ_FS_BITS;
    char err[160];
    if (strcmp(argv[1], "--synthetic") == 0) {
        vj_fs_synthetic(bits);
    } else {
        FILE *f = fopen(argv[1], "rb");
        if (!f) {
            perror(argv[1]);
            return 1;
        }
        fseek(f, 0, SEEK_END);
        long len = ftell(f);
        fseek(f, 0, SEEK_SET);
        char *text = malloc((size_t)len);
        if (fread(text, 1, (size_t)len, f) != (size_t)len) {
            fprintf(stderr, "short read\n");
            return 1;
        }
        fclose(f);
        if (vj_fs_parse(text, (size_t)len, bits, VJ_FS_BITS + 64, &nbits, err, sizeof(err))) {
            fprintf(stderr, "parse: %s\n", err);
            return 1;
        }
        free(text);
    }
    if (vj_fs_check(bits, nbits, err, sizeof(err))) {
        fprintf(stderr, "check: %s\n", err);
        return 1;
    }
    char name[512];
    snprintf(name, sizeof(name), "%s.clk", argv[2]);
    f_clk = fopen(name, "wb");
    snprintf(name, sizeof(name), "%s.time", argv[2]);
    f_time = fopen(name, "wb");

    static uint8_t frame[VJ_FRAME_BYTES];
    static uint8_t black[VJ_FRAME_BYTES];
    for (uint32_t i = 0; i < VJ_FRAME_BYTES; i++) {
        black[i] = (i & 1) ? 0x80 : 0x10;
    }
    vj_stream_t s;
    vj_stream_init(&s, bits, profile, pause_percent);
    uint32_t frames = 0, pause_frames = 0, crc = 0;
    for (;;) {
        uint32_t pause_ms = 0;
        vj_frame_end_t end = vj_render_frame(&s, frame, &pause_ms);
        crc = vj_crc32(crc, frame, VJ_FRAME_BYTES);
        bus_frame(frame, 1);
        frames++;
        if (end == VJ_FRAME_LAST) {
            break;
        }
        if (end == VJ_FRAME_PAUSE) {
            uint32_t n = vj_pause_frames(pause_ms);
            for (uint32_t k = 0; k < n; k++) {
                bus_frame(black, 0);
            }
            pause_frames += n;
        }
    }
    fclose(f_clk);
    fclose(f_time);
    printf("frames %u, pause frames %u, clocks %llu (stream %llu), %.2f s at 59.94 Hz\n",
           (unsigned)frames, (unsigned)pause_frames, (unsigned long long)clocks,
           (unsigned long long)s.clocks, (frames + pause_frames) / 59.94);
    printf("profile %s: bytes outside 0x10 .. 0x1E: %llu; rises without %d bytes of setup / %d of hold: %llu\n",
           profile->name, (unsigned long long)bad_range, setup_bytes, hold_bytes,
           (unsigned long long)bad_setup);
    printf("CRC32 of the frames %08X\n", (unsigned)crc);
    return (bad_range || bad_setup || clocks != s.clocks) ? 1 : 0;
}
