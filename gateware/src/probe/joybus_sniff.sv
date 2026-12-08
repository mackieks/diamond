// -----------------------------------------------------------------------------
// joybus_sniff: listens to a Joybus line (a GameCube controller port's data wire) and
// reports the first bytes of every transaction. It never drives the line
//
// clock: i_clk is the 25 MHz oscillator
//
// the line: open drain, high when idle. A bit is one low pulse and the high time after
// it; a short low pulse is a 1, a long one a 0 (the Wii: about 1.2 us and 3.7 us of a
// 4.9 us bit; a controller: 1 us and 3 us of 4 us). The stop bit at the end of the
// console's command is a short pulse too, so it reads as one more 1. A transaction ends
// when the line has stayed high for END_IDLE
//
// how it works:
//   1. each low pulse is timed; when the line goes high again the pulse is a bit, and
//      the bit goes into the transaction's shift register (MSB first)
//   2. the first 64 bits are kept: o_bytes holds the first eight bytes, byte 0 in the
//      top bits. o_bits says how many bits the transaction had (stop bits included,
//      saturating at 255)
//   3. at the end of a transaction o_done pulses for one clock; o_bytes and o_bits hold
//      still until the next transaction ends
// -----------------------------------------------------------------------------

module joybus_sniff #(
    parameter integer ONE_MAX_LOW = 50,       // a low pulse under 2 us is a 1
    parameter integer END_IDLE    = 1_750     // 70 us high: the transaction is over
)(
    input  wire        i_clk,
    input  wire        i_pad,               // the line, asynchronous

    output wire [63:0] o_bytes,             // the first eight bytes, byte 0 in [63:56]
    output wire [7:0]  o_bits,              // bits in the transaction, stop bits included
    output wire        o_done               // one clock: a transaction ended
);

localparam integer LOW_BITS  = $clog2(ONE_MAX_LOW + 1);
localparam integer HIGH_BITS = $clog2(END_IDLE + 2);       // it counts one past END_IDLE
localparam [LOW_BITS-1:0]  LOW_CLOCKS_MAX = {LOW_BITS{1'b1}};
localparam [HIGH_BITS-1:0] END_IDLE_COUNT = END_IDLE;
localparam [7:0]           BITS_MAX       = 8'd255;
localparam [7:0]           KEPT_BITS      = 8'd64;

// ---- the line in this clock domain
wire  line_high;
logic line_high_q = 1'b1;

// ---- the transaction
logic [LOW_BITS-1:0]  low_clocks  = '0;    // length of the current low pulse
logic [HIGH_BITS-1:0] high_clocks = '0;    // time the line has been high
logic [63:0]          shift       = 64'd0;
logic [7:0]           bit_count   = 8'd0;
logic [63:0]          bytes_r     = 64'd0;
logic [7:0]           bits_r      = 8'd0;
logic                 done_r      = 1'b0;

sync_level #(.STAGES(3), .INIT(1'b1)) u_pad_sync (
    .i_clk   (i_clk),
    .i_level (i_pad),
    .o_level (line_high)
);

wire pulse_end = line_high && !line_high_q;                 // a low pulse just ended
wire pulse_one = (low_clocks < ONE_MAX_LOW);                // ... and it was short
// the transaction's end: high for END_IDLE, with at least one bit in it
wire end_now   = (high_clocks == END_IDLE_COUNT) && (bit_count != 8'd0);

always_ff @(posedge i_clk) begin : sniff
    line_high_q <= line_high;
    done_r      <= 1'b0;

    // time the low pulse and the high time after it
    if (!line_high) begin
        high_clocks <= '0;
        if (line_high_q) begin
            low_clocks <= '0;                      // a low pulse begins
        end else if (low_clocks != LOW_CLOCKS_MAX) begin
            low_clocks <= low_clocks + 1'b1;
        end
    end else if (high_clocks != END_IDLE_COUNT + 1'b1) begin
        high_clocks <= high_clocks + 1'b1;
    end

    // a bit: the first 64 go into the shift register, MSB first
    if (pulse_end) begin
        if (bit_count < KEPT_BITS) begin
            shift <= {shift[62:0], pulse_one};
        end
        if (bit_count != BITS_MAX) begin
            bit_count <= bit_count + 8'd1;
        end
    end

    // the end of the transaction: the bits go out left-aligned, and the next one starts
    if (end_now) begin
        if (bit_count < KEPT_BITS) begin
            bytes_r <= shift << (KEPT_BITS - bit_count);
        end else begin
            bytes_r <= shift;
        end
        bits_r    <= bit_count;
        done_r    <= 1'b1;
        bit_count <= 8'd0;
        shift     <= 64'd0;
    end
end

assign o_bytes = bytes_r;
assign o_bits  = bits_r;
assign o_done  = done_r;

endmodule
