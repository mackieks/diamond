# Diamond gateware: the `testing` branch

Wii digital video (the GameCube / Wii digital AV bus, GCVideo-style decoding)
to a parallel RGB LCD: a 640x480 NV3052C panel with SPI init, or an 800x480
panel. Line-buffered, with no framebuffer: the panel is frame-locked to the
Wii, and every SD mode (240p, 288p, 480i, 576i, 480p, 576p) is scaled to the
full panel by a vertical / horizontal line scaler. The FPGA is a Gowin
GW1NR-LV9QN88PC6/I5.

This is the `testing` branch: the design with everything used to develop and
check it. What gets built and flashed is the `main` branch (see "Branches").

Code style, for anyone changing the HDL: [CODESTYLE.md](CODESTYLE.md). The
design is SystemVerilog, a small subset: `logic`, `always_ff` /
`always_comb`, `typedef enum`, `typedef struct packed`.

Bitstreams: the LCD design (`scripts/build_lcd.sh`), the timing-record
capture (`scripts/build_rec_capture.sh`), the frame-buffer capture
(`scripts/build_xfb_capture.sh`) and the JTAGSEL_N tests
(`scripts/build_jtagsel_test.sh`). The scripts look for Gowin's `gw_sh` in its
default install folder; `GW_SH` names another.

## Branches

| branch | what it is |
|---|---|
| `main` | one Gowin project (`diamond_lcd.gprj`), one build. No simulations, benches, proofs, tools, fonts, secondary builds or probe hooks. Its `src/osd/gen` is this branch's, copied |
| `testing` | this one: the same design with its simulation parameter (`SIM`), the diagnostic builds (testpat, osddemo, crop, the GAO probes) and their hooks in `lcd_top`, `sim/`, `tools/`, the fonts and mockups in `ui/`, and the captures |

`main`'s source is this branch's main build (`scripts/build_lcd.sh main`) with
those hooks taken out and its constants folded in, and nothing else. The
files that differ: `lcd_top`, `lcd_clock`, `lcd_pins`, `settings_flash`,
`lcd_spi_init` (the `SIM` parameter and its models, `MS_DIV`), `osd_menu`,
`osd_render`, `osd_memory` (the demo's ports), `osd_settings` and
`settings_pkg` (the scaling word a build variant can change), the
simulation-only checks in `line_store`, `osd_compositor` and
`backlight_pwm`, and `frame_start` there for `raster_position` here.

How a change gets to `main`:

1. make it here and check it here (the benches, `sim/equiv.sh`)
2. carry it over to `main` by hand: the same edit, in a file that differs
   between the branches the edit as it reads there; copy `src/osd/gen` if
   the generator's output changed
3. `scripts/compare_main.sh <main checkout>/gateware` builds both and
   compares the bitstreams. They have to be the same, bit for bit; then
   commit on `main`

## Layout

```
src/frontend/vi_input_capture.sv   pad capture (IODELAY + IDDR)
src/frontend/gc_decoder.sv         GCVideo bus decoder (a rewrite of the VHDL)
src/frontend/in_timing.sv          per-field raster measurement and classification
src/frontend/in_timing_pkg.sv      what in_timing's "no line yet" value is
src/linestore/line_store.sv        32-slot 4:2:2 line ring, two banks, LCD-clock read ports
src/linestore/line_store_pkg.sv    the line store's size and the word it holds
src/output/panel_pkg.sv            the two panels' rasters, and the PLL ratio for each
src/output/scaler_pkg.sv           the scaling path's number formats, and the sharp weight
src/output/out_ctrl_pkg.sv         the records out_ctrl's modules pass to each other
src/output/out_ctrl.sv             output control: the wiring between the next five
src/output/report_crossing.sv      in_timing's values from VClock to the panel clock
src/output/window_policy.sv        per field: which lines and pixels are shown (geometry policy)
src/output/frame_timing.sv         per field: line length, scaler steps, when the frame starts
src/output/lcd_raster.sv           line and frame counters, syncs, frame lock
src/output/line_mapper.sv          per output line: source lines, weight, line-store slots
src/output/scaler.sv               2-tap H / V scaler, 4:2:2 -> RGB (GCVideo BT.601), colour temperature
src/output/scaler_latency.vh       the scaler's latency, which out_ctrl's LEAD follows
src/output/udiv.sv                 sequential divider
src/output/raster_position.sv      x / y of the pixel in the active area
src/output/test_pattern.sv         bring-up picture in place of the video (testpat builds)
src/output/lcd_spi_init.sv         NV3052C init over SPI (the sequence is in the OSD's layout RAM)
src/output/backlight_pwm.sv        backlight PWM for the AP3019A
src/video/colour_pkg.sv            the units of the picture adjustments' gains
src/video/colour_ctl.sv            Picture Adjustment levels -> gains
src/video/colour_adj.sv            gamma, contrast, saturation on the scaler's YCbCr
src/osd/                          OSD: renderer (osd_render = osd_memory + osd_compositor + osd_draw;
                                  osd_draw's machines: osd_text, osd_bar, osd_logo, osd_fill),
                                  menu (osd_menu, with the settings in osd_settings and the
                                  osddemo build's script player in osd_demo), Status text
                                  (osd_status = status_values + status_format + status_number),
                                  self-test, settings flash (settings_flash and the flash's
                                  read / erase / program waveforms); settings_pkg has the
                                  settings: the panel types, every default, the stored record
src/ctrl/                         GameCube controller: joybus sniffer / poller, button events
src/common/                       clock-domain synchronizers (level, level with clear, toggle, event
                                  code), and math_pkg: a multiply by a constant without a DSP block
src/top/lcd_top.sv                 board top: the instances and the wires between them
src/top/lcd_clock.sv               rPLL VClock -> 31.5 / 36 MHz, or the oscillator (DCS)
src/top/vclk_watchdog.sv           is VClock running: heartbeat, alive, gone for 10 s
src/top/key_button.sv              KEY: debounce, short press, 2 s hold
src/top/settings_boot.sv           settings read from flash at power-up, save requests
src/top/panel_select.sv            which panel (stored type, KEY, the OSD) and the switch handshake
src/top/pll_reset_ctrl.sv          PLL reset on a switch or when VClock returns; panel init start
src/top/clock_source.sv            PLL or oscillator; LCD-side reset and output enable
src/top/lcd_pins.sv                output gate and the pin ODDRs
src/probe/                        timing-record capture build (rec_capture_top, vi_field_stats, rec_blackbox flight
                                  recorder; rec_pkg has their records); frame-buffer capture build
                                  (xfb_capture_top, joybus_sniff); the JTAGSEL_N tests
tools/osd_gen.py                  OSD content -> src/osd/gen/ (tracked; main has only these files)
ui/                               the fonts (ui/assets) and mockups (ui/mockups), this branch only
scripts/compare_main.sh           builds this branch's main build and main's project, compares the bitstreams
tools/lcd_init_rom.vh             the NV3052C's init sequence, which osd_gen.py packs into the layout RAM
tools/rec_decode.py               capture records -> table / JSON
tools/xfb_decode.py               frame-buffer capture (GAO CSVs) -> the bus against the frame buffer
tools/jtag_decode.py              a logic-analyser capture of JTAG -> TAP operations
tools/vijtag_check.py             the Wii app vijtag's JTAG stream against a capture of the Programmer's
tools/number_tables.py            recomputes the RTL's number tables from their formulas, and compares
captures/                         hardware captures (GAO CSV exports, logic-analyser captures)
constraints/board.cst             board pins: Wii inputs, LCD, LCD SPI, LEDs, KEY, backlight, controller
sim/                              simulation (see sim/README.md)
sim/ref/gcvideo/                  original GCVideo VHDL, reference for the equivalence test only
../software/                      the Wii apps the tests use: xfbtest (frame-buffer capture) and vijtag
                                  (programs the FPGA's flash over the video bus)
```

## Changing a default

Every setting's default (what a fresh flash gives, and what Reset to Defaults
sets) is one `DEFAULT_*` constant in `src/osd/settings_pkg.sv`, in the menu's
order: the scaling choices, the picture levels, the panel type and the other
options. Change it there and rebuild. Nothing else holds a copy, and the OSD
bench's reference reads the same constants.

## Provenance and licences

The gateware is under the MIT License ([LICENSE](LICENSE)), with one notice
to keep:

- GCVideo Lite HDL, (C) Ingo Korb, BSD 2-clause: the VHDL reference in
  `sim/ref/gcvideo/`, the Verilog rewrite `gc_decoder.sv` (notice kept) and
  the colour maths in `scaler.sv` (stages 4 and 5).
