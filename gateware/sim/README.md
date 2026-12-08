# Simulation

Icarus Verilog (OSS CAD Suite) and, for the VHDL reference only, GHDL. The design is
SystemVerilog (`iverilog -g2012`). Icarus prints a harmless "sorry: constant selects in
always_* processes are not fully supported" line for each bit or field read in an
`always_comb`; the run scripts filter it.
Each script looks for the tools under `~/eda` (`EDA_BIN`, the OSS CAD Suite's `bin`;
`GHDL`) and for Gowin's primitive models in its default install folder (`GOWIN_PRIM`);
override with those variables and `PYTHON`.

The design's packages have to be compiled ahead of the modules, in one order:
`sim/pkgs.sh` has the list, and every script reads it. A script removes its
bench's old binary before it compiles and stops if there is none afterwards,
so a bench that no longer compiles can't report an old run.

## The benches

Each bench is `tb/tb_<name>.sv`; its header says what it checks, what it prints and its
options. `tb/vi_script_gen.sv` plays a raster script onto the VI bus for three of them.

| script | bench | what it covers | takes |
|---|---|---|---|
| `run_units.sh` | `tb_gc`, `tb_flash`, `tb_line_store`, `tb_colour_adj` | the controller, the settings in flash, odd line ends in the line store, the colour controls | seconds each |
| `run_decoder_equiv.sh` | `tb_decoder_equiv` | `gc_decoder` against the VHDL it was rewritten from, every clock | minutes |
| `run_rec_blackbox.sh`, `run_rec_capture.sh` | `tb_rec_blackbox`, `tb_rec_capture` | the capture build's flight recorder, and the build from pins to GAO | under a minute |
| `run_osd.sh` | `tb_osd` | the menu, the Status page and the renderer: frames against the reference renderer | minutes |
| `run_m2.sh` | `tb_m2` | captured fields through the decoder, `in_timing` and the line store | minutes per scenario |
| `run_m3.sh` | `tb_m3` | the whole video path on captured fields: frame timing, line mapping, pixels | minutes per scenario, 32 of them |
| `run_top.sh`, `run_novclk.sh` | `tb_top` | the whole design at its pins: panel init, frames, KEY, the clock source | about an hour each |

The times are rough, for one bench alone on the development machine.

## Decoder equivalence

```bash
sim/run_decoder_equiv.sh            # all cases
sim/run_decoder_equiv.sh 240p       # one case
```

`tb/tb_decoder_equiv.sv` drives the same VI bus into `src/frontend/gc_decoder.sv`
and into the original GCVideo VHDL (`ref/gcvideo/`, converted with
`ghdl --synth`, line doubler disabled) and compares every output on every
VClock cycle.

| case | what |
|---|---|
| `480p` | synthetic 720x480p frame (colour bars / ramps), 30 kHz bus |
| `240p` | synthetic 15 kHz frame (Y Y C C bus) |
| `capture` | 480p frame from a DSView capture of a real Wii (`CAPTURE=`, default `../normal.dsl`) |
| `random` | 400k cycles of random bytes (25 % 0x00), CSel intervals 1-5 cycles and stuck periods |

Result: all pass, 0 mismatches.

## Equivalence after a clean-up

```
git worktree add --detach ../gold HEAD && (cd ../gold && py -3 tools/osd_gen.py)
sim/equiv.sh ../gold/src                # every module the script knows
sim/equiv.sh ../gold/src out_ctrl       # one
VARIANT=testpat sim/equiv.sh ../gold/src lcd_top    # the top in another build variant
```

`sim/equiv.sh` proves with yosys that a module's registers and outputs behave
exactly as in another copy of the sources. It's for edits that keep a
module's registers and ports (expressions, widths, constants, restructured
always blocks). For a pass that renames signals, `RENAMES=<file>` names a
list of `module old new` lines, and those signals are renamed in the gold
copy first. A line `module join new old:width old:width ...` is for
registers that became the fields of one packed struct: in the gold copy
`new` is the old registers side by side, the first at the top bits. The
gold copy may be from before the move to SystemVerilog (`.v` files). A line
`module drop old[bit]` names an old register bit that the new version
leaves out on purpose. `GOLD_PRE` / `GATE_PRE` are yosys commands for one
side (a `chparam`), to compare a parameterised module at a size the proof
can handle: the probe's flight recorder is proven with a 16-entry ring.
Removed or added registers need the benches. It doesn't cover
`line_store` or the modules built on clock and I/O primitives.

Two things go with the proof:

- `lcd_top` is compared with the large modules as boxes: `equiv_boxes.py`
  writes a stand-in for each (its header around one cell that takes every
  input and every parameter's value, and gives every output), so what's
  proven is the top's own registers, every bit it feeds each module, and
  every parameter it gives one (the build variant's scaling word, for one).
  The test pattern and the position counter only exist in the testpat
  variant (`VARIANT=`).
- The SAT model steps every flip-flop together, so `equiv_clocks.py`
  compares each register's clock in the two netlists by its source (a
  module input, or an output of a primitive or box).
- The proof is about steps from any state, not about the first state, so
  `equiv_init.py` compares every register bit's start value.

For a module that was split into submodules, `equiv_split_names.py` writes
the `RENAMES` list (`count` is now `u_x.count`) from the two netlists; its
header has the three commands.

When the script itself changes, try it on a few deliberate bugs in a
scratch copy of `src/` (a module on the wrong clock, a swapped input, a
changed constant): each must be reported.

## Capture build

```bash
sim/run_rec_capture.sh          # whole capture build
sim/run_rec_blackbox.sh         # flight recorder alone, random streams
```

`tb/tb_rec_capture.sv` runs `src/probe/rec_capture_top.sv` (small recorder
sizes in SIM) with the Gowin IODELAY / IDDR models on the pins: 480p x5
(the recorder arms), VI off 50 ms (the timeout triggers), 240p x3 with a
KEY press, VClock stopped 50 ms, 480p x3, then KEY re-arms. Every raw record
is printed (REC) and a GAO model captures one replay pass (GAO). Checked:
the steady fields of the raw records (line counts, line lengths, field
period, active window, 15/30 kHz flag), a timeout with VClock dead, a KEY
marker, and that the expanded replay equals the raw records with the
trigger on the timeout. Result: PASS.

`tb/tb_rec_blackbox.sv` drives `src/probe/rec_blackbox.sv` with long random
record streams (chaotic start that wraps the ring, steady stretch that
arms, progressive / interlaced runs, timeouts, KEY markers) for 8 seeds x
GAO trigger latency 0 / 3 / 8; the expanded replay must equal the raw
records it covers. Result: PASS (24/24).

## M2: capture replay through in_timing and the line store

```bash
sim/run_m2.sh                  # all scenarios
sim/run_m2.sh ed_phase_shift   # one
```

`gen/script_from_records.py` turns a window of a hardware capture
(`captures/*.csv`, any format `tools/rec_decode.py` reads) into a raster
script: one text line per video line (length, 15/30 kHz, active window,
VSync position, flag bits, pattern indices), reproducing each captured
field's timing - line count, line length (mixed-length transition fields
split old-length-first to match the field period), VSync position in the
line, active window - and the flag bits each field really had.
`tb/vi_script_gen.sv` plays the script onto the VI bus with a pattern in
the active area. `tb/tb_m2.sv` runs gc_decoder -> in_timing -> line_store,
prints every in_timing field report and reads every stored line back on a
31.5 MHz clock, comparing it with the pattern. The run script compares the
reports with the captured records and with a reference model of the
classification (blank / interlaced / stable).

Scenarios: the six gauntlet switches (240p -> 480i -> 288p -> 576i -> 480p
-> 576p -> 240p), the Eternal Darkness phase shift and 480p -> 480i, Rogue
Leader's width flip and cinematic entry / exit.

## Stimulus generators (`gen/`)

`make_stim.py` (synthetic modes, or a capture), `vibus.py` (bus model and colour
reference), `dsl_decode.py` (DSView capture decoder), `zero_init.py` (GHDL netlist
initialisation), `script_from_records.py` and `stretch_field.py` (raster scripts from
the captured timing records).