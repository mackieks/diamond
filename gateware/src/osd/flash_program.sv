// -----------------------------------------------------------------------------
// flash_program: programs four consecutive words (one settings record) into an erased
// part of a row of the user flash (FLASH608K)
//
// clock: i_clk is the 25 MHz oscillator
//
// latency: o_done is about 100 us after i_start
//
// the waveform (UG295; the times are in flash_timing.vh):
//   XADR with XE high, then PROG; Tnvs later NVSTR high
//   Tpgs later, for each word: YADR and DIN, then YE high for Tprog
//   PROG off; Tnvh later NVSTR off; Trcv later XE off
// Each step sets its pins and the wait before the next one. Each word may be programmed
// once per erase
// -----------------------------------------------------------------------------

module flash_program (
    input  wire        i_clk,
    input  wire        i_start,         // one clock: program the record
    input  wire [8:0]  i_xadr,          // its row
    input  wire [3:0]  i_record,        // its place in the row: words 4 * i_record + 0 .. 3
    output wire [1:0]  o_word_idx,      // the word we want ...
    input  wire [31:0] i_word,          // ... and that word
    output wire        o_done,          // one clock: programmed, and the flash is free again

    // ---- to the flash
    output wire [8:0]  o_xadr,
    output wire [5:0]  o_yadr,
    output wire [31:0] o_din,
    output wire        o_xe,
    output wire        o_ye,
    output wire        o_prog,
    output wire        o_nvstr
);

`include "flash_timing.vh"

typedef enum logic [3:0] {
    PG_IDLE,
    PG_PROG_ON,    // PROG, then Tnvs
    PG_NVSTR_ON,   // NVSTR, then Tpgs
    PG_WORD_ADDR,  // the word's address and data
    PG_WORD,       // YE for Tprog
    PG_WORD_END,   // YE off: the next word, or done with them
    PG_PROG_OFF,   // PROG off, then Tnvh
    PG_NVSTR_OFF,  // NVSTR off, then Trcv
    PG_END         // XE off
} program_state_t;

program_state_t program_state = PG_IDLE;
logic [22:0]    wait_cycles   = 23'd0;    // clocks before the next step
logic [1:0]     word_idx      = 2'd0;     // word within the record
logic [8:0]     xadr          = 9'd0;
logic [5:0]     yadr          = 6'd0;
logic [31:0]    din           = 32'd0;
logic           xe            = 1'b0;
logic           ye            = 1'b0;
logic           prog          = 1'b0;
logic           nvstr         = 1'b0;

wire waited = (wait_cycles == 23'd0);

always_ff @(posedge i_clk) begin : program_sequence
    if (!waited) begin
        wait_cycles <= wait_cycles - 23'd1;
    end else begin
        case (program_state)
            PG_IDLE: begin
                if (i_start) begin
                    xadr          <= i_xadr;
                    xe            <= 1'b1;
                    word_idx      <= 2'd0;
                    wait_cycles   <= T_SETUP;
                    program_state <= PG_PROG_ON;
                end
            end
            PG_PROG_ON: begin
                prog          <= 1'b1;
                wait_cycles   <= T_NVS;
                program_state <= PG_NVSTR_ON;
            end
            PG_NVSTR_ON: begin
                nvstr         <= 1'b1;
                wait_cycles   <= T_PGS;
                program_state <= PG_WORD_ADDR;
            end
            PG_WORD_ADDR: begin
                yadr          <= {i_record, word_idx};
                din           <= i_word;
                wait_cycles   <= T_SETUP;
                program_state <= PG_WORD;
            end
            PG_WORD: begin
                ye            <= 1'b1;
                wait_cycles   <= T_PROG;
                program_state <= PG_WORD_END;
            end
            PG_WORD_END: begin
                ye          <= 1'b0;
                wait_cycles <= T_SETUP;
                if (word_idx == 2'd3) begin
                    program_state <= PG_PROG_OFF;
                end else begin
                    word_idx      <= word_idx + 2'd1;
                    program_state <= PG_WORD_ADDR;
                end
            end
            PG_PROG_OFF: begin
                prog          <= 1'b0;
                wait_cycles   <= T_NVH;
                program_state <= PG_NVSTR_OFF;
            end
            PG_NVSTR_OFF: begin
                nvstr         <= 1'b0;
                wait_cycles   <= T_RCV;
                program_state <= PG_END;
            end
            default: begin
                // PG_END (and the values of program_state that aren't states)
                xe            <= 1'b0;
                program_state <= PG_IDLE;
            end
        endcase
    end
end

// ============================================================ outputs
assign o_word_idx = word_idx;
assign o_done     = (program_state == PG_END) && waited;    // combinational
assign o_xadr     = xadr;
assign o_yadr     = yadr;
assign o_din      = din;
assign o_xe       = xe;
assign o_ye       = ye;
assign o_prog     = prog;
assign o_nvstr    = nvstr;

endmodule
