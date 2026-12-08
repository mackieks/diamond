// -----------------------------------------------------------------------------
// xfbtest: the Wii side of the frame-buffer capture test
//
// It tells the Diamond capture build (src/probe/xfb_capture_top.sv) to get ready,
// with a custom Joybus command on the controller ports, and then shows a frame buffer
// of known bytes for two seconds. The FPGA records the raw VI bus; tools/xfb_decode.py
// compares what it recorded with what this app put in the frame buffer. The question:
// does the VI put frame-buffer bytes on the digital bus unchanged?
//
// what it does, each time A is pressed (and once at start):
//   1. the "get ready" packet on each of the four ports: 7E 44 4C 43 ("~DLC"), the
//      port number (0 .. 3) and a run counter, then 00 00. The FPGA listens on one
//      port; the others answer nothing (or a controller ignores it)
//   2. the pattern frame buffer for 120 fields, in 480p (TVNtsc480Prog) whatever cable
//      is connected: the Wii mini has composite only, so it starts in 480i, and the
//      digital bus carries 480p anyway. (Wii Remote 1 shows it in the console's own mode
//      instead.) The status text stays in the console's mode, so it can be read.
//      Row SIGNATURE_ROW and the row below it
//      are the signature the FPGA triggers on: 16 pixels of Y 0x20, 16 of 0xD0, then
//      0x20. The rows after them are pattern rows: byte b of pattern row k (counting
//      the frame buffer's bytes Y0 Cb Y1 Cr ...) is (b + 7 k) mod 256. In the first
//      CLEAN_ROWS of them a Y of 0x00 is written as 0x01 (on the bus, Y 0x00 marks
//      blanking); the rows after have every value. The rest of the frame is black
//   3. back to this text, with what the SI said for each port and the VI's registers as
//      they were while the pattern was shown
//
// the frame buffer is written by the CPU, not copied by the GPU, so no copy filter
// touches it; the VI's horizontal scaler is off because viWidth = fbWidth
//
// built with devkitPPC and libogc (Makefile); runs from the Homebrew Channel. Under Dolphin
// (/dev/dolphin opens) it runs the test once, prints to Dolphin's log instead (with the
// first rows of the pattern, for a check), and powers off
// -----------------------------------------------------------------------------

#include <gccore.h>
#include <ogc/lwp_watchdog.h>
#include <ogc/si.h>
#include <wiiuse/wpad.h>
#include <malloc.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// ---- the pattern
#define SIGNATURE_ROW   64      // the signature's first row
#define SIGNATURE_RUN   16      // pixels in each of its three runs
#define CLEAN_ROWS      4       // pattern rows with Y 0x00 replaced by 0x01
#define PATTERN_FIELDS  120     // how long the pattern is shown: two seconds at 60 Hz

#define BLACK_PAIR      0x10801080u     // two black pixels: Y0 Cb Y1 Cr

// ---- the packet
#define PACKET_BYTES    8
#define SI_TIMEOUT_US   100000

// the VI's horizontal scale register: bit 12 enables the scaler
#define VI_HSR          (*(volatile u16 *)0xCC00204A)
// the VI's display configuration (bit 2: progressive) and clock select (1: 54 MHz)
#define VI_DCR          (*(volatile u16 *)0xCC002002)
#define VI_CLK          (*(volatile u16 *)0xCC00206C)

static GXRModeObj mode;             // the console's own mode: the status text
static GXRModeObj pattern_mode;     // 480p: the pattern
static u32 *console_xfb;
static u32 *pattern_xfb;
static u32 xfb_bytes;

static volatile int si_done[SI_MAX_CHAN];
static volatile u32 si_error[SI_MAX_CHAN];

static void si_finished(s32 chan, u32 error) {
    si_error[chan] = error;
    si_done[chan] = 1;
}

// one byte of the frame buffer, as the pattern has it
static u8 pattern_byte(u32 row, u32 byte_index) {
    if (row < SIGNATURE_ROW) {
        return (byte_index % 2 == 0) ? 0x10 : 0x80;
    }
    if (row < SIGNATURE_ROW + 2) {
        u32 pixel = byte_index / 2;
        if (byte_index % 2 == 1) {
            return 0x80;
        }
        return (pixel / SIGNATURE_RUN == 1) ? 0xD0 : 0x20;
    }
    u32 k = row - (SIGNATURE_ROW + 2);
    u8 value = (u8)(byte_index + 7 * k);
    if (k < CLEAN_ROWS && byte_index % 2 == 0 && value == 0x00) {
        value = 0x01;
    }
    return value;
}

static void fill_pattern(void) {
    u32 row_bytes = mode.fbWidth * 2;
    u8 *p = (u8 *)pattern_xfb;
    for (u32 row = 0; row < mode.xfbHeight; row++) {
        for (u32 b = 0; b < row_bytes; b++) {
            p[row * row_bytes + b] = pattern_byte(row, b);
        }
    }
    DCFlushRange(pattern_xfb, xfb_bytes);
}

// the packet on one port; waits for the SI to finish. Returns its error bits, or
// 0xFFFFFFFF if the transfer wasn't taken or didn't finish
static u32 send_packet(s32 chan, u8 run) {
    static u8 out[32] ATTRIBUTE_ALIGN(32);
    static u8 in[32] ATTRIBUTE_ALIGN(32);
    memset(out, 0, sizeof(out));
    out[0] = 0x7E;
    out[1] = 'D';
    out[2] = 'L';
    out[3] = 'C';
    out[4] = (u8)chan;
    out[5] = run;
    si_done[chan] = 0;
    si_error[chan] = 0;
    // as libogc's users do it: polling off, let the SI finish what it's doing first
    SI_DisablePolling(0xF0000000);
    SI_Sync();
    while (SI_Busy()) {
    }
    if (!SI_Transfer(chan, out, PACKET_BYTES, in, 1, si_finished, 0)) {
        return 0xFFFFFFFFu;
    }
    u64 start = gettime();
    while (!si_done[chan]) {
        if (ticks_to_microsecs(gettime() - start) > SI_TIMEOUT_US) {
            return 0xFFFFFFFFu;
        }
    }
    return si_error[chan];
}

// Dolphin: the signature rows and a few pattern rows, as hex, into the log
static void report_rows(void) {
    u32 row_bytes = mode.fbWidth * 2;
    const u8 *p = (const u8 *)pattern_xfb;
    for (u32 row = SIGNATURE_ROW - 1; row < SIGNATURE_ROW + 2 + CLEAN_ROWS + 2; row++) {
        printf("ROW %u", (unsigned)row);
        for (u32 b = 0; b < row_bytes; b++) {
            printf("%s%02X", (b % 32 == 0) ? " " : "", p[row * row_bytes + b]);
        }
        printf("\n");
    }
}

// a change of video mode: black while the VI is reprogrammed, then the frame buffer
static void switch_mode(GXRModeObj *m, u32 *xfb) {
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

static void show(u32 *xfb) {
    VIDEO_SetNextFramebuffer(xfb);
    VIDEO_Flush();
    VIDEO_WaitVSync();
    VIDEO_WaitVSync();
}

static void run_test(u8 run, bool progressive) {
    u32 error[SI_MAX_CHAN];
    // the pattern's mode first (black meanwhile), so that the FPGA arms on a steady bus
    if (progressive) {
        VIDEO_ClearFrameBuffer(&mode, console_xfb, COLOR_BLACK);
        switch_mode(&pattern_mode, console_xfb);
    }
    // 1. the packets, then at once 2. the pattern
    for (s32 chan = 0; chan < SI_MAX_CHAN; chan++) {
        error[chan] = send_packet(chan, run);
    }
    show(pattern_xfb);
    for (int i = 0; i < PATTERN_FIELDS; i++) {
        VIDEO_WaitVSync();
    }
    u16 hsr = VI_HSR;
    u16 dcr = VI_DCR;
    u16 clk = VI_CLK;
    if (progressive) {
        VIDEO_ClearFrameBuffer(&mode, console_xfb, COLOR_BLACK);
        switch_mode(&mode, console_xfb);
    } else {
        show(console_xfb);
    }

    // 3. what happened
    printf("\n run %u: packet 7E 44 4C 43 <port> %02X 00 00 sent\n", run, run);
    for (s32 chan = 0; chan < SI_MAX_CHAN; chan++) {
        if (error[chan] == 0xFFFFFFFFu) {
            printf("   port %d: not sent (SI busy or no answer in time)\n", (int)chan + 1);
        } else {
            printf("   port %d: SI error bits %02X%s\n", (int)chan + 1, (unsigned)error[chan],
                   (error[chan] & SI_ERROR_NO_RESPONSE) ? " (no response: expected)" : "");
        }
    }
    printf("   pattern shown for %d fields in %s; VI HSR %04X (scaler %s), DCR %04X, clock %04X\n",
           PATTERN_FIELDS, progressive ? "480p" : "the console's mode", (unsigned)hsr,
           (hsr & 0x1000) ? "ON: bytes will be scaled" : "off", (unsigned)dcr, (unsigned)clk);
    printf("\n A: again in 480p   1: again in the console's mode   HOME: back to the loader\n");
}

int main(int argc, char **argv) {
    s32 dolphin = IOS_Open("/dev/dolphin", 0);
    bool in_dolphin = (dolphin >= 0);
    if (in_dolphin) {
        IOS_Close(dolphin);
    }
    VIDEO_Init();
    WPAD_Init();
    PAD_Init();        // the SI runs as libogc expects it to (polling), as in working apps

    // the console's own mode, with the frame buffer as wide as the picture: no scaling
    mode = *VIDEO_GetPreferredMode(NULL);
    mode.viWidth = mode.fbWidth;
    mode.viXOrigin = (VI_MAX_WIDTH_NTSC - mode.viWidth) / 2;
    VIDEO_Configure(&mode);
    // 480p for the pattern, as wide as its frame buffer too
    pattern_mode = TVNtsc480Prog;
    pattern_mode.viWidth = pattern_mode.fbWidth;
    pattern_mode.viXOrigin = (VI_MAX_WIDTH_NTSC - pattern_mode.viWidth) / 2;

    xfb_bytes = (u32)mode.fbWidth * mode.xfbHeight * 2;
    console_xfb = MEM_K0_TO_K1(memalign(32, xfb_bytes));
    pattern_xfb = memalign(32, xfb_bytes);
    VIDEO_ClearFrameBuffer(&mode, console_xfb, COLOR_BLACK);
    fill_pattern();
    CON_Init(console_xfb, 20, 20, mode.fbWidth, mode.xfbHeight, mode.fbWidth * VI_DISPLAY_PIX_SZ);
    if (in_dolphin) {
        SYS_STDIO_Report(true);      // printf to Dolphin's log (after CON_Init, which takes stdout)
    }

    VIDEO_SetNextFramebuffer(console_xfb);
    VIDEO_SetBlack(false);
    VIDEO_Flush();
    VIDEO_WaitVSync();
    if ((mode.viTVMode & 3) != VI_INTERLACE) {
        VIDEO_WaitVSync();
    }

    printf("\n xfbtest: frame-buffer capture test for the Diamond-LCD capture build\n");
    printf(" mode: viTVMode %u, fb %ux%u, vi %ux%u at %u,%u, %s\n", (unsigned)mode.viTVMode,
           (unsigned)mode.fbWidth, (unsigned)mode.xfbHeight, (unsigned)mode.viWidth,
           (unsigned)mode.viHeight, (unsigned)mode.viXOrigin, (unsigned)mode.viYOrigin,
           (mode.viTVMode & 3) == VI_PROGRESSIVE ? "progressive" : "interlaced");
    printf(" Program xfb_capture.fs first (LED_75 lights when the packet arrives,\n");
    printf(" LED_76 when the capture is done). Starting in two seconds.\n");
    for (int i = 0; i < 120; i++) {
        VIDEO_WaitVSync();
    }

    u8 run = 1;
    run_test(run, true);
    if (in_dolphin) {
        report_rows();
        printf("@@DONE@@\n");
        SYS_ResetSystem(SYS_POWEROFF, 0, 0);
    }
    while (1) {
        WPAD_ScanPads();
        u32 down = WPAD_ButtonsDown(0);
        if (down & WPAD_BUTTON_HOME) {
            break;
        }
        if (down & WPAD_BUTTON_A) {
            run++;
            run_test(run, true);
        }
        if (down & WPAD_BUTTON_1) {
            run++;
            run_test(run, false);
        }
        VIDEO_WaitVSync();
    }
    VIDEO_SetBlack(true);
    VIDEO_Flush();
    VIDEO_WaitVSync();
    return 0;
}
