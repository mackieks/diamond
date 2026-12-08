// -----------------------------------------------------------------------------
// gc_joybus: a GameCube controller on one open-drain pin: sniffs the console's polls,
// or polls the controller itself when no console is there
//
// clock: i_clk is the 25 MHz oscillator
//
// the protocol, after libjoybus (github.com/loopj/libjoybus, MIT: include/joybus/bus.h,
// commands.h, common/gcn_controller.h, src/backend/rp2xxx/joybus_host.pio):
//   a bit is 4 quarters, MSB first: 1 = 1 quarter low + 3 high, 0 = 3 low + 1 high
//   host stop = 1 quarter low, controller stop = 2 quarters low
//   the Wii runs at 202.5 kHz, a controller (and this poller) at 250 kHz
//   the reply comes within 64 us; >= 80 us between transfers
//   commands: 0x40 read (0x40, analog mode, motor) -> 8 bytes, 0x41 origin -> 10,
//   0x00 identify -> 3
//   reply byte 0 = {err, err latch, need origin, Start, Y, X, B, A},
//   byte 1 = {use origin, L, R, Z, Up, Down, Right, Left}
//
// how it works:
//   1. one decoder watches the wire, whoever drives it: a low pulse shorter than 2 us
//      is a 1, else a 0, and a transaction ends after END_IDLE high. A 0x40 / 0x43
//      transaction carries the buttons in its bits 25 .. 40 (24 command bits and the
//      host stop, then reply bytes 0 and 1): o_buttons = {byte 0, byte 1}
//   2. sniffing: the console's polls go past the decoder like any other
//   3. polling (i_poll_en, OSD Controller = Sniff + Poll): with no console transaction
//      for CONSOLE_GONE and the line idle for PRE_IDLE, the poller sends one command
//      every POLL_PERIOD: identify, origin, then 0x40 03 00 (motor off), at 250 kHz
//   4. any transaction the poller didn't start means the console is back, and polling
//      stops at once (get out of the Wii's way); a missing reply starts over with
//      identify
// -----------------------------------------------------------------------------

module gc_joybus #(
    parameter CONSOLE_GONE = 2_500_000,    // 100 ms
    parameter POLL_PERIOD  = 416_667,      // 16.7 ms
    parameter PRE_IDLE     = 5_000,        // 200 us
    parameter END_IDLE     = 1_750         // 70 us
)(
    input  wire        i_clk,

    // the pin
    input  wire        i_pad,
    output wire        o_pad_low,          // drive the line low (open drain)

    input  wire        i_poll_en,          // OSD: Sniff + Poll
    output wire [15:0] o_buttons,          // {byte 0, byte 1} of the last read
    output wire        o_update,           // one clock: o_buttons updated
    output wire        o_polling           // the FPGA is the host now
);

// ---- bit timing at 25 MHz
localparam [6:0]   ONE_MAX_LOW    = 7'd50;    // a low pulse under 2 us is a 1
localparam integer QUARTER_CLOCKS = 25;       // 1 us: 250 kHz bits
// the phase timer counts down to 0, so a phase of n clocks loads n - 1
localparam [6:0] LOAD_1_QUARTER  = QUARTER_CLOCKS - 1;
localparam [6:0] LOAD_3_QUARTERS = 3 * QUARTER_CLOCKS - 1;

// ---- where things are in a transaction, counted in bits (low pulses) from 0
localparam [6:0] COMMAND_BITS  = 7'd8;                // the command byte
localparam [6:0] READ_BITS     = 7'd24;               // a read command: 0x40 03 00
localparam [6:0] BUTTON_BITS   = 7'd16;               // reply bytes 0 and 1
localparam [6:0] BUTTONS_FIRST = READ_BITS + 7'd1;    // after the command and the host's stop
localparam [6:0] BUTTONS_END   = BUTTONS_FIRST + BUTTON_BITS;
localparam [6:0] REPLY_MIN     = 7'd12;               // fewer: only a command byte and its stop

// ---- the timers' widths, from the times they have to reach
localparam integer CONSOLE_BITS = $clog2(CONSOLE_GONE + 1);
localparam integer IDLE_BITS    = $clog2(PRE_IDLE + 1);
localparam integer POLL_BITS    = $clog2(POLL_PERIOD + 1);
localparam integer HIGH_BITS    = $clog2(END_IDLE + 2);    // it counts one past END_IDLE

// ---- the counters stop at these (their largest values)
localparam [6:0]              LOW_CLOCKS_MAX    = 7'd127;
localparam [6:0]              BIT_COUNT_MAX     = 7'd127;
localparam [CONSOLE_BITS-1:0] SINCE_CONSOLE_MAX = {CONSOLE_BITS{1'b1}};
localparam [IDLE_BITS-1:0]    LINE_IDLE_MAX     = {IDLE_BITS{1'b1}};
localparam [POLL_BITS-1:0]    SINCE_POLL_MAX    = {POLL_BITS{1'b1}};

// ---- commands the poller sends
localparam [7:0]  CMD_IDENTIFY = 8'h00;
localparam [7:0]  CMD_ORIGIN   = 8'h41;
localparam [23:0] CMD_READ     = 24'h400300;    // read, analog mode 3, motor off
localparam [7:0]  CMD_READ_ID  = 8'h40;         // the read commands the decoder takes
localparam [7:0]  CMD_READ_ALT = 8'h43;

// ---- poller states
typedef enum logic [2:0] {
    POLL_OFF,
    POLL_WAIT,      // until it's time to send
    POLL_BIT_LOW,
    POLL_BIT_HIGH,
    POLL_STOP,      // the host's stop bit begins: the line goes low
    POLL_STOP_END,  // ... and is let go a quarter later
    POLL_REPLY      // the reply goes through the decoder
} poll_state_t;

// ---- decoder
wire                  line_high;               // the pin, in this clock domain
logic                 line_high_q   = 1'b1;
logic [6:0]           low_clocks    = 7'd0;    // length of the current low pulse
logic [HIGH_BITS-1:0] high_clocks   = '0;      // time the line has been high
logic [6:0]           bit_count     = 7'd0;    // bits in this transaction
logic [7:0]           command       = 8'd0;
logic [15:0]          reply_buttons = 16'd0;
logic [15:0]          buttons_r     = 16'd0;
logic                 update_r      = 1'b0;
logic                 console_done  = 1'b0;    // a console transaction ended
logic                 poll_no_reply = 1'b0;    // the poller's transaction ended without a reply

// ---- poller
poll_state_t             poll_state    = POLL_OFF;
logic                    poll_ours     = 1'b0;    // the transaction in progress is the poller's
logic [CONSOLE_BITS-1:0] since_console = '0;
logic [IDLE_BITS-1:0]    line_idle     = '0;
logic [POLL_BITS-1:0]    since_poll    = '0;
logic [23:0]             tx_bits       = 24'd0;
logic [4:0]              tx_left       = 5'd0;    // bits left to send
logic [6:0]              phase_timer   = 7'd0;
// our own polls: identify the controller, ask for its origin, then read it every time
typedef enum logic [1:0] {
    STEP_IDENTIFY,
    STEP_ORIGIN,
    STEP_READ
} poll_step_t;
// bits in a command
localparam [4:0] SHORT_CMD_BITS = COMMAND_BITS;
localparam [4:0] READ_CMD_BITS  = READ_BITS;
poll_step_t      poll_step      = STEP_IDENTIFY;
logic            pad_low_r      = 1'b0;

// ============================================================ decoder
wire line_rises   = line_high && !line_high_q;
wire bit_value    = (low_clocks < ONE_MAX_LOW);
wire transfer_end = (high_clocks == END_IDLE) && (bit_count != 7'd0);
wire is_read      = (command == CMD_READ_ID) || (command == CMD_READ_ALT);
wire in_buttons   = (bit_count >= BUTTONS_FIRST) && (bit_count < BUTTONS_END);

sync_level #(.STAGES(2), .INIT(1'b1)) u_pad_sync (
    .i_clk   (i_clk),
    .i_level (i_pad),
    .o_level (line_high)
);

always_ff @(posedge i_clk) begin : decoder
    line_high_q   <= line_high;
    update_r      <= 1'b0;
    console_done  <= 1'b0;
    poll_no_reply <= 1'b0;

    // pulse lengths. The high time stops one past END_IDLE, so that transfer_end (the
    // count equal to END_IDLE) is true in one clock only
    if (!line_high) begin
        high_clocks <= '0;
        if (low_clocks != LOW_CLOCKS_MAX) begin
            low_clocks <= low_clocks + 7'd1;
        end
    end else if (high_clocks != END_IDLE + 1) begin
        high_clocks <= high_clocks + 1'b1;
    end

    // a bit ends at the rising edge
    if (line_rises) begin
        low_clocks <= 7'd0;
        if (bit_count != BIT_COUNT_MAX) begin
            bit_count <= bit_count + 7'd1;
        end
        if (bit_count < COMMAND_BITS) begin
            command <= {command[6:0], bit_value};
        end
        if (in_buttons) begin
            reply_buttons <= {reply_buttons[14:0], bit_value};
        end
    end

    // the transaction ends
    if (transfer_end) begin
        bit_count <= 7'd0;
        if (is_read && bit_count >= BUTTONS_END) begin
            buttons_r <= reply_buttons;
            update_r  <= 1'b1;
        end
        if (!poll_ours) begin
            console_done <= 1'b1;
        end else if (bit_count < REPLY_MIN) begin
            poll_no_reply <= 1'b1;
        end
    end
end

// ============================================================ poller
wire console_active = (since_console < CONSOLE_GONE);
wire may_poll       = i_poll_en && !console_active;
wire time_to_send   = (since_poll >= POLL_PERIOD) && (line_idle >= PRE_IDLE) &&
                      (bit_count == 7'd0);

always_ff @(posedge i_clk) begin : console_timer
    if (console_done) begin
        since_console <= '0;
    end else if (since_console != SINCE_CONSOLE_MAX) begin
        since_console <= since_console + 1'b1;
    end
end

always_ff @(posedge i_clk) begin : line_idle_timer
    if (!line_high) begin
        line_idle <= '0;
    end else if (line_idle != LINE_IDLE_MAX) begin
        line_idle <= line_idle + 1'b1;
    end
end

// the timers and flags first; what a state does further down wins over them in the
// same clock (a send restarts since_poll, a bit loads phase_timer)
always_ff @(posedge i_clk) begin : poller
    if (since_poll != SINCE_POLL_MAX) begin
        since_poll <= since_poll + 1'b1;
    end
    if (phase_timer != 7'd0) begin
        phase_timer <= phase_timer - 7'd1;
    end
    if (poll_no_reply) begin
        poll_step <= STEP_IDENTIFY;
    end
    if (transfer_end) begin
        poll_ours <= 1'b0;
    end

    // a console transaction: stop at once, whatever the poller was doing. Never while
    // the poller drives the line, since it sees its own bits
    if (console_done) begin
        poll_state <= POLL_OFF;
        pad_low_r  <= 1'b0;
    end else begin
        case (poll_state)
            POLL_OFF: begin
                pad_low_r <= 1'b0;
                poll_step <= STEP_IDENTIFY;
                if (may_poll) begin
                    poll_state <= POLL_WAIT;
                end
            end
            POLL_WAIT: begin
                pad_low_r <= 1'b0;
                if (!may_poll) begin
                    poll_state <= POLL_OFF;
                end else if (time_to_send) begin
                    since_poll <= '0;
                    poll_ours  <= 1'b1;
                    case (poll_step)
                        STEP_IDENTIFY: begin
                            tx_bits   <= {CMD_IDENTIFY, 16'd0};
                            tx_left   <= SHORT_CMD_BITS;
                            poll_step <= STEP_ORIGIN;
                        end
                        STEP_ORIGIN: begin
                            tx_bits   <= {CMD_ORIGIN, 16'd0};
                            tx_left   <= SHORT_CMD_BITS;
                            poll_step <= STEP_READ;
                        end
                        default: begin
                            // STEP_READ, from then on (and the one value of poll_step
                            // that isn't a step)
                            tx_bits <= CMD_READ;
                            tx_left <= READ_CMD_BITS;
                        end
                    endcase
                    phase_timer <= 7'd0;
                    poll_state  <= POLL_BIT_LOW;
                end
            end

            // one bit: low for 1 (a 1) or 3 (a 0) quarters, then high for the rest
            POLL_BIT_LOW: begin
                if (phase_timer == 7'd0) begin
                    pad_low_r   <= 1'b1;
                    phase_timer <= tx_bits[23] ? LOAD_1_QUARTER : LOAD_3_QUARTERS;
                    poll_state  <= POLL_BIT_HIGH;
                end
            end
            POLL_BIT_HIGH: begin
                if (phase_timer == 7'd0) begin
                    pad_low_r   <= 1'b0;
                    phase_timer <= tx_bits[23] ? LOAD_3_QUARTERS : LOAD_1_QUARTER;
                    tx_bits     <= {tx_bits[22:0], 1'b0};
                    tx_left     <= tx_left - 5'd1;
                    if (tx_left == 5'd1) begin
                        poll_state <= POLL_STOP;
                    end else begin
                        poll_state <= POLL_BIT_LOW;
                    end
                end
            end

            // the host stop: 1 quarter low, then let the controller answer
            POLL_STOP: begin
                if (phase_timer == 7'd0) begin
                    pad_low_r   <= 1'b1;
                    phase_timer <= LOAD_1_QUARTER;
                    poll_state  <= POLL_STOP_END;
                end
            end
            POLL_STOP_END: begin
                if (phase_timer == 7'd0) begin
                    pad_low_r  <= 1'b0;
                    poll_state <= POLL_REPLY;
                end
            end
            POLL_REPLY: begin
                pad_low_r <= 1'b0;
                if (!poll_ours) begin
                    if (may_poll) begin
                        poll_state <= POLL_WAIT;
                    end else begin
                        poll_state <= POLL_OFF;
                    end
                end
            end
            default: begin
                // the one value of poll_state that isn't a state
                poll_state <= POLL_OFF;
            end
        endcase
    end
end

assign o_pad_low = pad_low_r;
assign o_buttons = buttons_r;
assign o_update  = update_r;
// combinational
assign o_polling = (poll_state != POLL_OFF);

endmodule
