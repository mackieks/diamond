// -----------------------------------------------------------------------------
// flash_erase: erases one page of the user flash (FLASH608K)
//
// clock: i_clk is the 25 MHz oscillator
//
// latency: o_done is about 110 ms after i_start (Terase)
//
// the waveform (UG295; the times are in flash_timing.vh):
//   XADR with XE high (any row of the page), then ERASE
//   Tnvs later NVSTR high, for Terase
//   ERASE off; Tnvh later NVSTR off; Trcv later XE off
// Each step sets its pins and the wait before the next one
// -----------------------------------------------------------------------------

module flash_erase (
    input  wire        i_clk,
    input  wire        i_start,         // one clock: erase the page of row i_xadr
    input  wire [8:0]  i_xadr,
    output wire        o_done,          // one clock: erased, and the flash is free again

    // ---- to the flash
    output wire [8:0]  o_xadr,
    output wire        o_xe,
    output wire        o_erase,
    output wire        o_nvstr
);

`include "flash_timing.vh"

typedef enum logic [2:0] {
    ER_IDLE,
    ER_ERASE_ON,   // ERASE, then Tnvs
    ER_NVSTR_ON,   // NVSTR, then Terase
    ER_ERASE_OFF,  // ERASE off, then Tnvh
    ER_NVSTR_OFF,  // NVSTR off, then Trcv
    ER_XE_OFF,     // XE off, then the address hold
    ER_END
} erase_state_t;

erase_state_t erase_state = ER_IDLE;
logic [22:0]  wait_cycles = 23'd0;    // clocks before the next step
logic [8:0]   xadr        = 9'd0;
logic         xe          = 1'b0;
logic         erase       = 1'b0;
logic         nvstr       = 1'b0;

wire waited = (wait_cycles == 23'd0);

always_ff @(posedge i_clk) begin : erase_sequence
    if (!waited) begin
        wait_cycles <= wait_cycles - 23'd1;
    end else begin
        case (erase_state)
            ER_IDLE: begin
                if (i_start) begin
                    xadr        <= i_xadr;
                    xe          <= 1'b1;
                    wait_cycles <= T_SETUP;
                    erase_state <= ER_ERASE_ON;
                end
            end
            ER_ERASE_ON: begin
                erase       <= 1'b1;
                wait_cycles <= T_NVS;
                erase_state <= ER_NVSTR_ON;
            end
            ER_NVSTR_ON: begin
                nvstr       <= 1'b1;
                wait_cycles <= T_ERASE;
                erase_state <= ER_ERASE_OFF;
            end
            ER_ERASE_OFF: begin
                erase       <= 1'b0;
                wait_cycles <= T_NVH;
                erase_state <= ER_NVSTR_OFF;
            end
            ER_NVSTR_OFF: begin
                nvstr       <= 1'b0;
                wait_cycles <= T_RCV;
                erase_state <= ER_XE_OFF;
            end
            ER_XE_OFF: begin
                xe          <= 1'b0;
                wait_cycles <= T_SETUP;
                erase_state <= ER_END;
            end
            default: begin
                // ER_END (and the one value of erase_state that isn't a state)
                erase_state <= ER_IDLE;
            end
        endcase
    end
end

// ============================================================ outputs
assign o_done  = (erase_state == ER_END) && waited;     // combinational
assign o_xadr  = xadr;
assign o_xe    = xe;
assign o_erase = erase;
assign o_nvstr = nvstr;

endmodule
