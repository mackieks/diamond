# Gateware

High-level overview: GCVideo Lite decoder takes Wii VI (BT.656-like format, 54MHz bus clock, YCbCr422), classifies the video mode, and stores it in a 32-line ring buffer. 

The line buffer crosses into the LCD pixel clock domain, where a scaler block performs color adjustment and interpolation based on the user's preferences, then converts to RGB. The OSD is composited onto the RGB stream by a series of small state machines before it's sent to the parallel RGB LCD.

<img src="../images/rtl_block_diagram.png" /> 

Code style, for anyone changing the HDL: [CODESTYLE.md](CODESTYLE.md).

## Build

1. Open `diamond_lcd.gprj` in Gowin EDA (made with V1.9.12.04).
2. If you like, change the defaults in `src/osd/settings_pkg.sv` (below).
3. Click Run All. The bitstream is `impl/pnr/diamond_lcd.fs`.
4. Open Gowin Programmer, run `embFlash Erase, Program` with the generated bitstream.

TODO: more detailed flashing guidelines

## Architecture Details

### Genlock, Latency & LCD Quirks
Diamond's entire video pipeline is built for *ultra-low latency*. There's no frame rate conversion, field storage, or framebuffer. One Wii field always produces one LCD frame, and there's no way for the two to fall out of sync. 

The LCDs Diamond targets have 480 lines and are built for NTSC-style modelines: `525 vTotal`, `59.94Hz`, `31.78µs per line`.

PAL Wii output (576i/p) runs at a *very* slightly different line rate: `625 vTotal`, `50Hz`, `32µs per line`. 

Because the LCD can only display `480 lines`, one would expect the delta (`625 - 480`, so `145 lines`, or `4.64ms`) to go into `vBlank`.

However, this naïve approach fails, because some LCDs produce artifacts when vBlank is too high. In my testing, the 3.5" 640x480 LCD shows horizontal banding every 8px near the bottom if vBlank exceeds `3.5ms`:

<img src="../images/banding.webp" width=300 /> 

Tweaking the LCD's VGL (only possible on LCDs which require SPI init) to -13V makes the lines less visible, but this is just a band-aid and doesn't really solve the problem.

The real fix is spreading the extra time out over every active line in the image (i.e. in `hBlank`). But making PAL active lines longer increases the linerate mismatch. For example, with PAL 576i in crop mode, each output line is `35.5us`, vs the `32µs` input rate, a 10% mismatch. (Crop on `vActive=576` throws away `96` active video lines, nearly doubling the `vBlank` we have to compensate for. Stretch/Squash isn't as bad, since all 576 input lines are actually read to produce 480 output lines, meaning we only have to spread out the original PAL `vBlank`.)

This formula represents the relationship, where `B` equals lines of latency between input and output.

`vBlank = (vTotal − output lines − B) × input line time`

The linebuffer must hold `B + 7` lines. The extra 7 lines are:
- 4 lines of buffer before starting scanout, regardless of video mode
- Plus the one line currently being written
- Plus the next line for vertical blending
- Plus one for rounding up each frame to a whole number of lines (the 7" LCD demands this)

Despite understanding this relationship well, the FPGA simply does not have enough resources to achieve `vBlank < 3.5ms` in every case. Every free BSRAM slot beyond what the OSD needs is used for line storage, and 576p Crop still produces `3.81ms` of vBlank (`625 - 480 - 26) x 35.5µs`). -13V VGL is the only thing preventing the lines from being visible in this worst-case scenario. 

### GameCube Controller Sniffing

GCVideo has long struggled with its GC controller sniffing approach. For one, it only sniffs ongoing Wii<->GCC transactions, and can't poll the controller itself. So in Wii games and homebrew that don't poll the controller-- including the Wii Menu, if you didn't have the controller plugged in when booting-- you simply cannot access the OSD, which is a complete UX disaster. 

Diamond works differently: 
- A libjoybus-derived decoder watches the SI line, always
- If the Wii hasn't sent anything for 100ms and the SI line has been idle for 200µs, it polls the GC controller itself, sending identify, origin, and poll commands every 16.7ms at 250kHz.
- If any new transaction starts, the FPGA stops polling immediately.

This is called "Sniff + Poll" in the OSD, and it's on by default. In my experience it works flawlessly and it enables GCC OSD control system-wide on the Wii. Note that the Wii must be on, so the SI 3.3V pullup resistors (RA1) are powered.

The GCVideo-style sniff-only behavior is still available in the OSD, if you're a masochist.

TODO: On the next board rev, I want to split SI input and output onto separate FPGA pins, so the FPGA can hide controller input from the Wii while the OSD is open. This will even more drastically improve the UX.

### OSD Renderer

The monochrome OSD is generated programmatically from mockup PNGs I made, and stored as glyph and layout ROMs inside two BSRAMs. It's rendered on the fly, one line ahead of scanout, by a series of very small drawing state machines. The live video timing and latency readouts are calculated during the lines after the OSD.

I decided against a GCVideo-style softcore CPU for a few reasons:

- Separate firmware: right now, clicking `Run All` in the Gowin IDE builds *everything* which is super nice, and a key project goal from the start.
- Memory: a softcore needs RAM, and the line buffer budget is already maxed out. Stealing BSRAM from the line buffer worsens the 576p Crop situation, which is a showstopper.
- Timing: already very tight on the LCD clock side, only about 5MHz of headroom. Discrete machines are more flexible than a CPU during PnR
- Rendering: the softcore can't write pixels on-screen, so it still needs the entire renderer block. Feeding the renderer from more basic machinery is cleaner.

If the OSD was far more complex, or if the project had real-time needs like OTA updates or something, a softcore or external MCU might make more sense.

## Changing default settings

The `DEFAULT_*` constants in `src/osd/settings_pkg.sv` control the default settings (scaling, picture, panel type, etc.) If you want to change the defaults, edit `settings_pkg.sv`, then click the "Run All" button again, and flash the updated bitstream.

If you've changed any settings in the OSD, the FPGA will prioritize your choices over the defaults. To reset the default settings, reflash the FPGA's embedded flash with the bitstream, or use the "Reset to Defaults" option in the OSD itself.

## Layout

```
diamond_lcd.gprj                       the Gowin project
impl/diamond_lcd_process_config.json   its process options (SystemVerilog 2017, the include paths,
                                       SSPI and MSPI pins as I/O)
constraints/board.cst                  board pins: Wii inputs, LCD, LCD SPI, LEDs, KEY, backlight,
                                       GC controller
constraints/lcd.sdc                    the three clocks
src/frontend/vi_input_capture.sv       pad capture (IODELAY + IDDR)
src/frontend/gc_decoder.sv             GCVideo bµs decoder (a rewrite of the VHDL)
src/frontend/in_timing.sv              per-field raster measurement and classification
src/frontend/in_timing_pkg.sv          in_timing's "no line yet" value
src/linestore/line_store.sv            32-slot 4:2:2 line ring, two banks, LCD-clock read ports
src/linestore/line_store_pkg.sv        the line store's size and format
src/output/panel_pkg.sv                the two panels' rasters, and the PLL ratio for each
src/output/scaler_pkg.sv               the scaling path's number formats and sharp weights
src/output/out_ctrl_pkg.sv             the records out_ctrl's modules pass to each other
src/output/out_ctrl.sv                 output control: the wiring between the next five
src/output/report_crossing.sv          in_timing's values from VClock to the panel clock
src/output/window_policy.sv            per field: which lines and pixels are shown (geometry policy)
src/output/frame_timing.sv             per field: line length, scaler steps, when the frame starts
src/output/lcd_raster.sv               line and frame counters, syncs, frame lock
src/output/line_mapper.sv              per output line: source lines, weight, line-store slots
src/output/scaler.sv                   2-tap H / V scaler, 4:2:2 -> RGB (GCVideo BT.601), colour temperature
src/output/scaler_latency.vh           the scaler's latency, which out_ctrl's LEAD follows
src/output/udiv.sv                     sequential divider
src/output/frame_start.sv              a pulse as each output frame begins
src/output/lcd_spi_init.sv             NV3052C init over SPI (the sequence is in the OSD's layout RAM)
src/output/backlight_pwm.sv            backlight PWM for the AP3019A
src/video/colour_pkg.sv                the units of the picture adjustments' gains
src/video/colour_ctl.sv                Picture Adjustment levels -> gains
src/video/colour_adj.sv                gamma, contrast, saturation on the scaler's YCbCr
src/osd/                               OSD: renderer (osd_render = osd_memory + osd_compositor + osd_draw;
                                       osd_draw's machines: osd_text, osd_bar, osd_logo, osd_fill),
                                       menu (osd_menu, with the settings in osd_settings), Statµs text
                                       (osd_statµs = status_values + status_format + status_number),
                                       self-test, settings flash (settings_flash and the flash's
                                       read / erase / program waveforms); settings_pkg has the
                                       settings: the panel types, every default, the stored record
src/osd/gen/                           the OSD's content as generated files: glyphs, page layouts, the
                                       panel's init sequence. Not edited by hand (see below)
src/ctrl/                              GameCube controller: joybµs sniffer / poller, button events
src/common/                            clock-domain synchronizers (level, level with clear, toggle, event
                                       code), and math_pkg: a multiply by a constant without a DSP block
src/top/lcd_top.sv                     board top: the instances and the wires between them
src/top/lcd_clock.sv                   rPLL VClock -> 31.5 / 36 MHz, or the oscillator (DCS)
src/top/vclk_watchdog.sv               is VClock running: heartbeat, alive, gone for 10 s
src/top/key_button.sv                  KEY: debounce, short press, 2 s hold
src/top/settings_boot.sv               settings read from flash at power-up, save requests
src/top/panel_select.sv                which panel (stored type, KEY, the OSD) and the switch handshake
src/top/pll_reset_ctrl.sv              PLL reset on a switch or when VClock returns; panel init start
src/top/clock_source.sv                PLL or oscillator; LCD-side reset and output enable
src/top/lcd_pins.sv                    output gate and the pin ODDRs
```

## The `testing` branch

Testbenches, simulation, and OSD generation all live on a separate branch. Will be published eventually.

## Provenance and licenses

The gateware is under MIT ([LICENSE](LICENSE)), with one additional notice:

- GCVideo Lite HDL, (C) Ingo Korb, BSD 2-clause: `gc_decoder.sv` is a
  rewrite of GCVideo's VHDL decoder; the color math in `scaler.sv` (stages 4 and 5) comes from it as well.
