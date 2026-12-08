// -----------------------------------------------------------------------------
// flash_read: reads one word of the user flash (FLASH608K)
//
// clock: i_clk is the 25 MHz oscillator
//
// latency: o_done is 3 clocks after i_start; the word is on the flash's DOUT in that
// clock. The next i_start may come the clock after o_done
//
// the waveform: XADR / YADR with XE and YE high, one clock of SE, the word on DOUT a
// clock later. XE and YE drop after every word (the Gowin model starts a read on their
// rising edge)
// -----------------------------------------------------------------------------

module flash_read (
    input  wire        i_clk,
    input  wire        i_start,         // one clock: read the word at i_xadr / i_yadr
    input  wire [8:0]  i_xadr,          // row
    input  wire [5:0]  i_yadr,          // word in the row
    output wire        o_done,          // one clock: DOUT is the word

    // ---- to the flash
    output wire [8:0]  o_xadr,
    output wire [5:0]  o_yadr,
    output wire        o_xe,
    output wire        o_ye,
    output wire        o_se
);

typedef enum logic [1:0] {
    RD_IDLE,
    RD_STROBE,      // SE up
    RD_STROBE_END,  // SE down
    RD_WORD         // DOUT is the word; XE and YE down
} read_state_t;

read_state_t read_state = RD_IDLE;
logic [8:0]  xadr       = 9'd0;
logic [5:0]  yadr       = 6'd0;
logic        xe         = 1'b0;
logic        ye         = 1'b0;
logic        se         = 1'b0;

always_ff @(posedge i_clk) begin : read_sequence
    case (read_state)
        RD_IDLE: begin
            if (i_start) begin
                xadr       <= i_xadr;
                yadr       <= i_yadr;
                xe         <= 1'b1;
                ye         <= 1'b1;
                read_state <= RD_STROBE;
            end
        end
        RD_STROBE: begin
            se         <= 1'b1;
            read_state <= RD_STROBE_END;
        end
        RD_STROBE_END: begin
            se         <= 1'b0;
            read_state <= RD_WORD;
        end
        default: begin
            // RD_WORD (and the values of read_state that aren't states)
            xe         <= 1'b0;
            ye         <= 1'b0;
            read_state <= RD_IDLE;
        end
    endcase
end

// ============================================================ outputs
assign o_done = (read_state == RD_WORD);        // combinational
assign o_xadr = xadr;
assign o_yadr = yadr;
assign o_xe   = xe;
assign o_ye   = ye;
assign o_se   = se;

endmodule
