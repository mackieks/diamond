// -----------------------------------------------------------------------------
// rec_capture_top: records the timing of every field the Wii sends, for GAO to read out
//
// not the LCD design: a measurement build. One 144-bit record per VSync (plus a 16-bit
// extension, the flag changes inside the field), so that real mode changes, VI dropouts,
// phase shifts and cinematic modes can be replayed in simulation.
// rec_pkg.sv has the records
//
// clocks: VClock for the capture, the decoder and the statistics; the 25 MHz oscillator
// (osc) for everything else, and GAO samples on it
//
//   VData, CSel -> vi_input_capture -> gc_decoder -> vi_field_stats     (VClock)
//                                                      | snapshot + toggle
//   osc: record builder, VClock watchdog, KEY marker -> rec_blackbox -> GAO
//
// how it works:
//   1. vi_field_stats measures each field and hands over a snapshot at its VSync
//   2. the record builder makes a record of it. Record kinds: a VSync (the field that
//      just ended), a timeout (no VSync for 2^20 oscillator clocks, about 42 ms; the
//      statistics are stale), KEY pressed (a marker)
//   3. the records go to rec_blackbox, a flight recorder: it arms itself once the video
//      is steady, triggers on the next change (mode, timing, dropout, KEY), records on,
//      then freezes and plays its ring back for GAO in a loop
//
// GAO reads g_first (its trigger), g_valid and g_ent by those names, and samples on
// osc: scripts/make_rec_rao.py and tools/rec_decode.py know them, so they stay
//
// LEDs (active high): RAN_LED = VClock alive; LED_75 on = armed (waiting for a change),
// blinking = recording; LED_76 on = frozen, read it with GAO. KEY re-arms the recorder
// and adds a marker record
// -----------------------------------------------------------------------------

module rec_capture_top #(
    parameter SIM = 0
)(
    // ---- the Wii's VI bus
    input  wire       VClock,
    input  wire [7:0] VData,
    input  wire       CSel,

    // ---- the board
    input  wire       KEY,              // active low
    output wire       RAN_LED,
    output wire       LED_75,
    output wire       LED_76,

    // ---- the LCD and its SPI: not used here, held quiet (the NV3052C in reset)
    output wire       LCD_HS,
    output wire       LCD_VS,
    output wire       LCD_DE,
    output wire       LCD_DOTCLK,
    output wire [7:0] LCD_R,
    output wire [7:0] LCD_G,
    output wire [7:0] LCD_B,
    output wire       spi_res,
    output wire       spi_cs,
    output wire       spi_clk,
    output wire       spi_di,

    // ---- the other pins in the board's constraint file: not used here, left released.
    // The board's own pull-ups decide (the backlight's is to "on")
    output wire       LCD_PWM,
    inout  wire       GC_DATA
);

// ============================================================ constants
localparam integer DEBOUNCE_BITS  = SIM ? 4 : 18;    // KEY: 2^18 oscillator clocks, 10 ms
localparam [19:0]  SINCE_MAX      = 20'hFFFFF;       // no record for this long is a timeout
localparam [7:0]   RECORD_SPACING = 8'd128;          // clocks between two records at least
// the record's registers hold still after a record; the flight recorder takes them
// RECORD_HOLD - RECORD_TAKEN clocks after they changed
localparam [5:0] RECORD_HOLD   = 6'd40;
localparam [5:0] RECORD_TAKEN  = 6'd33;
localparam [1:0] SETTLE_CLOCKS = 2'd3;    // from the snapshot's toggle to reading it

// ============================================================ declarations
// ---- VClock side
wire [7:0] captured_vdata;
wire       captured_csel;
wire       cadence_error;
wire       pix_ce;
wire       pix_de;
wire       pix_hs;
wire       pix_vs;
wire       pix_field;
wire [7:0] pix_flags;
wire       is_progressive;
wire       is_30khz;
wire       is_pal;
rec_pkg::field_stats_t stats;               // the field that ended (holds still for a field)
wire        stats_toggle;
logic [5:0] vclk_div = 6'd0;    // VClock / 64: a heartbeat for the oscillator side

// ---- oscillator side: is VClock alive?
wire        osc;
wire        heartbeat;                // one clock per edge of the VClock heartbeat
logic [7:0] heartbeat_age = 8'hFF;    // oscillator clocks since the last one
wire        vclk_alive;

// ---- KEY
wire         key_now;                       // the pin, in this clock domain (1 = released)
logic [DEBOUNCE_BITS-1:0] key_count   = {DEBOUNCE_BITS{1'b0}};
logic                     key_level   = 1'b1;    // debounced
logic                     key_press_r = 1'b0;    // one clock: KEY went down
logic                     key_pending = 1'b0;    // a marker record is due

// ---- the record builder
wire                   stats_arrived;            // one clock: a new snapshot
logic                  vsync_pending = 1'b0;     // a VSync record is due
logic [1:0]            settle_count  = 2'd0;
logic [19:0]           since_record  = 20'd0;    // oscillator clocks since the last record
logic [7:0]            spacing       = 8'd0;     // clocks until the next record may be taken
logic [5:0]            hold_count    = 6'd0;
logic                  take;                     // a record is made in this clock
rec_pkg::record_kind_t take_kind;
logic [5:0]            seq           = 6'd0;
rec_pkg::record_t      record        = '0;
rec_pkg::record_ext_t  record_ext    = '0;

// ---- the flight recorder, and what GAO reads
rec_pkg::recorder_state_t recorder_state;
wire         g_first /* synthesis syn_keep=1 */;
wire         g_valid /* synthesis syn_keep=1 */;
wire [rec_pkg::ENTRY_BITS-1:0] g_ent /* synthesis syn_keep=1 */;
logic [22:0] blink = 23'd0;

// ============================================================ VClock side
vi_input_capture u_capture (
    .i_vclk          (VClock),
    .i_vdata_pad     (VData),
    .i_csel_pad      (CSel),
    .o_vdata         (captured_vdata),
    .o_csel          (captured_csel),
    .o_cadence_error (cadence_error)
);

gc_decoder u_decoder (
    .i_vclk           (VClock),
    .i_vdata          (captured_vdata),
    .i_csel           (captured_csel),
    .o_pix_ce         (pix_ce),
    .o_pix_y          (),
    .o_pix_c          (),
    .o_pix_is_cb      (),
    .o_pix_de         (pix_de),
    .o_pix_hs         (pix_hs),
    .o_pix_vs         (pix_vs),
    .o_pix_field      (pix_field),
    .o_pix_flags      (pix_flags),
    .o_is_progressive (is_progressive),
    .o_is_30khz       (is_30khz),
    .o_is_pal         (is_pal)
);

vi_field_stats u_stats (
    .i_vclk           (VClock),
    .i_pix_ce         (pix_ce),
    .i_pix_de         (pix_de),
    .i_pix_hs         (pix_hs),
    .i_pix_vs         (pix_vs),
    .i_pix_field      (pix_field),
    .i_pix_flags      (pix_flags),
    .i_is_progressive (is_progressive),
    .i_is_pal         (is_pal),
    .i_is_30khz       (is_30khz),
    .i_csel           (captured_csel),
    .i_cadence_error  (cadence_error),
    .o_stats          (stats),
    .o_stats_toggle   (stats_toggle)
);

always_ff @(posedge VClock) begin : vclk_heartbeat
    vclk_div <= vclk_div + 6'd1;
end

// ============================================================ the oscillator
generate if (SIM) begin : g_simosc
    // synthesis translate_off
    // a model of the oscillator: 25 MHz
    logic osc_model = 1'b0;
    always begin : oscillator
        #20 osc_model = ~osc_model;
    end
    assign osc = osc_model;
    // synthesis translate_on
end else begin : g_osc
    OSC u_osc (.OSCOUT(osc));
    defparam u_osc.FREQ_DIV = 10;           // 250 / 10 = 25 MHz (+-5 %)
end endgenerate

// ============================================================ is VClock alive?
// the probe's own test, not vclk_watchdog's: here any heartbeat edge in the last 10 us
// counts, there a steady rate over 41 us windows. The captures on file were taken with
// this one, and new ones have to compare with them
sync_toggle u_heartbeat_sync (
    .i_clk    (osc),
    .i_toggle (vclk_div[5]),
    .o_pulse  (heartbeat)
);

// alive: a heartbeat edge within the last 255 oscillator clocks (about 10 us)
always_ff @(posedge osc) begin : heartbeat_watch
    if (heartbeat) begin
        heartbeat_age <= 8'd0;
    end else if (vclk_alive) begin
        heartbeat_age <= heartbeat_age + 8'd1;
    end
end

assign vclk_alive = (heartbeat_age != 8'hFF);

// ============================================================ KEY
// the probe's own debounce, not key_button: the marker is due when the press settles,
// where key_button reports a short press at the release. The captures on file have
// their markers at the press
sync_level #(.STAGES(3), .INIT(1'b1)) u_key_sync (
    .i_clk   (osc),
    .i_level (KEY),
    .o_level (key_now)
);

// the debounced level follows the pin once the pin has differed for 2^DEBOUNCE_BITS clocks
wire key_differs = (key_now != key_level);
wire key_settled = key_differs && (&key_count);
wire key_pressed = key_settled && !key_now;

always_ff @(posedge osc) begin : key_debounce
    if (key_differs) begin
        key_count <= key_count + 1'b1;
    end else begin
        key_count <= {DEBOUNCE_BITS{1'b0}};
    end
    if (key_settled) begin
        key_level <= key_now;
    end
    key_press_r <= key_pressed;
end

// a press asks for a marker record
always_ff @(posedge osc) begin : key_marker
    if (take && take_kind == rec_pkg::REC_KEY) begin
        key_pending <= 1'b0;
    end else if (key_pressed) begin
        key_pending <= 1'b1;
    end
end

// ============================================================ the record builder
sync_toggle u_stats_sync (
    .i_clk    (osc),
    .i_toggle (stats_toggle),
    .o_pulse  (stats_arrived)
);

// a new snapshot asks for a VSync record, once it has had SETTLE_CLOCKS to settle
always_ff @(posedge osc) begin : vsync_arrival
    if (take && take_kind == rec_pkg::REC_VSYNC) begin
        vsync_pending <= 1'b0;
    end else if (stats_arrived) begin
        vsync_pending <= 1'b1;
    end

    if (stats_arrived) begin
        settle_count <= 2'd0;
    end else if (vsync_pending && settle_count != SETTLE_CLOCKS) begin
        settle_count <= settle_count + 2'd1;
    end
end

// which record to make now: a VSync first, then a KEY marker, then a timeout
always_comb begin : choose_record
    take      = 1'b0;
    take_kind = rec_pkg::REC_VSYNC;
    if (spacing == 8'd0) begin
        if (vsync_pending && settle_count == SETTLE_CLOCKS) begin
            take      = 1'b1;
            take_kind = rec_pkg::REC_VSYNC;
        end else if (key_pending) begin
            take      = 1'b1;
            take_kind = rec_pkg::REC_KEY;
        end else if (since_record == SINCE_MAX) begin
            take      = 1'b1;
            take_kind = rec_pkg::REC_TIMEOUT;
        end
    end
end

always_ff @(posedge osc) begin : record_timers
    if (take) begin
        since_record <= 20'd0;
        spacing      <= RECORD_SPACING;
        hold_count   <= RECORD_HOLD;
    end else begin
        if (since_record != SINCE_MAX) begin
            since_record <= since_record + 20'd1;
        end
        if (spacing != 8'd0) begin
            spacing <= spacing - 8'd1;
        end
        if (hold_count != 6'd0) begin
            hold_count <= hold_count - 6'd1;
        end
    end
end

always_ff @(posedge osc) begin : record_registers
    if (take) begin
        record.kind                <= take_kind;
        record.seq                 <= seq;
        record.dt                  <= since_record;
        record.timing              <= stats.timing;
        record.flags.vclk_alive    <= vclk_alive;
        record.flags.key_held      <= !key_level;
        record.flags.csel_stalled  <= stats.csel_stalled;
        record.flags.cadence_fault <= stats.cadence_fault;
        record.flags.bus_30khz     <= stats.bus_30khz;
        record.flags.field         <= stats.field;
        record.flags.pal           <= stats.pal;
        record.flags.progressive   <= stats.progressive;
        record_ext                 <= stats.ext;
        seq                        <= seq + 6'd1;
    end
end

// ============================================================ the flight recorder
wire record_valid = (hold_count == RECORD_TAKEN);

rec_blackbox #(
    .ADDR_BITS    (SIM ? 4 : 10),
    .REPLAY_MAX   (SIM ? 12 : 1008),
    .PRE          (SIM ? 3 : 256),
    .LEAD         (SIM ? 2 : 8),
    .ARM_RECORDS  (SIM ? 2 : 16),
    .POST_RECORDS (SIM ? 12 : 4095)
) u_recorder (
    .i_clk          (osc),
    .i_record_valid (record_valid),
    .i_record       (record),
    .i_ext          (record_ext),
    .i_rearm        (key_press_r),
    .o_state        (recorder_state),
    .o_first        (g_first),
    .o_valid        (g_valid),
    .o_entry        (g_ent)
);

// ============================================================ outputs
always_ff @(posedge osc) begin : led_blink
    blink <= blink + 23'd1;
end

assign RAN_LED = vclk_alive;
assign LED_75  = (recorder_state == rec_pkg::BB_ARMED) ||
                 (recorder_state == rec_pkg::BB_RECORDING && blink[22]);
assign LED_76 = (recorder_state == rec_pkg::BB_FROZEN);

// the LCD is held quiet
assign {LCD_HS, LCD_VS, LCD_DE, LCD_DOTCLK} = 4'b0000;
assign {LCD_R, LCD_G, LCD_B} = 24'h000000;
assign spi_res = 1'b0;
assign {spi_cs, spi_clk, spi_di} = 3'b111;

// released: never driven
assign LCD_PWM = 1'bz;
assign GC_DATA = 1'bz;

endmodule
