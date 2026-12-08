// -----------------------------------------------------------------------------
// vijtag: programs the GW1NR-9's embedded flash from the Wii, with the VI's digital bus
// as the JTAG cable ("viJTAG")
//
// three bus bits are jumpered to the FPGA's JTAG pins: VData[1] -> TCK, VData[2] -> TMS,
// VData[3] -> TDI (vijtag_stream.h has the coding). There is no TDO: the app replays
// the Gowin Programmer's own sequence blind, and the part proves it worked by booting
//
// what it does:
//   1. loads diamond_lcd.fs from the USB drive (the app's folder, then the drive's
//      root; sd: as well) and checks it is a GW1NR-9 bitstream
//   2. A on Wii Remote 1: switches to 480p (TVNtsc480Prog, whatever the cable: the bus
//      carries it anyway), and shows the stream's frames, each exactly once, black
//      frames where TCK has to stand still. Three speeds (vijtag_stream.h): A standard,
//      12 s; 1 fast, 7 s; 2 turbo, 5 s. + and - choose how much of the Programmer's
//      pauses is kept (2 s of each run; none: turbo in 2.5 s)
//   3. back to the console's mode, with what happened: frames, and whether the VI's
//      frame-buffer register followed the frames one for one (else run it again)
//
// every other picture the app shows has bit 1 cleared in every byte (the text screen is
// drawn off-screen and copied with the bit masked), but for a band at the top of the
// text screen that holds the TAP in Test-Logic-Reset (present()). So the TAP only
// leaves reset for the stream. Before the app starts and after it exits, the jumpers
// see whatever is shown
//
// frames: a pre-retrace callback gives the VI its next frame buffer at every retrace:
// the next frame in the queue, or black if there is none. So each frame is shown once,
// and a late one only adds a black frame (TCK still), never a repeat
//
// under Dolphin (/dev/dolphin opens) it streams sd:/diamond_lcd.fs if there is one, else
// a made-up bitstream (vj_fs_synthetic), prints to Dolphin's log, and powers off. The
// frames' CRC32 it prints must equal the host build's (wii/vijtag/host) for the same input
// -----------------------------------------------------------------------------

#include <gccore.h>
#include <fat.h>
#include <ogc/lwp_watchdog.h>
#include <wiiuse/wpad.h>
#include <malloc.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "vijtag_stream.h"

#define NBUF        5             // frame buffers for the stream
#define QUEUE_LEN   64
#define FREE_AFTER  4             // retraces after it was handed to the VI
#define LOG_MAX     4096          // retraces logged
#define FS_NAME     "diamond_lcd.fs"

// the VI's top-field frame-buffer register
#define VI_TFBL     (*(volatile u32 *)0xCC00201C)

static GXRModeObj mode;           // the console's own mode: the text
static GXRModeObj stream_mode;    // 480p: the stream
static u8 *console_draw;          // the console draws here (off-screen) ...
static u8 *console_show;          // ... and this is shown, bit 1 cleared
static u32 console_bytes;
static u8 *black_xfb;
static u8 *data_xfb[NBUF];

// ---- the frame queue, filled by main, emptied by the retrace callback
static volatile s8  queue[QUEUE_LEN];         // buffer id, or -1: black
static volatile u32 q_head, q_tail;
static volatile u32 retraces;
static volatile u32 handed_at[NBUF];
static volatile u8  busy[NBUF];               // queued or with the VI
static volatile u32 frame_of[NBUF];           // the stream frame a buffer holds
static volatile int streaming;
static volatile u32 underruns;                // black frames for want of a frame
// ---- the log: per retrace, what was handed over (frame number, or -1) and the
// register as the retrace found it
static s32 log_handed[LOG_MAX];
static s8  log_buf[LOG_MAX];
static u32 log_tfbl[LOG_MAX];
static volatile u32 log_n;
static u32 tfbl_black, tfbl_data[NBUF];

static void pre_retrace(u32 count) {
    (void)count;
    u32 n = log_n;
    s32 id = -1;
    if (q_head != q_tail) {
        id = queue[q_head % QUEUE_LEN];
        q_head = q_head + 1;
    } else if (streaming) {
        underruns = underruns + 1;
    }
    if (n < LOG_MAX) {
        log_tfbl[n] = VI_TFBL;
        log_handed[n] = (id >= 0) ? (s32)frame_of[id] : -1;
        log_buf[n] = id;
        log_n = n + 1;
    }
    VIDEO_SetNextFramebuffer(id >= 0 ? data_xfb[id] : black_xfb);
    VIDEO_Flush();
    if (id >= 0) {
        handed_at[id] = retraces;
    }
    retraces = retraces + 1;
}

// ---- the text screen, with bit 1 (TCK) cleared everywhere but in its top RESET_ROWS:
// there TMS (bit 2) is high and TCK toggles every 20 bytes (32 clocks a row, 0x14 /
// 0x16, near black), so every field holds the TAP in Test-Logic-Reset. A blank FPGA's
// TAP, wired to the video, otherwise wanders into instructions that drive its pins
// (boundary scan) and fights the VI bus; this ends that as soon as the app
// is on screen. To a running design's TAP it does nothing: Test-Logic-Reset is its
// resting state, reached through Select-DR and Select-IR, which capture nothing
#define RESET_ROWS  4
static void present(void) {
    u32 row_bytes = (u32)mode.fbWidth * 2;
    for (u32 i = 0; i < console_bytes; i++) {
        u8 b = console_draw[i] & 0xFD;
        // a Y above 0xEB is clamped to 0xEB, which has bit 1 set
        if (!(i & 1) && b > 0xE9) {
            b = 0xE9;
        }
        if (i < RESET_ROWS * row_bytes) {
            b = (u8)(0x14 | ((((i % row_bytes) / 20) & 1) << 1));
        }
        console_show[i] = b;
    }
    DCFlushRange(console_show, console_bytes);
}

static void fill(u8 *xfb, u32 bytes, u8 y, u8 c) {
    for (u32 i = 0; i < bytes; i += 2) {
        xfb[i] = y;
        xfb[i + 1] = c;
    }
    DCFlushRange(xfb, bytes);
}

// a change of video mode: black while the VI is reprogrammed
static void switch_mode(GXRModeObj *m, void *xfb) {
    VIDEO_SetBlack(true);
    VIDEO_Flush();
    VIDEO_WaitVSync();
    VIDEO_Configure(m);
    VIDEO_SetNextFramebuffer(xfb);
    VIDEO_Flush();
    VIDEO_WaitVSync();
    VIDEO_WaitVSync();
    VIDEO_SetBlack(false);
    VIDEO_Flush();
    VIDEO_WaitVSync();
    VIDEO_WaitVSync();
}

static u32 tfbl_of(void *xfb) {
    VIDEO_SetNextFramebuffer(xfb);
    VIDEO_Flush();
    VIDEO_WaitVSync();
    VIDEO_WaitVSync();
    return VI_TFBL;
}

// ---- the bitstream
static u8 *fs_bits;
static char fs_path[256];

static int load_fs(int argc, char **argv) {
    char dir[200] = "";
    if (argc > 0 && argv[0]) {
        strncpy(dir, argv[0], sizeof(dir) - 1);
        char *slash = strrchr(dir, '/');
        if (slash) {
            slash[1] = 0;
        } else {
            dir[0] = 0;
        }
    }
    const char *tries[4] = { dir, "usb:/", "sd:/", NULL };
    FILE *f = NULL;
    for (int k = 0; tries[k] && !f; k++) {
        if (!tries[k][0]) {
            continue;
        }
        snprintf(fs_path, sizeof(fs_path), "%s%s", tries[k], FS_NAME);
        f = fopen(fs_path, "rb");
    }
    if (!f) {
        printf(" %s not found (the app's folder, usb:/, sd:/)\n", FS_NAME);
        return -1;
    }
    fseek(f, 0, SEEK_END);
    long len = ftell(f);
    fseek(f, 0, SEEK_SET);
    char *text = malloc((size_t)len + 1);
    if (!text || fread(text, 1, (size_t)len, f) != (size_t)len) {
        printf(" %s: can't read it (%ld bytes)\n", fs_path, len);
        fclose(f);
        return -1;
    }
    fclose(f);
    printf(" %s: %ld bytes\n", fs_path, len);
    // the comment lines that tell which build it is
    static const char *keys[] = { "//Device:", "//CheckSum:", "//UserCode:", "//Compress:",
                                  "//Created Time:", NULL };
    for (long i = 0; i < len; i++) {
        if ((i == 0 || text[i - 1] == '\n') && text[i] == '/') {
            for (int k = 0; keys[k]; k++) {
                size_t kl = strlen(keys[k]);
                if (i + (long)kl <= len && memcmp(text + i, keys[k], kl) == 0) {
                    char line[64];
                    int n = 0;
                    for (long j = i + 2; j < len && text[j] != '\n' && text[j] != '\r' && n < 60; j++) {
                        line[n++] = text[j];
                    }
                    line[n] = 0;
                    printf("   %s\n", line);
                }
            }
        }
    }
    char err[160];
    u32 nbits = 0;
    int r = vj_fs_parse(text, (size_t)len, fs_bits, VJ_FS_BITS + 64, &nbits, err, sizeof(err));
    free(text);
    if (r || vj_fs_check(fs_bits, nbits, err, sizeof(err))) {
        printf(" not usable: %s\n", err);
        return -1;
    }
    return 0;
}

// ---- the stream
typedef struct {
    u32 frames, pause_frames, crc, waits_for_buffer;
    u64 clocks;
    u32 ms;
    int one_for_one;
    int lag;
} result_t;

// a buffer is free once FREE_AFTER retraces have passed since the VI got it
static int free_buffer(void) {
    for (;;) {
        for (int b = 0; b < NBUF; b++) {
            if (!busy[b]) {
                return b;
            }
            if (handed_at[b] != 0xFFFFFFFFu && retraces - handed_at[b] >= FREE_AFTER) {
                busy[b] = 0;
                return b;
            }
        }
        VIDEO_WaitVSync();
    }
}

static void push(s8 id) {
    while (q_tail - q_head >= QUEUE_LEN - 1) {
        VIDEO_WaitVSync();
    }
    queue[q_tail % QUEUE_LEN] = id;
    q_tail = q_tail + 1;
}

static void run_stream(result_t *res, const vj_profile_t *profile, u32 pause_percent) {
    static vj_stream_t s;
    memset(res, 0, sizeof(*res));
    // 480p, black: the bus settles
    switch_mode(&stream_mode, black_xfb);
    tfbl_black = tfbl_of(black_xfb);
    for (int b = 0; b < NBUF; b++) {
        fill(data_xfb[b], VJ_FRAME_BYTES, 0x10, 0x10);
        tfbl_data[b] = tfbl_of(data_xfb[b]);
        busy[b] = 0;
        handed_at[b] = 0xFFFFFFFFu;
    }
    tfbl_of(black_xfb);
    for (int i = 0; i < 30; i++) {
        VIDEO_WaitVSync();
    }

    q_head = q_tail = 0;
    log_n = 0;
    underruns = 0;
    streaming = 1;
    u64 t0 = gettime();
    VIDEO_SetPreRetraceCallback(pre_retrace);
    vj_stream_init(&s, fs_bits, profile, pause_percent);
    for (;;) {
        int b = free_buffer();
        u32 pause_ms = 0;
        vj_frame_end_t end = vj_render_frame(&s, data_xfb[b], &pause_ms);
        DCFlushRange(data_xfb[b], VJ_FRAME_BYTES);
        res->crc = vj_crc32(res->crc, data_xfb[b], VJ_FRAME_BYTES);
        frame_of[b] = res->frames++;
        busy[b] = 1;
        handed_at[b] = 0xFFFFFFFFu;
        push((s8)b);
        if (end == VJ_FRAME_PAUSE) {
            u32 n = vj_pause_frames(pause_ms);
            for (u32 k = 0; k < n; k++) {
                push(-1);
            }
            res->pause_frames += n;
        }
        if (end == VJ_FRAME_LAST) {
            break;
        }
    }
    // until the last frame has been shown
    while (q_head != q_tail) {
        VIDEO_WaitVSync();
    }
    streaming = 0;
    for (int i = 0; i < FREE_AFTER; i++) {
        VIDEO_WaitVSync();
    }
    VIDEO_SetPreRetraceCallback(NULL);
    res->ms = (u32)ticks_to_millisecs(gettime() - t0);
    res->clocks = s.clocks;

    // one for one: at every retrace the VI's register holds what was handed over `lag`
    // retraces before (a frame's buffer, or black), and the frames handed over are
    // 0, 1, 2 ... with none twice and none left out
    u32 n = log_n;
    res->lag = -1;
    for (int lag = 0; lag <= 3 && res->lag < 0; lag++) {
        int ok = (n > (u32)lag + res->frames);
        for (u32 r = 0; ok && r + lag < n; r++) {
            u32 want = (log_buf[r] >= 0) ? tfbl_data[(int)log_buf[r]] : tfbl_black;
            ok = (log_tfbl[r + lag] == want);
        }
        if (ok) {
            res->lag = lag;
        }
    }
    u32 next = 0;
    int in_order = 1;
    for (u32 r = 0; r < n; r++) {
        if (log_handed[r] >= 0) {
            in_order = in_order && ((u32)log_handed[r] == next);
            next++;
        }
    }
    res->one_for_one = (res->lag >= 0) && in_order && (next == res->frames) && (n < LOG_MAX);
}

int main(int argc, char **argv) {
    s32 dolphin = IOS_Open("/dev/dolphin", 0);
    bool in_dolphin = (dolphin >= 0);
    if (in_dolphin) {
        IOS_Close(dolphin);
    }
    VIDEO_Init();
    WPAD_Init();

    mode = *VIDEO_GetPreferredMode(NULL);
    mode.viWidth = mode.fbWidth;
    mode.viXOrigin = (VI_MAX_WIDTH_NTSC - mode.viWidth) / 2;
    stream_mode = TVNtsc480Prog;
    stream_mode.viWidth = stream_mode.fbWidth;
    stream_mode.viXOrigin = (VI_MAX_WIDTH_NTSC - stream_mode.viWidth) / 2;

    console_bytes = (u32)mode.fbWidth * mode.xfbHeight * 2;
    console_draw = memalign(32, console_bytes);
    console_show = memalign(32, console_bytes);
    black_xfb = memalign(32, VJ_FRAME_BYTES);
    for (int b = 0; b < NBUF; b++) {
        data_xfb[b] = memalign(32, VJ_FRAME_BYTES);
    }
    fs_bits = memalign(32, (VJ_FS_BITS + 64 + 7) / 8);
    fill(console_draw, console_bytes, 0x10, 0x80);
    fill(black_xfb, VJ_FRAME_BYTES, 0x10, 0x80);
    present();

    VIDEO_Configure(&mode);
    VIDEO_SetNextFramebuffer(console_show);
    VIDEO_SetBlack(false);
    VIDEO_Flush();
    VIDEO_WaitVSync();
    VIDEO_WaitVSync();

    CON_Init(console_draw, 20, 20, mode.fbWidth, mode.xfbHeight, mode.fbWidth * VI_DISPLAY_PIX_SZ);
    if (in_dolphin) {
        SYS_STDIO_Report(true);
    }
    printf("\n vijtag: program the FPGA's embedded flash over the video bus\n");
    printf(" jumpers: VData[1] (FPGA pin 14) -> TCK (pin 6), VData[2] (pin 16) -> TMS (pin 5),\n");
    printf("          VData[3] (pin 15) -> TDI (pin 7); the USB cable unplugged\n\n");
    present();

    fatInitDefault();
    int ready = load_fs(argc, argv);
    if (ready && in_dolphin) {
        vj_fs_synthetic(fs_bits);
        printf(" Dolphin: a made-up bitstream instead\n");
        ready = 0;
    }
    present();
    if (ready == 0) {
        printf(" bitstream: %u bits, CRC32 %08X, GW1NR-9 header\n", (unsigned)VJ_FS_BITS,
               (unsigned)vj_crc32(0, fs_bits, VJ_FS_BYTES));
        printf("\n Erase the flash and program it (the screen goes dark):\n");
        printf("   A: standard, TCK 1.35 MHz (the Programmer's timing), 12 s\n");
        printf("   1: fast, TCK 18 MHz, one flash word a line, 7 s\n");
        printf("   2: turbo, TCK 18 MHz, two words a line, 5 s\n");
        printf("   + / -: how much of the Programmer's pauses to keep (2 s in all):\n");
        printf("          100 %% > 25 %% > 10 %% > none. Now: 100 %%\n");
    }
    printf(" HOME: back to the loader\n");
    present();

    // how much of each pause is kept; + and - step through these
    static const u32 pause_steps[] = { 100, 25, 10, 0 };
    int pause_step = 0;
    // Dolphin runs these in turn
    static const struct {
        const vj_profile_t *profile;
        int pause_step;
    } dolphin_runs[] = { { &vj_standard, 0 }, { &vj_fast, 0 }, { &vj_turbo, 0 }, { &vj_turbo, 2 }, { &vj_turbo, 3 } };
    int dolphin_run = 0;
    for (;;) {
        const vj_profile_t *profile = NULL;
        if (in_dolphin) {
            if (ready == 0) {
                profile = dolphin_runs[dolphin_run].profile;
                pause_step = dolphin_runs[dolphin_run].pause_step;
            }
        } else {
            WPAD_ScanPads();
            u32 down = WPAD_ButtonsDown(0);
            if (down & WPAD_BUTTON_HOME) {
                break;
            }
            if (ready == 0) {
                if (down & WPAD_BUTTON_A) {
                    profile = &vj_standard;
                } else if (down & WPAD_BUTTON_1) {
                    profile = &vj_fast;
                } else if (down & WPAD_BUTTON_2) {
                    profile = &vj_turbo;
                } else if (down & (WPAD_BUTTON_PLUS | WPAD_BUTTON_MINUS)) {
                    // - keeps less, + keeps more
                    if ((down & WPAD_BUTTON_MINUS) && pause_step < 3) {
                        pause_step++;
                    } else if ((down & WPAD_BUTTON_PLUS) && pause_step > 0) {
                        pause_step--;
                    }
                    printf(" pauses kept: %u %%\n", (unsigned)pause_steps[pause_step]);
                    present();
                }
            }
        }
        if (profile) {
            result_t res;
            u32 pauses = pause_steps[pause_step];
            printf("\n programming (%s, pauses %u %%) ...\n", profile->name, (unsigned)pauses);
            present();
            run_stream(&res, profile, pauses);
            switch_mode(&mode, console_show);
            printf(" %s, pauses %u %%: done in %u.%03u s: %u frames, %u black for the waits, %u late\n",
                   profile->name, (unsigned)pauses, (unsigned)(res.ms / 1000), (unsigned)(res.ms % 1000),
                   (unsigned)res.frames, (unsigned)res.pause_frames, (unsigned)underruns);
            printf(" frames CRC32 %08X; the VI took them one for one: %s (lag %d)\n", (unsigned)res.crc,
                   res.one_for_one ? "yes" : "NO - run it again", res.lag);
            printf(" The FPGA has been told to boot from its flash. Power off before\n");
            printf(" removing the jumpers; anything else on screen drives the JTAG pins.\n");
            printf("\n A / 1 / 2: again (standard / fast / turbo)   + / -: pauses   HOME: loader\n");
            present();
            if (in_dolphin) {
                printf("VIJTAG %s pauses %u frames %u pause %u late %u clocks %llu crc %08X one_for_one %d lag %d ms %u\n",
                       profile->name, (unsigned)pauses, (unsigned)res.frames, (unsigned)res.pause_frames,
                       (unsigned)underruns, (unsigned long long)res.clocks, (unsigned)res.crc, res.one_for_one,
                       res.lag, (unsigned)res.ms);
                if (++dolphin_run == (int)(sizeof(dolphin_runs) / sizeof(dolphin_runs[0]))) {
                    printf("@@DONE@@\n");
                    SYS_ResetSystem(SYS_POWEROFF, 0, 0);
                }
            }
        }
        VIDEO_WaitVSync();
    }
    VIDEO_SetBlack(true);
    VIDEO_Flush();
    VIDEO_WaitVSync();
    return 0;
}
