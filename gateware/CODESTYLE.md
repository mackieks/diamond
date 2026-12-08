# Diamond code style

This guide is for the SystemVerilog in `src/`. We use a small part of the language, on
purpose; section 2.7 lists it. The reader we write for is an
intermediate engineer, think a junior electrical engineer, who knows what a
flip-flop, a counter and a state machine are, but has never seen this design
and isn't an RTL specialist. They should be able to open any module and work
out what it does, which clock it runs on, where each number comes from, and
how to change it safely, without reverse-engineering bit tricks or chasing
the answer through five other files.

Two references set the standard:

- **Structure:** the video processor of tschicki's
  [PS2-Portable](https://github.com/tschicki/PS2-Portable/tree/main/SysCon%20Firmware/SysCon_FW/ps2_video_processor/source),
  hand-written VHDL that also takes a console's video to an LCD. How it lays
  out a module, names its signals, splits its processes and state machines,
  and writes down its pipelines is what our code should look like. Section
  2 translates it into SystemVerilog.
- **Comments:** the tone, grammar and syntax of MaplePad's code style
  (section 1).

Most rules come with an example. A "before" shows how code in this design
once read, with the file it was in; the "after" shows what the rule asks
for.

**Two branches.** The HDL is developed on the `testing` branch, where the
simulations and proofs (`sim/`), the tools (`tools/`) and the diagnostic
builds are; this guide names files there. The `main` branch is what gets
built and published: the same design with the simulation and diagnostic
hooks taken out, and nothing else. A change is made and checked on
`testing`, then carried over to `main`, and the two have to build the same
bitstream (`testing`'s `README.md`, "Branches").

## 1. Comments

- Write like you're explaining the design to a colleague at the next desk.
  Plain words, contractions are fine ("we", "it's", "doesn't"), but keep the
  technical meaning exact.
- Start with lowercase, except for names that are always capitalized:
  VClock, DE, PLL, BSRAM, NTSC, `out_ctrl`, NV3052C and so on.
- **Never end a comment with a period.** That includes one-liners, inline
  comments and the last line of a block comment. A `?` or `!` is fine when it
  actually fits.
- Put a one-line `//` comment above the block it explains. Use an inline
  comment only for a short detail about that one line, such as a unit, a
  polarity or a pin's electrical role.
- Explain what the code can't say by itself: why, the hardware limit, the
  timing reason, the protocol quirk. Don't restate the code. "count the
  lines" above `lines <= lines + 1` adds nothing; "an HSync on the VSync
  pixel belongs to the field that starts there" is worth its line.
- Wrap a comment only when the explanation needs the room.
- **No history in the source.** Dates, "owner, 2026-11-15", quotes from
  hardware rounds, milestone codes (M6b, M7) and notebook entry numbers belong
  in the project's notes and git, not in the RTL. The code describes what's
  true now.
- **No commented-out code.** Old values and dead lines go; git remembers them.
- **Say it in words before you say it in symbols.** A note like
  `t_q = w0 = y | h << 9 | kind << 14` is a fine reference, but a first-time
  reader needs a sentence first: "word 0 of a list element holds its row,
  height and kind".

Before (`src/output/scaler.sv`):

```verilog
// (owner, 2026-11-15) white balance as R / G / B gains <= 1 (no clipping); 256 is
// exact (the neutral setting passes the picture bit for bit). One more stage: out_ctrl
// LEAD 12.
```

After:

```verilog
// colour temperature: scale red, green and blue by gains of at most 1, so a
// bright pixel can never clip. A gain of 256 is exactly 1, which means the
// neutral setting passes every pixel through untouched
//
// this is one more pipeline stage, which out_ctrl's LEAD accounts for
```

## 2. Module structure

Every module is laid out in the same order, so a reader always knows where to
look:

1. **header**: what it does, its clock(s), its latency if others depend on it,
   and how it works as a short walk-through or pseudocode (section 2.1)
2. **ports**, grouped by interface (2.2)
3. **constants**: `localparam`s for every number with a meaning (section 4)
4. **declarations**, grouped by role under one-line labels (2.3)
5. **instances** of smaller modules, with named port connections (2.4)
6. **always blocks**, each named for its one job (2.5)
7. **outputs**, all assigned together at the end (2.6)

Here's what that looks like for a small module of ours, the backlight PWM
(`src/output/backlight_pwm.sv`, with its duty table cut short):

```systemverilog
// -----------------------------------------------------------------------------
// backlight_pwm: dims the LCD backlight through the AP3019A's CTRL pin
//
// clock: i_clk is the 25 MHz oscillator. i_level comes from clk_lcd
//
// the AP3019A only takes PWM up to about 2 kHz, so we run at 1 kHz. Its LEDs don't
// light below roughly 25 % duty (10 % and 20 % stay black, 30 % lights), so we model
// the light as duty - 25 % and space the levels by equal ratios of light: 30 % at
// level 1 to 100 % at level 10, with level 0 one more ratio down
// -----------------------------------------------------------------------------

module backlight_pwm #(
    parameter integer CLK_HZ = 25_000_000,
    parameter integer PWM_HZ = 1_000
)(
    input  wire       i_clk,

    // brightness from the OSD (clk_lcd, changes rarely)
    input  wire [3:0] i_level,          // 0 = dimmest .. 10 = full

    // to the board
    output wire       o_pwm             // AP3019A CTRL, high = on
);

localparam integer PERIOD = CLK_HZ / PWM_HZ;     // clocks per PWM period

// synthesis translate_off
initial begin
    if (PERIOD != 25_000) begin
        $display("ERROR backlight_pwm: the duty table is in clocks of a 25 000-clock period");
    end
end
// synthesis translate_on

// ---- level from the OSD
wire [3:0]  level;                    // i_level in this clock domain

// ---- PWM
logic [14:0] on_cycles      = PERIOD;
logic [14:0] period_counter = 15'd0;
logic        pwm_r          = 1'b1;

// the level comes from clk_lcd. It changes so rarely that a mixed value for one period
// on the way through doesn't matter
sync_level #(.WIDTH(4), .STAGES(2), .INIT(4'd10)) u_level_sync (
    .i_clk   (i_clk),
    .i_level (i_level),
    .o_level (level)
);

// on-time for each level, in clocks of the 25 000-clock period. The light is taken as
// duty - 25 %: 5 % at level 1, and r times more with every level, up to 75 % (always
// on) at level 10:
//     on = 25 000 x (25 % + 5 % x r^(level - 1)),   r = 15^(1/9) = 1.351
// `py -3 tools/number_tables.py` recomputes the table and compares
always_ff @(posedge i_clk) begin : duty_table
    case (level)
        4'd0:    on_cycles <= 15'd7175;     // 28.7 %
        4'd1:    on_cycles <= 15'd7500;     // 30.0 %, the dimmest that lit on the bench
        ...
        default: on_cycles <= PERIOD;       // level 10: always on
    endcase
end

// on for on_cycles, then off until the period ends
always_ff @(posedge i_clk) begin : pwm_counter
    if (period_counter == PERIOD - 1) begin
        period_counter <= 15'd0;
    end else begin
        period_counter <= period_counter + 15'd1;
    end
    pwm_r <= (period_counter < on_cycles);
end

assign o_pwm = pwm_r;

endmodule
```

**One module, one job.** If you can't say what a module does in one sentence
without "and", it's two modules. The reference's largest file is about 770
lines; its panel raster (`video_out.vhd`) is 230 lines and only counts pixels
and lines. As a working limit, past about 500 lines or eight always blocks,
look for the second job. The top level only wires modules together: no state
machines, counters or pixel maths in it.

### 2.1 Header

Answer these, in this order:

1. what the module does, in one to three sentences;
2. which clock(s) it runs on, and which signals cross into or out of it;
3. latency, when other modules depend on it ("the first pixel comes out 12
   clocks after `i_go`");
4. how it works: a short numbered walk-through, or pseudocode for an
   algorithm, so the reader has the plan before the code;
5. the layout of any memory or packed word the module owns (what's at which
   address, which bits mean what).

Keep the long derivations (formulas, measurements, alternatives that were
tried) out of the header.

A header of 60 lines of continuous prose (frame lock, line timing, the store
margin, the scaling policy, the window memory, deinterlacing, sharp weights
and blanking in one paragraph) doesn't do this job: a newcomer can't tell
which parts matter for which block below. Keep the header to the five points
above, and put a short comment at the block where each idea is implemented.

### 2.2 Ports

- Prefix every port with its direction: `i_` for inputs, `o_` for outputs,
  `io_` for bidirectional pins. This includes clocks: `i_clk`, `i_vclk`.
- Group ports by interface, with a one-line label above each group:
  "// raster from the scaler", "// line store read port", "// to the panel".
- One port per line, with an inline comment where the name doesn't say
  everything (units, polarity, range, which clock it belongs to).
- In a module with more than one clock, say the clock in each group's label,
  and put the domain in the port name when the same signal exists on both
  sides: `i_vclk_field_start`, `o_lcd_field_start`.
- Top-level pins keep their schematic net names (`LCD_DE`, `VClock`,
  `GC_DATA`) so they match `board.cst` and the board; they don't take a
  prefix.

### 2.3 Declarations

Declare the module's registers and wires near the top, in groups that match
the jobs below, each with a one-line label: "// ---- line buffer",
"// ---- element scan", "// ---- buffers that bridge the ROM's two-clock read".
A reader should be able to look at the declarations and see the module's
parts before reading any logic.

Declare a signal once, next to its group, not in the middle of the logic that
first uses it. That's for the module's state and the wires between its parts:
registers, memories, the outputs of instances and of `always_comb` blocks.

A named part of an expression is different. It is a `wire` with its whole
expression on the same line (`wire no_source = !top_stored && !bottom_stored;`),
and it sits right above the logic that uses it, where the reader needs it
(section 6). Moved to the top, it would be a name without its meaning.

### 2.4 Instances

- Connect ports by name, one per line, in the order the submodule declares
  them, with the same grouping labels:

  ```verilog
  scaler u_scaler (
      .i_clk     (clk),
      .i_go      (scaler_go),
      ...
  );
  ```

- Name the instance for its role (`u_scaler`, `u_panel_init`), not `u_sc`.
- If a calculation repeats (a multiply-and-round, a lerp, a synchronizer),
  make it a small module or function with a clear interface rather than
  copying the expression. The reference's scaler builds its bilinear filter
  out of a tiny registered multiplier and a "blend four colours" block,
  instanced per channel.

- A clock-domain crossing is an instance, not three lines repeated: one small
  module for a level (`sync_level`) and one for a toggle that becomes a
  one-clock pulse (`sync_toggle`). Twenty hand-written
  `x_s <= {x_s[1:0], x}` shift registers with `x_s[2] != x_s[1]` compares
  are twenty places to get an index wrong, and the reader can't see at a
  glance what crosses.

### 2.5 Always blocks: one job each, and named

- Every always block gets a name that says its job:
  `always_ff @(posedge i_clk) begin : pwm_counter`. The name shows up in
  simulation and in synthesis messages, and it's the block's title for the
  reader.
- A block does one job, and a register is assigned in exactly one block.
  (`always_ff` makes the second half the language's rule: the block is the
  only thing that may write its variables.)
  One clocked block that boots from flash, forwards Save & Exit, handles
  KEY, resets the PLL, switches the clock source, drives the panel's reset
  and counts a 10 s timeout is seven blocks: `boot_from_flash`,
  `save_request`, `key_panel_switch`, `pll_reset_control`, `clock_source`,
  `lcd_reset` and `no_vclock_timer`.
- Separate derived values from control. When a state machine needs values
  computed from its inputs (scale factors, borders, timing targets), compute
  them in their own block, stage by stage, and let the state machine wait
  for a "ready" flag. `frame_timing.sv` does this: `timing_steps` works out
  the next frame's values and sets `next_ready`, and `frame_schedule` waits
  for it.
- **Combinational logic that needs statements is an `always_comb` block**,
  named like any other, with its output declared just above it:

  ```systemverilog
  logic [11:0] free_line;
  always_comb begin : free_line_length
      if (i_osc_mode) begin
          free_line = i_panel800 ? OSC_LINE_800 : OSC_LINE_640;
      end else begin
          free_line = i_panel800 ? FREE_LINE_800 : FREE_LINE_640;
      end
  end
  ```

  One expression is still a `wire` with an `assign`. A function is for a
  calculation of its own that's used in several places, or a lookup table
  (`contrast_gain(level)`, `dim(colour)`); it isn't a way to write a block.
  (`always_comb` runs once at time zero, so its outputs aren't left at x in
  simulation while the inputs sit still. Don't get that effect from a
  function that takes every input as an argument.)
- `if` and `else` bodies always use `begin`/`end`, even for one assignment,
  and every statement gets its own line. Spell out both branches when both
  matter: a flag that's set in one branch and cleared in the other reads
  better than a default at the top that the reader has to remember.
- Separate the steps inside a block with a blank line and a short comment, the
  same way you'd split a C function into recognizable steps. Where a later
  assignment deliberately overrides an earlier one in the same clock ("last,
  so it wins"), say so, as `window_policy.sv` does.

- **Make priority visible in the structure.** "Last, so it wins" asks the
  reader to hold the whole block in mind. Where one event overrides
  everything else (a line start, a restart), put it first as the outer
  `if`, with the normal behaviour in its `else`. Keep a trailing override
  for the rare case where restructuring would duplicate code, and comment it.

### 2.6 Outputs

Drive every output from a register, and assign them all in one place at the
end of the module:

```verilog
assign o_pwm       = pwm_r;
assign o_menu_open = menu_open;
```

A register that exists only to drive an output takes the output's name with
an `_r` suffix (`pwm_r`, `frame_end_r`). A register that is also the module's
own state keeps its name (`menu_open`, `frame_locked`): the logic reads it
under that name, and a second name for the same thing would have to be
looked up.

The reader then finds every output's source in one spot, and it's obvious
which outputs are registered. A purely combinational output gets a comment
saying so. A module doesn't read its own output port back: it has a wire or
register for the value, and the port is assigned from that.

### 2.7 The SystemVerilog we use

The design is SystemVerilog, but a small part of it: the five things that
let the code say more of what it means. Nothing else from the language is
used (no interfaces, classes, `unique`, `foreach` or `import`).

| we write | for | why |
|---|---|---|
| `logic` | every variable an always block assigns | what `reg` was |
| `wire` | everything an `assign` or a module's output drives | `logic x = a & b;` would be a start value, not a connection, so the two keywords keep their two meanings |
| `always_ff @(posedge clk)` | registers | the block can only make registers, and is the only writer of its variables |
| `always_comb` | combinational logic that needs statements | no sensitivity list to get wrong, and it runs at time zero |
| `typedef enum` | a state, or a code that's one of a few named values | no numbers to keep in step, and no value that isn't in the list |
| `typedef struct packed` | values that travel together | the fields have names on both sides (section 5) |

What comes with them:

- **Start values go on the declaration**: `logic [3:0] level = 4'd10;`, and
  for a small array a list, `logic [9:0] window_first [0:3] = '{10'd0, 10'd0,
  10'd0, 10'd0};`. An `initial` block may not write a variable that an
  `always_ff` writes.
- **A memory loaded from a generated file** needs its `initial`, so the one
  block that writes it stays a plain `always @(posedge clk)`, with a comment
  saying why (`osd_memory.sv`). Simulation models that write one variable
  from two blocks, or wait with `#`, are plain `always` too (`lcd_clock.sv`,
  `lcd_pins.sv`).
- **A task called from an `always_ff` is `automatic`**; a loop variable is
  declared in its loop (`for (int i = 0; ...)`).
- **Choose between two enum values with `if` / `else`**, not `? :`.
- **A memory's words are plain vectors**, even when they hold a record:
  `logic [$bits(ring_wdata)-1:0] ring [0:DEPTH-1];`, not
  `entry_t ring [0:DEPTH-1];`. yosys reads the second as one record, with no
  message.
- **What more than one module needs lives in a package** beside them: a
  type (`out_ctrl_pkg::report_t`), a number (`panel_pkg::ACTIVE_LINES`), a
  small function (`math_pkg::times_const`). It's used with the package's
  name. A package can't use another package's names (yosys), so a number
  that depends on others goes in the same package as they do. The packages
  come before the modules in the build script and in the benches' file
  lists; `sim/pkgs.sh` has the list.
- **A parameter is a plain number or vector**, not a record: neither Icarus
  nor yosys reads a field out of a record parameter, or takes a named list
  as its value. A word that a parameter sets has named bit numbers
  (`settings_pkg::SCALE_PAL_CROP`), used on both sides.
- **The width of a type is a named constant** beside it
  (`settings_pkg::SETTINGS_BITS`): yosys has no `$bits` of a package's type.
  A module that depends on the width checks it in simulation.
- **A register's start value is a constant or a comparison of constants**
  (`logic turned_r = (settings_pkg::DEFAULT_PANEL ==
  settings_pkg::PANEL_640_TURNED);`). Not a named list (`'{turned: ...}`:
  Icarus and yosys don't take one), and not a function call: yosys gave a
  record built in a function an unknown bit, without a message. A record
  that needs a start value for each field is a register for each field.
- **A package's function doesn't name the package's enum values** (yosys).
  The comparison goes in the module that needs it.

Three tools have to accept every construct: Icarus Verilog (the benches),
yosys (`sim/equiv.sh`) and GowinSynthesis. Some of the rules above are
theirs: yosys has no `import`; Icarus wants a cast on `state <= c ? A : B`;
neither takes `'{default: '0}` or a repeat count in a list. Before using
something new, run it through all three: compile a bench that holds it with
Icarus, run `sim/equiv.sh` on the module, and synthesize the design.

## 3. Names

A signal's name should say what it holds, in the reader's words.

- No single-letter or two-letter names outside a loop index or a few-line
  local scope. `r`, `ww`, `ep`, `sp`, `gi`, `lc`, `xs`, `pc`, `nv` and `nd`
  send the reader to the declaration every time. Write `win_row`,
  `win_width`, `elem_ptr`, `str_ptr`, `glyph_idx`, `logo_col`.
- Counters say what they count: `pixel_counter`, `line_counter`,
  `period_counter`, and if the range isn't obvious from the width, a comment
  on the declaration gives it ("0 .. 863").
- A delayed copy says what it's for and how far it's delayed:
  `de_d1`, `de_d2`, or better, `rom_data_ready` when it means "the ROM word
  arrived".
- Name the sides of a pair so they can't be mixed up. Two source lines called
  `t` and `u` (`t0`, `u1`, `s1_tcb0`, `s1_ucr1`) need a lookup; `top` and
  `bot` (`top0`, `bot1`, `s1_top_cb0`) don't.
- Put the unit in the name or right beside it when it isn't obvious:
  `hold_osc_cycles`, `lag_half_lines`, `rate_10hz`.
- Keep the established suffixes, and spell them out in each module header
  that uses them:
  - `_n`: active low (`hs_n`, `vs_n`);
  - `_r`: the register behind an output;
  - `_lcd`, `_osc`: a copy that a synchronizer brought into that clock domain
    (`panel800_lcd`, `menu_open_osc`);
  - `_q`: one clock delayed, for edge detection (`de_q`, `vs_q`);
  - `s1_`, `s2_` ...: pipeline stage 1, 2 ... of the same module.

- **No prefix families that need a legend.** `r_`, `l_`, `lp_`, `e_`, `n_`,
  `fr_`, `c_`, `v_`, `s_`, `m_`, `cg_` each stand for a phrase the reader has
  to memorise from the header. Write the phrase: `report_lines`,
  `live_first_line`, `prev_field_lines_written`, `next_line_length`,
  `frame_vstep`. The reference never needs a legend: `spritebuffer_addr_wr`,
  `read_counter_enable`, `sprite_line_to_draw`.
- **Port names are whole words too.** Putting `i_` in front of `f_llen`
  doesn't make it readable: `i_field_line_clocks`, `i_field_de_width`,
  `o_status_lag_lines`.
- **A memory's name says what it holds and whether it's written.** A memory
  that's rewritten every frame is a RAM, not "ROM T": `glyph_rom`,
  `layout_ram`.

## 4. Numbers

Give a number a name when it's timing, geometry or protocol, when it appears
more than once, or when its meaning isn't obvious from the line it's on. A
`1`, a `0` or a bit index into a clearly named field can stay a literal.

### Derive it, don't hand-compute it

The worst case is a value computed by hand from a parameter that can change.

Before (`out_ctrl.sv`):

```verilog
va_q <= ({10'd0, n_q} << 4) + ({10'd0, n_q} << 2) + ({10'd0, n_q} << 1) + {10'd0, n_q};   // 23 = VA
```

If someone changes the `VA` parameter, this keeps multiplying by 23 and the
frame-start schedule silently breaks. After, with whole-word names (section 3)
and the panel's number from its package:

```verilog
// the frame starts its VSync and back-porch lines (of next_line_clocks each) before its
// first active line
wire [26:0] porch_full = next_line_clocks * panel_pkg::FIRST_ACTIVE_LINE;
```

Synthesis turns a multiply by a constant into shifts and adds by itself.
Write the math and let the tool do the shifts. The same goes for `act * 480`
written as `{act, 9'd0} - {act, 5'd0}`, a PLL ratio of 7 written as
`{t_act, 3'b000} - t_act` and a glyph pitch of 6 written as
`{id, 2'b00} + {id, 1'b0}`.

One catch on this device: DSP blocks are scarce (7.75 of 10 in use), and
GowinSynthesis 1.9.12 puts a multiply by a constant into a DSP block, even
with `syn_dspstyle = "logic"` on the result. So check the report's DSP count
after writing a multiply. When it took a DSP, write the product as a function
that adds one shifted copy per set bit of the constant. With a constant
argument it's a few adders, and unlike hand-written shifts it still follows
the constant if that changes. `math_pkg.sv` has the function, once, for every
module:

```systemverilog
// x * factor, both unsigned
function automatic [31:0] times_const(input [31:0] x, input [15:0] factor);
    times_const = 32'd0;
    for (int b = 0; b < 16; b = b + 1) begin
        if (factor[b]) begin
            times_const = times_const + (x << b);
        end
    end
endfunction
```

```verilog
wire [26:0] porch_full = math_pkg::times_const(next_line_clocks, panel_pkg::FIRST_ACTIVE_LINE);
```

Constants derive from each other, too. When one latency is "the read latency
plus two", write `localparam READ_END = READ_START + 2;`, not a second literal.
The reference's scaler names its whole pipeline schedule this way.

### A table of numbers shows its formula

Some numbers can't be derived in the source: a gain per menu level that
comes from a power or a logarithm, a colour fit. Those are tables of
literals, and the reader's question is where each number came from. Put the
formula in a comment right above the table, in a form the reader can check
one entry of with a calculator, and say how it's rounded:

```verilog
// contrast: 128 x (0.5 + 0.1 x level)
function [8:0] contrast_gain(input [3:0] level);
    case (level)
        4'd0:    contrast_gain = 9'd64;
        4'd1:    contrast_gain = 9'd77;
```

A formula in the module header, sixty lines above the table, doesn't do
this job. Every exception gets its reason there too (`colour_ctl.sv`: the
gamma bend held at -149, green on the cool side).

`tools/number_tables.py` holds each formula once more in Python, reads the
numbers out of the source and compares. Add a new table to it, and when a
range changes, take the new numbers from its `--print`.

### Durations are times, not bit positions

Before (`lcd_top.sv`):

```verilog
if (src_t[15]) begin            // ~1.3 ms without VClock
...
if (&src_t) src_pend <= 1'b1;   // ~84 ms stable: switch back
```

A bit index hides the duration. Changing it means doing the powers of two in
your head, and the comment is the only place the real number lives. After:

```verilog
localparam integer OSC_HZ = 25_000_000;
localparam integer VCLK_LOSS_TIME = OSC_HZ / 1000 * 13 / 10;   // 1.3 ms of silence
localparam integer VCLK_BACK_TIME = OSC_HZ / 1000 * 84;        // 84 ms of steady VClock

if (timer == VCLK_LOSS_TIME) begin
```

`gc_joybus.sv`'s parameters show the form:

```verilog
parameter CONSOLE_GONE = 2_500_000,    // 100 ms
parameter POLL_PERIOD  = 416_667,      // 16.7 ms
```

Shortened simulation values follow the same pattern: one localparam per value
near the top (`localparam integer KEY_SAVE_DELAY = SIM ? 25_000 : 1_250_000;`),
not `SIM ? a : b` repeated inline at every use
(`key_sv_t == (SIM ? 21'd25_000 : 21'd1_250_000)`).

The duration sets the counter's width, not the other way round:

```systemverilog
parameter integer RESET_CYCLES = 2_047               // 82 us
...
localparam integer COUNT_BITS = $clog2(RESET_CYCLES + 1);
logic [COUNT_BITS-1:0] reset_count = '0;
```

A duration that happens to be all ones of its counter (2 047, 2 097 151) is
still written as a duration. With the width derived, nothing has to trim the
parameter to fit (`CONSOLE_GONE[21:0]`), and a different duration can't
overflow the counter.

### A number that two modules need is written once

The panel's first active clock was `12'd180` in one module and
`FIRST_ACTIVE_640 = 12'd180` in another, with a comment in each saying where
the other was. Such a number goes in a package (section 2.7), as a sum of
what it's made of:

```systemverilog
localparam [11:0] HSYNC_640        = 12'd20;
localparam [11:0] H_BACK_PORCH_640 = 12'd160;
// the first active clock, counted from the start of HSync
localparam [11:0] FIRST_ACTIVE_640 = HSYNC_640 + H_BACK_PORCH_640;
```

The same goes for a register's start value that repeats a constant
(`logic [11:0] line_length = 12'd1001;` beside `FREE_LINE_640`): use the name.

### Named geometry

A renderer written with `352` (half the line buffer), `10'd35` (the logo's
height), `4'd12` and `4'd9` (a bar cell's width, the last bar cell), `3 * k`
(the logo's dot pitch) and the colours `24'hFFFFFF`, `24'hFF0000` and
`24'h0094FF` leaves the reader to guess what each one is. Name them
(`LB_HALF`, `LOGO_HEIGHT`, `BAR_PITCH`, `BAR_CELLS`, `LOGO_DOT_PITCH`,
`COLOUR_WHITE` ...). When a value comes from the generator
(`tools/osd_gen.py`), the generator writes it into `osd_defs.vh`; don't
retype it.

Raster positions get names too. A `case` on a pixel counter with arms at
`80`, `88` and `90 to 889` (the reference's `video_out` does this) is readable
only with the panel datasheet open; `H_READ_START`, `H_ACTIVE_START` and
`H_ACTIVE_END` read on their own.

### Name the thresholds behind a decision

Before (`out_ctrl.sv`, the same comparison written three times):

```verilog
c_cin <= ((r_k30 ? r_act : {r_act[8:0], 1'b0}) < 10'd438) && w_norm[{r_pal, r_k30}];
```

After, with the report as a record (section 5):

```verilog
// a normal picture is at least this many frame lines tall; anything shorter is a
// letterboxed (cinematic) window
localparam [9:0] NORMAL_MIN_LINES = 10'd438;

// 15 kHz fields count double
wire [9:0] report_frame_lines = i_report.bus_30khz ? i_report.active : {i_report.active[8:0], 1'b0};
wire       report_is_normal   = (report_frame_lines >= NORMAL_MIN_LINES);
```

Then all three places use `report_is_normal`. The same goes for a plausible-raster
check with `10'd500`, `10'd650`, `12'd1700` ... in one line, and for
`lo < 7'd50`, where 50 is a 2 µs bit threshold.

### Fixed-point formats

State the format once and name the value that means "one". Where one module
uses the format, that's at the top of its block; where several do, it's a
package: `colour_pkg` has `GAIN_ONE` (128) and `GAIN_SHIFT` (7) for the
picture adjustments, `scaler_pkg` has the scaler's positions, steps, weights
and sharpness.

Read a fixed-point number through a function that says which part is meant,
not by bit position:

```systemverilog
// instead of
src_line <= src_y_line[25:16];
frac64    = pos[15:10];
// write
src_line <= scaler_pkg::whole_part(src_y_line);
fraction  = scaler_pkg::fraction64(pos);
```

Divide by the "one" with its named shift (`product >> colour_pkg::GAIN_SHIFT`),
not with a slice (`product[15:7]`). Mind the width when you do: a shift is
evaluated in the width of its context, so `(a * b) >> 8` assigned to 8 bits
multiplies in 9. Give the product its own wire, as wide as it has to be.

A constant in a fixed-point sum says where it comes from: `SHARP_OFFSET` is
`15'sd1024 + 15'sd64`, the + 1/2 of the weight formula and the rounding, in
the sum's units.

### Widths: let the assignment do the padding

`{6'd0, x}`, `{1'b0, a} + {1'b0, b}` and a width on every literal are the
loudest sign of machine-written HDL. The padding is correct and tells the
reader nothing. The language already zero-extends unsigned operands to the width
of the assignment's left side:

```verilog
// instead of
div_numerator <= {18'd0, number_value};
target_line   <= {1'b0, source_line} + {1'b0, window_lines};
// write
div_numerator <= number_value;
target_line   <= source_line + window_lines;     // target_line is one bit wider, so the carry fits
```

Keep an explicit cast only where it changes the result, and say why: mixing
signed and unsigned (`$signed({1'b0, x})`), comparing two sums that need
their carry, or a concatenation that really builds a word. A counter's limit
is a named constant, not "all ones": `if (line_clocks != LINE_CLOCKS_MAX)`
reads, `if (!(&line_clocks))` doesn't.

## 5. Packed words, records and memory layouts

The design packs a lot into ROM words, report bundles and the settings vector.
Decode each packed word once, into named wires, right after it's read. Then
use only the names.

Before (`osd_render.sv`):

```verilog
R_EL0: begin                        // t_q = w0 = y | h << 9 | kind << 14
    e_k <= t_q[17:14];
    e_ry <= r[5:0] - t_q[5:0];
    if (t_q[17:14] == K_END)
        rs <= R_TAIL;
    else if (r >= t_q[8:0] &&
             {1'b0, r} < {1'b0, t_q[8:0]} + ((t_q[17:14] == K_LOGO) ? 10'd35 : {5'd0, t_q[13:9]})) begin
```

After:

```verilog
// word 0 of a list element: the row it starts on, its height and its kind
wire [8:0] el_row    = i_layout_data[8:0];
wire [4:0] el_height = i_layout_data[13:9];
wire [3:0] el_kind   = i_layout_data[17:14];
// the logo is taller than the 5-bit height field allows, so its height is fixed
wire [9:0] el_rows   = (el_kind == KIND_LOGO) ? LOGO_HEIGHT : el_height;
wire       el_on_row = (win_row >= el_row) && (win_row < el_row + el_rows);

SCAN_WORD0: begin
    elem_kind <= el_kind;
    elem_row  <= win_row[5:0] - el_row[5:0];
    if (el_kind == KIND_END) begin
        scan_state <= SCAN_TAIL;
    end else if (el_on_row) begin
```

**Records.** The reference passes its video configuration between modules as
a VHDL record, `video_config_t`, with named fields. Ours is a
`typedef struct packed`: one bundle of wires or one wide register whose
fields have names, declared once and used by name everywhere.

```systemverilog
// the field that just ended (out_ctrl_pkg.sv)
typedef struct packed {
    logic [9:0]  lines;             // lines of the field
    logic [11:0] line_vclks;        // line length, VClocks
    logic [9:0]  first;             // HSync count of the first active line
    ...
    logic        stable;
} report_t;
```

```systemverilog
input  out_ctrl_pkg::report_t i_report,     // a port
...
report_hold.lines <= i_report_lines;        // loading it
shown_lines <= i_report.bus_30khz ? LINES_1X : LINES_2X;    // reading a field
```

- A record that several modules share goes in a package next to them; one
  that stays inside a module is declared in its constants section
  (`raster_t` in `osd_compositor.sv`, `request_t` in `osd_draw.sv`).
- The first field listed is the top bits. That only matters where the
  record is also a word with a fixed layout (a ROM word, a register a
  crossing copies whole).
- A pipeline stage that carries a record is one register: `p1 <= request;`.
- A module's output record is filled field by field at the end
  (`assign o_window.first_line = next_first;`), like any other output.

The stored settings are such a record, `settings_pkg::settings_t`: the menu
fills it, the flash stores it, the top reads the panel type out of it, each
by field name. Its order is the flash record's, so the package says that a
field can only be added at the top.

### Every setting has one default, in one place

`settings_pkg.sv` has a block of `DEFAULT_*` constants, one for each setting,
in the menu's order and words:

```systemverilog
localparam [3:0] DEFAULT_CONTRAST = LEVEL_MIDDLE;    // 100 %
...
localparam panel_type_t DEFAULT_PANEL = PANEL_640_SPI;
```

That block is the only place a default is written. A register that holds a
setting starts at its constant (`logic [3:0] contrast =
settings_pkg::DEFAULT_CONTRAST;`), and Reset to Defaults assigns the same
name. Nothing else keeps a copy:

- not a module parameter (`PANEL800_DEFAULT`) or a bare start value (`'0` for
  "the SPI panel")
- not a neighbour that happens to have the value (`LEVEL_MIDDLE` for the
  contrast's default: the middle is a fact about the bar, the default is a
  choice)
- not a tool or a bench: `tools/osd_gen.py` reads the constants out of the
  package, and `sim/osd_check.py` works out what it expects from them

A new setting gets its constant in the block with its field in the record.
A value that has to be the same for another reason isn't a default and keeps
its own name (`settings_flash`'s `OLD_COLOUR_TEMP_BITS` is the record's
format, and must not follow `DEFAULT_COLOUR_TEMP`).

A word that a build parameter sets can't be a record (section 2.7). The
scaling choices are that case: one bit each, with the bit numbers named in
the package and used wherever the word is read or written. The parameter's
value is the package's defaults as that word (`DEFAULT_SCALING`); a build
variant that starts from another choice says so on top of it
(`src/config/crop/lcd_variant.vh`):

```systemverilog
localparam integer SCALE_PAL_CROP = 1;
...
wire pal_crop = i_scale[settings_pkg::SCALE_PAL_CROP];
```

**Memory layouts.** A module that owns a memory describes its layout in the
header: what's at which address range and what each word's bits mean. The
reference does this in a comment block before its sprite RAM, and
`osd_memory.sv` does it for the glyph ROM and the layout RAM.

- **Pack and unpack by name.** A bundle packed with `{a, b, c}` in one block
  and unpacked 200 lines away with `bundle[LW-56 -: 10]` only works while two
  hand-kept lists agree. Make it a packed struct. Where a word's bits mean
  different things from case to case (the Status formatter's operation
  word), decode it once into named wires, right after it's read.

## 6. Expressions

- **One level of `? :`** selects a value nicely. A second level is the limit,
  and a third means it should be a `case`.

  Before (`out_ctrl.sv`):

  ```verilog
  wire [2:0] sl_mode = fr_k30 ? (fr_pal ? 3'd5 : 3'd4) : fr_inter ? (fr_pal ? 3'd3 : 3'd2) : (fr_pal ? 3'd1 : 3'd0);
  ```

  After:

  ```systemverilog
  // which of the six modes the frame is, for the Scanlines checkboxes
  logic [2:0] scan_mode;
  always_comb begin : scanline_mode
      casez ({frame_30khz, frame_interlaced, frame_pal})
          3'b1?0:  scan_mode = SL_480P;     // 30 kHz bus: always progressive
          3'b1?1:  scan_mode = SL_576P;
          3'b010:  scan_mode = SL_480I;
          3'b011:  scan_mode = SL_576I;
          3'b000:  scan_mode = SL_240P;
          default: scan_mode = SL_288P;
      endcase
  end
  ```

- **Name the parts of a long condition.** If a condition doesn't fit on one
  readable line, the reader can't hold it in their head either.

  Before (`out_ctrl.sv`, the decision that blanks a line):

  ```verilog
  if (!run_locked || !fr_show || !e_ok || und || (ovr && (v0 || v1)) || (!v0 && !v1) ||
      (v0 && !v1 && wv >= 5'd8) || (!v0 && v1 && wv < 5'd8)) begin
  ```

  After:

  ```verilog
  // a line goes black when there's no picture to show, when the line store
  // couldn't keep up, or when the source lines it needs don't exist
  wire no_picture   = !i_frame_locked || !i_frame_show || !shown_ok;
  wire store_late   = writer_behind || (writer_lapped && (top_stored || bottom_stored));
  wire no_source    = !top_stored && !bottom_stored;
  // next to a missing line, show this one only where it has the larger weight
  wire missing_wins = (top_stored && !bottom_stored && weight >= scaler_pkg::HALF_WEIGHT) ||
                      (!top_stored && bottom_stored && weight < scaler_pkg::HALF_WEIGHT);

  if (no_picture || store_late || no_source || missing_wins) begin
  ```

- **Name intermediate results.** An enum lookup written as
  `t_addr <= TAB_BASE + {1'b0, e_arg} + 10'd1 + {6'd0, sdisp[{t_q[3:0], 2'b00} +: 4]};`
  is three ideas: the enum's table, skip its header word, then index by the
  setting's current value. Give the setting value and the table address names
  first.

- **Don't hide a constant multiply in shifts** (section 4).

## 7. State machines

- **Several small machines beat one big one.** Give each distinct activity its
  own machine, state register and always block, with a few states named for
  what happens in them. One machine starts another with a one-clock start
  flag and waits on its busy flag. The reference's sprite module draws its
  overlay this way: one machine takes register writes, one walks the sprite
  list, one draws a sprite's pixels, none with more than seven states.

  The OSD is drawn this way. `osd_draw.sv` has a scan machine that walks the
  element list, and each kind of element has its drawing machine in a module
  of its own (`osd_text.sv`, `osd_bar.sv`, `osd_logo.sv`, `osd_fill.sv`).
  The scan machine is in `SCAN_START` for one clock, which is the start
  flag of the machine for that element's kind (`start_string`, `start_bar`
  ...), and then waits in `SCAN_DRAWING` while `drawing_busy`. Each machine
  owns its registers; what they share, the glyph ROM's address and the
  request position, has a block each in `osd_draw.sv` (`column_fetch`,
  `request_position`). The hand-off costs one clock per drawn element.
- **States are an enum, named for what happens:**

  ```systemverilog
  typedef enum logic [1:0] {
      LOGO_IDLE,
      LOGO_MASK,      // the first column's word
      LOGO_DOTS
  } logo_state_t;
  logo_state_t logo_state = LOGO_IDLE;
  ```

  No state numbers; the list counts up from 0. A state register is named
  after its machine (`scan_state`, `text_state`) and its type after the
  register (`scan_state_t`). Choose between two next states with
  `if` / `else`. A list that isn't a choice of one (a counter's values, a
  code used as an index) stays a set of constants. States called
  `X_D1 ... X_D6` are "the first to sixth division"; `CALC_HSYNC`,
  `CALC_GET_VSYNC` and `CALC_LAG_MUL` say what is being worked out.
- **Memory latency gets one mechanism, not a pair of wait states per read.**
  A read either goes through a small "wait for ROM" state that returns to
  the state that asked, or the data is consumed by a state that's explicitly
  named for when it arrives. Wait states such as `R_ELW`, `R_ELWB`,
  `R_EL1WB` and `R_SW1B` each mean "two clocks later"; say that once
  (`read_layout()` in `osd_draw.sv` sets the address, the wait and the state
  that uses the word).
- **Write the plan above the machine.** Before a machine with more than a
  handful of states, a short pseudocode comment walks through what it does
  per line or per frame. The reference describes its sprite drawing this way.
- Keep a task that changes the state (`start_glyph()` in `osd_text.sv` sets
  `text_state`) obvious at the call site, so the caller reads as "start a
  glyph, which moves us to the column state".

- **A step counter is a state machine without names.** `if (h == 12'd3)`,
  `mult_step == 4'd9` and `page_entry[0]` each hide a sequence in a number.
  Name the steps (`STEP_POSITION`, `STEP_LINE`, `STEP_PLACE`, `STEP_STORED`
  in `line_mapper.sv`), even when a counter drives them.

## 8. Pipelines

- Label each stage with `// stage N:` and the equation it computes, the way
  you'd write a calculation on paper:

  ```verilog
  // stage 1: where this output pixel lies in the source (a position, scaler_pkg)
  //   x_src = x0 + pixel * step
  ...
  // stage 2: split into the pixel index and the fraction between it and the next
  ```

  The reference's bilinear scaler reads like a worked calculation because of
  this.
- State the fixed-point formats once, in a short block at the top of the
  pipeline (section 4).
- Name the latency and derive the dependants. The scaler's latency (12
  clocks) and `out_ctrl`'s `LEAD` must match, so `SCALER_LATENCY` is in one
  shared include (`scaler_latency.vh`) and `LEAD` is set from it.
- Keep each stage's registers together, named with the stage prefix (`s1_`,
  `s2_`), one per line.

## 9. Clock domains

This design has three clocks: `vclk` (the Wii's 54 MHz), `clk` / `clk_lcd`
(the panel clock from the PLL, or the oscillator without VClock) and `osc`
(the FPGA's 25 MHz internal oscillator).

- Say in each module header which clock it runs on, and label each port group
  with its domain (section 2.2).
- At every crossing, a comment says what crosses and why it's safe, for
  example "a toggle crosses; the data was registered before the toggle
  flipped and stays put until the next one". `report_crossing.sv` is the
  model here.
- A crossing is an instance of one of the small synchronizer modules in
  `src/common/` (section 2.4), named for what crosses (`u_panel800_sync`).
  Where a module has more than one clock, the copy's name ends in the
  domain it's in (`panel800_lcd`). Use the synchronized copy, never the
  source, on the far side.

## 10. Resets and initial values

The reference resets everything through an active-low `i_rst_n`. We do
something different on purpose, and we say so:

- Registers get their power-up value in the declaration (`logic x = 1'b0;`;
  a small array takes a list, section 2.7).
  The GW1NR loads those at configuration, so most of the design needs no
  reset at all.
- Where a part of the design must restart while running (the panel side when
  its clock is switched, the init sequencer on a panel change), it has a
  named reset or start input (`lcd_rst`, `i_start`), and its header says what
  it clears and when.
- Don't mix the two for one register: a register is either initialised at
  power-up only, or cleared by a named reset, and a reader can tell which
  from the block it's in.

## 11. Formatting

- 4 spaces per indent, no tabs.
- Aim for lines under 100 characters. Break long expressions by naming parts
  (section 6), not by wrapping them across lines.
- Align the columns of related declarations, port connections and stage
  assignments when it helps comparison, but don't realign unrelated code
  just to make columns.
- Separate the module's parts (section 2) with a one-line banner comment
  (`// ---- line buffer`). Keep one banner style per file.

## 12. Files that follow other rules

- **`gc_decoder.sv`** is a cycle-exact rewrite of GCVideo Lite's VHDL decoder,
  checked against it by `sim/run_decoder_equiv.sh`. Keep its structure and
  license header. Comment fixes and port renames are welcome; restructuring
  isn't.
- **Generated files** (`src/osd/gen/*`) are written by `tools/osd_gen.py`.
  Fix the generator, not the output. Its inputs that aren't HDL the design
  includes (`tools/lcd_init_rom.vh`) live with it, not in `src/`.
- **Diagnostic builds** (`src/probe/`, the `PROBE`-gated `dbg_*` registers in
  `lcd_top.sv`) aren't part of the product. Label them clearly as diagnostic in
  their headers. `src/probe/` follows this guide like the rest. Signals that GAO
  reads keep the names its configuration and the decoding tool know (`g_first`,
  `g_valid`, `g_ent`), with a comment saying so. `rec_capture_top.sv` keeps its
  own KEY debounce and VClock test and doesn't instance `key_button` or
  `vclk_watchdog`: those behave differently, and new captures have to compare
  with the ones on file.
- **Unused files go.** A file that's in no build and no simulation is deleted
  (git keeps it), or moved to a reference folder with a note saying why it's
  kept.

- **Generated HDL reads like the rest.** The generator writes the names and
  comments a person would: `row_info = {RT_ENUM, S_NTSC_H, PG_MAIN}`, not
  `{3'd1, 4'd2, 3'd0}`; a comment per group of constants; no function that
  returns the same value for every input.
- **Testbenches** are read by the same newcomer. One statement per line and
  `begin` / `end` apply, and the header says what the bench checks, what it
  prints and which script runs it. A bench reads a module's ports or named
  status outputs, not its internal registers: a bench that probes
  `dut.u_oc.j` pins that name in place for good. Where it has to read inside
  (tb_m3, tb_top), its header says what and why. A bench is a simulation
  model: plain `always` and `initial`, `logic` for its variables. Read every
  option in one `initial`: two `initial` blocks that set and read a flag at
  time zero are a race.

## 13. Review checklist

Before committing RTL, read every changed hunk as the newcomer would:

- Is the module in the standard order: header, ports, constants, grouped
  declarations, instances, named always blocks, outputs?
- Do the ports have `i_` / `o_` prefixes and group labels with their clock?
- Does each always block have a name and one job? Is every `if` / `else` body
  in `begin` / `end`, one statement per line?
- Are state machines small, with states named for what happens?
- Can the reader find each meaningful value (time, size, threshold, colour,
  latency) by name? Would changing a parameter quietly break a hand-computed
  number? Does a table of numbers have its formula above it, and does
  `tools/number_tables.py` pass?
- Is there a nested `?:`, a condition longer than one line, or a raw bit slice
  of a packed word outside its decode?
- Do pipeline stages say what they compute, and is the fixed-point format
  stated?
- Do the comments explain why, start lowercase and end without a period?
  Is there history (dates, owner quotes, milestone codes) or commented-out
  code in the source?
- Is the clock domain clear, and is every crossing explained?

- Is the module one job, and under about 500 lines? Is the top level only
  wiring?
- Are there `{N'd0, x}` paddings, prefix families that need a legend, or
  packed words unpacked by position?
- Is every clocked block an `always_ff` and every combinational block an
  `always_comb`, states an enum, a bundle a packed struct? Does anything
  use SystemVerilog beyond section 2.7?
- Is a number that two modules need written once, in a package? Does a
  counter's width come from its duration?
- Did `sim/equiv.sh` prove the change, or a bench cover it, with a
  deliberate bug to show the check can fail?
