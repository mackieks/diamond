// -----------------------------------------------------------------------------
// xfb_capture_top: records the raw VI bus while a Wii homebrew app shows a known frame
// buffer, for GAO to read out
//
// not the LCD design: a measurement build. The question it answers: does the VI put
// the frame buffer's bytes on the digital bus unchanged? The answer decides whether
// frame-buffer contents can carry data (or drive JTAG) to the FPGA
//
// clocks: VClock for the capture, the decoder and the trigger; the 25 MHz oscillator
// (osc) for the controller line, KEY and the replay. GAO samples on osc
//
//   VData, CSel -> vi_input_capture -> raw byte pairs -> ring (32K samples)  (VClock)
//                                   -> gc_decoder -> signature search -> trigger
//   GC_DATA -> joybus_sniff -> "get ready" packet -> arm                       (osc)
//   frozen ring -> replay -> GAO                                               (osc)
//
// how it works:
//   1. the ring always records the bus: every VClock cycle's byte with its CSel, two
//      samples to an entry. 16384 entries hold 32768 samples, 19 lines of 480p
//   2. arming: the app sends a custom Joybus command on a controller port, first bytes
//      7E 44 4C 43 ("~DLC"); a KEY press arms too. Arming clears a frozen capture
//   3. armed, the decoded pixels are searched for the app's signature row: at least 12
//      pixels with Y near 0x20, then 12 near 0xD0, then 12 near 0x20. That triggers.
//      With no signature for TIMEOUT_FIELDS fields, the next VSync triggers instead
//   4. after the trigger the ring records POST_ENTRIES more entries, then freezes: it
//      holds PRE_ENTRIES entries from before the trigger and the rest after
//   5. frozen, the replay loops: g_first, then 16 header entries (what arrived on the
//      controller line, why and when it triggered), then one window of the ring. The
//      next pass shows the next window; WINDOWS passes cover the ring
//
// GAO reads g_first (its trigger), g_valid and g_ent: scripts/make_xfb_rao.py and
// tools/xfb_decode.py know them by those names. g_ent = {kind, word}: kind 1 is a header
// entry, kind 0 a ring entry (word = two samples {CSel, VData}, the earlier in the top
// nine bits). Their places follow from the order: the 16 header entries in order, then
// the window's ring entries, oldest first, from window * WINDOW_ENTRIES. (An index with
// every entry made GAO's sample memory too wide for the block RAM the ring leaves)
//
// LEDs (active high): RAN_LED = VClock alive; LED_75 = armed (waiting for the
// signature); LED_76 = frozen, read it with GAO
// -----------------------------------------------------------------------------

module xfb_capture_top #(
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
    inout  wire       GC_DATA,          // a controller port's data line: only listened to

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
    output wire       LCD_PWM           // released: the board's pull-up decides
);

// ============================================================ constants
localparam integer RING_BITS    = SIM ? 7 : 14;              // entries: 2^RING_BITS
localparam integer RING_ENTRIES = 1 << RING_BITS;
localparam integer PRE_ENTRIES  = SIM ? 16 : 512;            // kept from before the trigger
localparam integer POST_ENTRIES = RING_ENTRIES - PRE_ENTRIES;
localparam integer HEADER_ENTRIES = 16;
// a replay pass: g_first, a gap, the header, then a window of the ring. GAO stores 4096
// samples from g_first on, so the pass fits in that
localparam integer GAP_CLOCKS     = 7;
localparam integer WINDOW_ENTRIES = SIM ? 40 : 4064;
localparam integer WINDOWS        = (RING_ENTRIES + WINDOW_ENTRIES - 1) / WINDOW_ENTRIES;
// every pass is PASS_CLOCKS long, whatever its window's length: more than the 4096
// samples GAO keeps, so that a capture never runs into the next pass
localparam integer PASS_CLOCKS    = SIM ? 120 : 4500;
localparam integer TIMEOUT_FIELDS = SIM ? 6 : 300;          // 5 s at 60 fields a second
localparam integer DEBOUNCE_BITS  = SIM ? 4 : 18;           // KEY: 2^18 oscillator clocks, 10 ms

// the "get ready" packet's first four bytes: 7E, then "DLC"
localparam [31:0] MAGIC = 32'h7E444C43;
localparam [17:0] FORMAT_ID = 18'h0A5C1;        // header entry 0: this replay format

// the signature: runs of pixels with Y in a band around these values
localparam [7:0] SIG_LOW    = 8'h20;
localparam [7:0] SIG_HIGH   = 8'hD0;
localparam [7:0] SIG_SLACK  = 8'h08;            // the band is the value +- this
localparam [3:0] SIG_RUN    = 4'd12;            // pixels in each run, at least

// why the capture triggered
localparam [1:0] CAUSE_NONE      = 2'd0;
localparam [1:0] CAUSE_SIGNATURE = 2'd1;
localparam [1:0] CAUSE_TIMEOUT   = 2'd2;

typedef enum logic [1:0] {
    SIG_FIRST_LOW,      // the first run near SIG_LOW
    SIG_HIGH_RUN,       // the run near SIG_HIGH
    SIG_LAST_LOW        // the last run near SIG_LOW
} sig_state_t;

typedef enum logic [2:0] {
    REPLAY_OFF,
    REPLAY_FIRST,       // g_first, then the gap
    REPLAY_HEADER,
    REPLAY_WINDOW,
    REPLAY_PAUSE
} replay_state_t;

// ============================================================ declarations
// ---- VClock side: the bus
wire [7:0] captured_vdata;
wire       captured_csel;
wire       pix_ce;
wire [7:0] pix_y;
wire       pix_de;
wire       pix_hs;
wire       pix_vs;
wire [7:0] pix_flags;
wire       is_progressive;
wire       is_30khz;
wire       is_pal;
logic [5:0] vclk_div = 6'd0;    // VClock / 64: a heartbeat for the oscillator side

// ---- VClock side: the ring
logic [17:0]          ring [0:RING_ENTRIES-1];
logic [8:0]           first_sample = 9'd0;       // the entry's first sample, waiting
logic                 second_half  = 1'b0;       // the next sample completes an entry
logic [RING_BITS-1:0] write_addr   = '0;

// ---- VClock side: arming, the signature, the trigger
wire                  arm_vclk;                  // one clock: arm (from osc)
logic                 armed       = 1'b0;
logic                 triggered   = 1'b0;
logic                 frozen      = 1'b0;
logic [RING_BITS-1:0] post_left   = '0;          // entries still to record
logic [1:0]           cause       = CAUSE_NONE;
logic [15:0]          fields      = 16'd0;       // VSyncs since arming
logic [15:0]          line        = 16'd0;       // HSyncs since the VSync
logic [15:0]          trig_fields = 16'd0;
logic [15:0]          trig_line   = 16'd0;
logic [7:0]           trig_flags  = 8'd0;
logic [2:0]           trig_mode   = 3'd0;        // {30 kHz, PAL, progressive}
logic                 pix_hs_q    = 1'b0;
logic                 pix_vs_q    = 1'b0;
sig_state_t           sig_state   = SIG_FIRST_LOW;
logic [3:0]           sig_count   = 4'd0;

// ---- oscillator side
wire        osc;
wire        heartbeat;
logic [7:0] heartbeat_age = 8'hFF;
wire        vclk_alive;
wire        key_now;
logic [DEBOUNCE_BITS-1:0] key_count = '0;
logic       key_level  = 1'b1;
wire [63:0] jb_bytes;
wire [7:0]  jb_bits;
wire        jb_done;
logic [63:0] magic_bytes = 64'd0;    // the last "get ready" packet, whole
logic [7:0]  magic_bits  = 8'd0;
logic [7:0]  magic_count = 8'd0;
logic [15:0] transactions = 16'd0;   // everything seen on the line
logic [15:0] other_last  = 16'd0;    // {first byte, bits} of the last other transaction
logic [7:0]  arm_count   = 8'd0;
logic        arm_toggle  = 1'b0;
wire         frozen_osc;

// ---- oscillator side: the replay, and what GAO reads
replay_state_t        replay_state = REPLAY_OFF;
logic [12:0]          replay_count = 13'd0;      // clocks or entries in this state
logic [12:0]          pass_clock   = 13'd0;      // clocks since this pass's g_first
logic [3:0]           window       = 4'd0;
logic [RING_BITS-1:0] read_index   = '0;         // the entry's place, oldest first
logic                 read_valid   = 1'b0;       // a ring entry is being read
logic                 read_header  = 1'b0;       // a header entry is being read
logic [3:0]           read_header_index = 4'd0;
logic [17:0]          ring_q       = 18'd0;
logic [17:0]          header_word;
logic                 first_r /* synthesis syn_keep=1 */ = 1'b0;
logic                 valid_r /* synthesis syn_keep=1 */ = 1'b0;
logic [18:0]          ent_r   /* synthesis syn_keep=1 */ = 19'd0;
logic                 first_d = 1'b0;            // first_r a clock early
logic                 header_d = 1'b0;
logic [17:0]          header_word_d  = 18'd0;
logic                 valid_d = 1'b0;
wire                  g_first /* synthesis syn_keep=1 */;
wire                  g_valid /* synthesis syn_keep=1 */;
wire [18:0]           g_ent   /* synthesis syn_keep=1 */;

// ============================================================ VClock side
vi_input_capture u_capture (
    .i_vclk          (VClock),
    .i_vdata_pad     (VData),
    .i_csel_pad      (CSel),
    .o_vdata         (captured_vdata),
    .o_csel          (captured_csel),
    .o_cadence_error ()
);

gc_decoder u_decoder (
    .i_vclk           (VClock),
    .i_vdata          (captured_vdata),
    .i_csel           (captured_csel),
    .o_pix_ce         (pix_ce),
    .o_pix_y          (pix_y),
    .o_pix_c          (),
    .o_pix_is_cb      (),
    .o_pix_de         (pix_de),
    .o_pix_hs         (pix_hs),
    .o_pix_vs         (pix_vs),
    .o_pix_field      (),
    .o_pix_flags      (pix_flags),
    .o_is_progressive (is_progressive),
    .o_is_30khz       (is_30khz),
    .o_is_pal         (is_pal)
);

always_ff @(posedge VClock) begin : vclk_heartbeat
    vclk_div <= vclk_div + 6'd1;
end

// ---- the ring: two samples, {CSel, VData} each, to an entry; the first in the top bits
always_ff @(posedge VClock) begin : ring_write
    if (!frozen) begin
        second_half <= !second_half;
        if (!second_half) begin
            first_sample <= {captured_csel, captured_vdata};
        end else begin
            ring[write_addr] <= {first_sample, captured_csel, captured_vdata};
            write_addr       <= write_addr + 1'b1;
        end
    end
end

// ---- the signature: Y in a band around a value
function automatic logic near(input [7:0] y, input [7:0] value);
    // in 9 bits, so that neither sum wraps
    near = ({1'b0, y} + SIG_SLACK >= {1'b0, value}) && ({1'b0, y} <= {1'b0, value} + SIG_SLACK);
endfunction

wire sig_low    = near(pix_y, SIG_LOW);
wire sig_high   = near(pix_y, SIG_HIGH);
wire sig_pixel  = pix_ce && pix_de;
wire sig_found  = sig_pixel && (sig_state == SIG_LAST_LOW) && sig_low &&
                  (sig_count == SIG_RUN - 4'd1);

always_ff @(posedge VClock) begin : signature_search
    if (!armed || triggered || (pix_ce && !pix_de)) begin
        sig_state <= SIG_FIRST_LOW;
        sig_count <= 4'd0;
    end else if (sig_pixel) begin
        case (sig_state)
            SIG_FIRST_LOW: begin
                if (sig_low) begin
                    if (sig_count != 4'd15) begin
                        sig_count <= sig_count + 4'd1;
                    end
                end else if (sig_high && sig_count >= SIG_RUN) begin
                    sig_state <= SIG_HIGH_RUN;
                    sig_count <= 4'd1;
                end else begin
                    sig_count <= 4'd0;
                end
            end
            SIG_HIGH_RUN: begin
                if (sig_high) begin
                    if (sig_count != 4'd15) begin
                        sig_count <= sig_count + 4'd1;
                    end
                end else if (sig_low && sig_count >= SIG_RUN) begin
                    sig_state <= SIG_LAST_LOW;
                    sig_count <= 4'd1;
                end else begin
                    sig_state <= SIG_FIRST_LOW;
                    sig_count <= 4'd0;
                end
            end
            SIG_LAST_LOW: begin
                if (sig_low) begin
                    sig_count <= sig_count + 4'd1;
                end else begin
                    sig_state <= SIG_FIRST_LOW;
                    sig_count <= 4'd0;
                end
            end
            default: begin
                sig_state <= SIG_FIRST_LOW;
            end
        endcase
    end
end

// ---- arming, the trigger, the freeze
wire vsync_start = pix_vs && !pix_vs_q;
wire hsync_start = pix_hs && !pix_hs_q;
wire timeout_now = vsync_start && (fields >= TIMEOUT_FIELDS);
wire trigger_now = armed && !triggered && (sig_found || timeout_now);

always_ff @(posedge VClock) begin : capture_control
    pix_hs_q <= pix_hs;
    pix_vs_q <= pix_vs;

    // the line within the field, and the fields since arming
    if (vsync_start) begin
        line <= 16'd0;
        if (fields != 16'hFFFF) begin
            fields <= fields + 16'd1;
        end
    end else if (hsync_start && line != 16'hFFFF) begin
        line <= line + 16'd1;
    end

    if (trigger_now) begin
        triggered   <= 1'b1;
        post_left   <= POST_ENTRIES;
        cause       <= sig_found ? CAUSE_SIGNATURE : CAUSE_TIMEOUT;
        trig_fields <= fields;
        trig_line   <= line;
        trig_flags  <= pix_flags;
        trig_mode   <= {is_30khz, is_pal, is_progressive};
    end else if (triggered && !frozen && second_half) begin
        // an entry is written in this clock
        if (post_left == 1) begin
            frozen <= 1'b1;
            armed  <= 1'b0;
        end
        post_left <= post_left - 1'b1;
    end

    // arming wins over everything above: a new capture starts
    if (arm_vclk) begin
        armed     <= 1'b1;
        triggered <= 1'b0;
        frozen    <= 1'b0;
        cause     <= CAUSE_NONE;
        fields    <= 16'd0;
    end
end

// ============================================================ the oscillator
generate if (SIM) begin : g_simosc
    // synthesis translate_off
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

// ---- is VClock alive: a heartbeat edge in the last 255 oscillator clocks
sync_toggle u_heartbeat_sync (
    .i_clk    (osc),
    .i_toggle (vclk_div[5]),
    .o_pulse  (heartbeat)
);

always_ff @(posedge osc) begin : heartbeat_watch
    if (heartbeat) begin
        heartbeat_age <= 8'd0;
    end else if (vclk_alive) begin
        heartbeat_age <= heartbeat_age + 8'd1;
    end
end

assign vclk_alive = (heartbeat_age != 8'hFF);

// ---- KEY: arms, like the packet
sync_level #(.STAGES(3), .INIT(1'b1)) u_key_sync (
    .i_clk   (osc),
    .i_level (KEY),
    .o_level (key_now)
);

wire key_settled = (key_now != key_level) && (&key_count);
wire key_pressed = key_settled && !key_now;

always_ff @(posedge osc) begin : key_debounce
    if (key_now != key_level) begin
        key_count <= key_count + 1'b1;
    end else begin
        key_count <= '0;
    end
    if (key_settled) begin
        key_level <= key_now;
    end
end

// ---- the controller line
joybus_sniff u_joybus (
    .i_clk   (osc),
    .i_pad   (GC_DATA),
    .o_bytes (jb_bytes),
    .o_bits  (jb_bits),
    .o_done  (jb_done)
);

// the "get ready" packet: its first four bytes, and at least those 32 bits
wire magic_seen = jb_done && (jb_bytes[63:32] == MAGIC) && (jb_bits >= 8'd32);

always_ff @(posedge osc) begin : controller_line
    if (jb_done && transactions != 16'hFFFF) begin
        transactions <= transactions + 16'd1;
    end
    if (magic_seen) begin
        magic_bytes <= jb_bytes;
        magic_bits  <= jb_bits;
        if (magic_count != 8'hFF) begin
            magic_count <= magic_count + 8'd1;
        end
    end else if (jb_done) begin
        other_last <= {jb_bytes[63:56], jb_bits};
    end
    if (magic_seen || key_pressed) begin
        arm_toggle <= !arm_toggle;
        if (arm_count != 8'hFF) begin
            arm_count <= arm_count + 8'd1;
        end
    end
end

sync_toggle u_arm_sync (
    .i_clk    (VClock),
    .i_toggle (arm_toggle),
    .o_pulse  (arm_vclk)
);

sync_level u_frozen_sync (
    .i_clk   (osc),
    .i_level (frozen),
    .o_level (frozen_osc)
);

// ============================================================ the replay
// the header: what arrived and when it triggered. The VClock side's values hold still
// while frozen, and the replay only runs then
always_comb begin : header_words
    case (read_header_index)
        4'd0:    header_word = FORMAT_ID;
        4'd1:    header_word = {2'b00, magic_bytes[63:48]};
        4'd2:    header_word = {2'b00, magic_bytes[47:32]};
        4'd3:    header_word = {2'b00, magic_bytes[31:16]};
        4'd4:    header_word = {2'b00, magic_bytes[15:0]};
        4'd5:    header_word = {2'b00, magic_bits, magic_count};
        4'd6:    header_word = {2'b00, transactions};
        4'd7:    header_word = {2'b00, other_last};
        4'd8:    header_word = {8'd0, arm_count, cause};
        4'd9:    header_word = {2'b00, trig_fields};
        4'd10:   header_word = {2'b00, trig_line};
        4'd11:   header_word = {7'd0, trig_mode, trig_flags};
        4'd12:   header_word = {14'd0, window};
        4'd13:   header_word = 18'(WINDOWS);
        4'd14:   header_word = 18'(PRE_ENTRIES);
        default: header_word = 18'(WINDOW_ENTRIES);
    endcase
end

// the entry at read_index is at write_addr + read_index: write_addr is the oldest entry
always_ff @(posedge osc) begin : ring_read
    ring_q <= ring[write_addr + read_index];
end

always_ff @(posedge osc) begin : replay
    first_d  <= 1'b0;
    header_d <= 1'b0;
    valid_d  <= 1'b0;
    // the pass clock starts again where a pass starts (REPLAY_FIRST from OFF or PAUSE)
    if (replay_state == REPLAY_OFF || (replay_state == REPLAY_PAUSE && pass_clock >= PASS_CLOCKS - 1)) begin
        pass_clock <= 13'd0;
    end else begin
        pass_clock <= pass_clock + 13'd1;
    end
    if (!frozen_osc) begin
        replay_state <= REPLAY_OFF;
        window       <= 4'd0;
    end else begin
        case (replay_state)
            REPLAY_OFF: begin
                replay_state <= REPLAY_FIRST;
                replay_count <= 13'd0;
            end
            REPLAY_FIRST: begin
                first_d      <= (replay_count == 13'd0);
                replay_count <= replay_count + 13'd1;
                if (replay_count == GAP_CLOCKS) begin
                    replay_state      <= REPLAY_HEADER;
                    replay_count      <= 13'd0;
                    read_header_index <= 4'd0;
                end
            end
            REPLAY_HEADER: begin
                header_d       <= 1'b1;
                header_word_d  <= header_word;
                read_header_index <= read_header_index + 4'd1;
                if (read_header_index == HEADER_ENTRIES - 1) begin
                    replay_state <= REPLAY_WINDOW;
                    replay_count <= 13'd0;
                    read_index   <= RING_BITS'(window * WINDOW_ENTRIES);
                end
            end
            REPLAY_WINDOW: begin
                valid_d      <= 1'b1;
                read_index   <= read_index + 1'b1;
                replay_count <= replay_count + 13'd1;
                if (replay_count == WINDOW_ENTRIES - 1 || read_index == RING_ENTRIES - 1) begin
                    replay_state <= REPLAY_PAUSE;
                    replay_count <= 13'd0;
                end
            end
            REPLAY_PAUSE: begin
                replay_count <= replay_count + 13'd1;
                if (pass_clock >= PASS_CLOCKS - 1) begin
                    replay_state <= REPLAY_FIRST;
                    replay_count <= 13'd0;
                    if (window == WINDOWS - 1) begin
                        window <= 4'd0;
                    end else begin
                        window <= window + 4'd1;
                    end
                end
            end
            default: begin
                replay_state <= REPLAY_OFF;
            end
        endcase
    end
end

// the GAO signals: ring_q is there a clock after its address, so all of them are
// registered once more here
always_ff @(posedge osc) begin : gao_registers
    first_r <= first_d;
    valid_r <= header_d || valid_d;
    if (header_d) begin
        ent_r <= {1'b1, header_word_d};
    end else if (valid_d) begin
        ent_r <= {1'b0, ring_q};
    end else begin
        ent_r <= 19'd0;
    end
end

assign g_first = first_r;
assign g_valid = valid_r;
assign g_ent   = ent_r;

// ============================================================ the board's pins
assign RAN_LED    = vclk_alive;
assign LED_75     = armed;
assign LED_76     = frozen_osc;
assign GC_DATA    = 1'bz;
assign LCD_HS     = 1'b0;
assign LCD_VS     = 1'b0;
assign LCD_DE     = 1'b0;
assign LCD_DOTCLK = 1'b0;
assign LCD_R      = 8'd0;
assign LCD_G      = 8'd0;
assign LCD_B      = 8'd0;
assign spi_res    = 1'b0;
assign spi_cs     = 1'b1;
assign spi_clk    = 1'b0;
assign spi_di     = 1'b0;
assign LCD_PWM    = 1'bz;

endmodule
