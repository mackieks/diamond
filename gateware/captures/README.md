# Captures

GAO timing-record exports from real hardware (the `probe_rec` build; `tools/rec_decode.py` reads them). One line
per file: game / app, region, video mode setting, what happened and when
(seconds after pressing Start in GAO).

| file | source | what |
|---|---|---|
| `2026-11-13_untriggered_240p.csv` | first capture; source not noted (NTSC 240p, 640 wide) | GAO never triggered (no KEY marker), stopped by hand: the last 2048 fields before the stop, 34.2 s of steady 240p. 263 lines x 3432 VClocks, 59.83 Hz, active 640 px at 161 from line 19, zero variation. Field bit alternates every field although progressive. OSC measured 26.23 MHz. |
| `2026-11-13_240pts_gauntlet_ntsc_pal.csv` | 240p Test Suite, video mode changed every ~3 s from Start until GAO finished | 37.1 s, 2048 records, none lost, no timeouts. Cycle 240p -> 480i -> 288p -> 576i -> 480p -> 576p, ~3 times. |
| `2026-11-13_240pts_15khz_flightrec.csv` | 240p Test Suite, dry run of the flight-recorder flow | Armed in 240p, trigger on the first switch (240p -> 480i) at 33.1 s after programming; then ~70 s cycling the 15 kHz modes (240p, 480i, 288p, 576i), freeze on the 4095-record limit. 6074 records rebuilt from 99 stored entries + END, seq continuous, no timeouts. |
| `2026-11-13_gameload_flightrec.csv` | Eternal Darkness load (phase shift), then Rogue Leader (450 lines, widescreen hack on); flight recorder; GAO export `rec_capture2_core0.csv` | 77 s: 480i menu, blank 4 s, 480p game load with the **VSync phase shift** at 19.36 s (522-line frame, 11 half frames of 263 lines at 119.65 Hz, a 266-line frame, then 525 again; all while blank), 480p video; back to 480i at 42.2 s; blank 4 s; 480i with 225 active lines and the active width switching 720 <-> 640. 4635 records from 43 entries, seq continuous, no timeouts. |
| `2026-11-13_rogueleader_cinematics_flightrec.csv` | Rogue Leader (widescreen hack on), three in-game cutscenes; GAO export `rec_capture3_core0.csv` | 81 s, 480i throughout. Gameplay 720x450 (225/field from line 27); cutscenes 720x304 (152/field from line 63) at 49.5-52.5 s, 60.4-63.4 s, 72.5-76.1 s; width 640 <-> 720 flips outside cutscenes. 4839 records from 40 entries, seq continuous. |
| `2026-11-14_240pts_flagtiming_flightrec.csv` | 240p Test Suite, 240p <-> 480i switching; recorder with the in-field flag extension; GAO export `rec_capture4_core0.csv` | 78.4 s, 4691 records, 16 progressive-flag transitions (8 each way). The I / N flag bits **never change inside a field** (chg_line 1023 on every field except the start-up fragment): the last 240p-timed field before 480i (e.g. record 595) gives no warning before its ending VSync. The field bit changes inside every field (its value at the VSync byte is not the field's). |

`jtag/`: logic-analyser captures (DSView .dsl, 50 MHz) of the Gowin
Programmer and the U2X cable at 1.33 MHz programming the GW1NR-9 with
`probe_xfb/impl/pnr/xfb_capture.fs`: `SRAM_erase`,
`SRAM_program`, `embFlash_erase`, `embFlash_erase_program`. Probes 0 TCK, 1
TDI, 2 TDO, 3 TMS. Decode with `tools/jtag_decode.py`.
