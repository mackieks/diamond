<!-- TODO: logo. Light and dark versions go in images/ -->
<picture> <source media="(prefers-color-scheme: dark)" srcset="images/logo_white.png"> <img src="images/logo_black.png" width="500"> </picture>

Diamond is a low-cost, fully-featured, open source FPGA LCD driver for Nintendo Wii portables. It accepts Wii digital video ("VI") and outputs a scaled 640x480 or 800x480 RGB24 stream for commodity parallel RGB LCDs. 

<img src="images/board.jpg" />

It produces shockingly sharp pixels. The OSD exposes granular picture controls like saturation, gamma, and color temperature, letting you compensate for panel characteristics and dial in the exact look you want. 

<img src="images/melee.jpg" width="80%"/> 

It's got snazzy QoL features like a built-in self-test for checking your wiring, and you can access the OSD to configure the settings without a Wii hooked up at all.

<img src="images/home.jpg" width="80%"/> 

Diamond uses a very cheap QFN FPGA, making custom boards easy to spin up. The gateware is written entirely in clean, modular SystemVerilog with no major vendor IP blocks, so it's quick and painless to add or remove features or port it to other consoles or silicon. 

## Features
- Low-cost Gowin GW1NR-LV9QN88P FPGA (same as Tang Nano 9K)
- Wii VI input, RGB24 LCD output
- Supports 640x480 and 800x480 RGB24 LCDs of all sizes, with SPI init support
- Flawless handling of every NTSC and PAL Wii video mode with bob deinterlacing and sharp scaling
- Exceedingly low latency (250us worst-case NTSC, 1.8ms worst-case PAL)
- Smart GameCube controller polling that works in all Wii software
- In-game LCD brightness control HUD and OSD, via GC button combo
- Advanced OSD (on-screen display) with:
    - Status screen + wiring health check that works without a Wii
    - Scaling options for NTSC and PAL (crop, stretch/squash, letterbox)
    - Picture adjustment (saturation, contrast, gamma, color temp)
    - Scanlines (configurable for each video mode)
    - Runtime switching between LCD types
    - 180° rotation option for 3.5" 640x480 SPI panel 
    - Live latency and video timings readout
    - Persistent settings
- **(WIP)** Flashable directly from the Wii's video bus without a JTAG probe
- **(WIP)** Selective passthrough so the Wii doesn't receive input while the OSD is open

## Supported LCDs
- Various 40-pin 800x480 LCDs
  - 2.4" 800x480 LCD, HX8283-A ([datasheet](https://cdn.shopify.com/s/files/1/0908/4541/3685/files/KD024WVFPD102.pdf?v=1775621999))
  - 4.3" 800x480 LCD, ST7262E43 ([datasheet](https://cdn.shopify.com/s/files/1/0908/4541/3685/files/Final-Specification_TL043WVH03-B1571A_REV4.0.pdf?v=1775624263))
  - 5.0" 800x480 LCD, ST7265 ([datasheet](https://cdn.shopify.com/s/files/1/0908/4541/3685/files/Final-Specification_TL050WVH12-B1714A_VER5.0.pdf?v=1775624263))
  - 7.0" 800x480 LCD, ST7277 ([datasheet](https://www.buydisplay.com/download/manual/ER-TFT070IPS-4_Datasheet.pdf))
- 3.5" 54-pin 640x480 LCD, NV3052C ([datasheet](https://cdn.shopify.com/s/files/1/0908/4541/3685/files/TC035CVS-V54.pdf?v=1775799405))
- 4.0" 54-pin 640x480 LCD, NV3052C ([datasheet](https://cdn.shopify.com/s/files/1/0908/4541/3685/files/ET040VG02-T_SPEC-1.pdf))
- 5.7" 40-pin 640x480 LCD, JD9168 ([datasheet](https://cdn.shopify.com/s/files/1/0908/4541/3685/files/3400788226Specification_TL057VGH02-B1751C_REV1.0.pdf?v=1775622925))

Other 3.3V 800x480 and 640x480 dotclock parallel RGB24 LCDs will probably work with Diamond out of the box. Diamond strives to generate highly compliant output modelines (i.e. short vBlank, integer number of lines per frame, etc.) Check your LCD's pinout against the datasheets linked above.

The 5.0" 640x480 LCD (ZJ050-NA08C) requires additional voltage rails, which Diamond does not generate or provide out of the box. Better to stick with modern panels that run on 3.3V.  

## What Diamond does NOT do
- Fancy deinterlacing (weave, motion-adaptive, or edge-adaptive)
    - This requires storing an entire field, and the FPGA is at 98% utilization with no room for a PSRAM PHY 
- HDMI output
    - The FPGA is already at 98% utilization, with no room for TMDS or audio logic

I decided against making Diamond a worse LCD driver just to cram these things in.

**A second hardware revision using a GW2AR-LV18 FPGA will support both of these features VERY soon.**

## Hardware

See [the hardware folder](hardware) for the KiCAD project. Currently, only the initial bringup board (4 layers, VIPPO) is released. The schematic is plenty for power users to begin integrating Diamond into their own designs.

The bringup board connects to the Wii via a simple custom flex and can be flashed with a 3.3V JTAG probe of your choice (Gowin U2X, RV Debugger Plus, Jeff Probe, RasPi Pico, etc.) An upcoming board spin will enable JTAG flashing directly from the Wii's video bus.

<img src="images/flex.jpg" width="49%"/> <img src="images/setup.jpg" width="49%"/>

TO-DO: Design compact new hardware, either a Fujiflex-style FPC or a rigid module with FFC connectors.

## Gateware

See [the gateware folder](gateware) for the Gowin project.

### System Block Diagram

<img src="images/rtl_block_diagram.png" /> 

## Usage
TODO

## Special Thanks
- [loopj](https://github.com/loopj) for [libjoybus](https://github.com/loopj/libjoybus)
- [Ingo Korb](https://github.com/ikorb) for [GCVideo](https://github.com/ikorb/gcvideo)

## License

Diamond hardware is licensed under Solderpad Hardware License v2.1.

Diamond gateware is provided under The MIT License. `gateware/src/frontend/gc_decoder.sv` is derived from GCVideo Lite by Ingo Korb (BSD 2-Clause).
