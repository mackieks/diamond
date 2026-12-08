// -----------------------------------------------------------------------------
// gc_decoder: GameCube / Wii digital video port decoder
//
// a cycle-exact rewrite of GCVideo Lite's gcdv_decoder.vhd plus the output
// register that follows it in a GCVideo front end (line doubler bypassed).
// sim/run_decoder_equiv.sh checks it against the VHDL, cycle by cycle
//
// Original VHDL: GCVideo Lite HDL Version 1.1
// Copyright (C) 2014-2015, Ingo Korb <ingo@akana.de>
// All rights reserved.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are met:
//
// 1. Redistributions of source code must retain the above copyright notice,
//    this list of conditions and the following disclaimer.
// 2. Redistributions in binary form must reproduce the above copyright notice,
//    this list of conditions and the following disclaimer in the documentation
//    and/or other materials provided with the distribution.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
// AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
// IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
// ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE
// LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
// CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
// SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
// INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
// CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
// ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF
// THE POSSIBILITY OF SUCH DAMAGE.
//
// the bus: one byte per VClock cycle on VData. CSel toggles with every pixel;
// the byte right after a CSel edge is Y, the following one(s) Cb (CSel low)
// or Cr (CSel high). A Y of 0x00 marks blanking: the next byte is then a
// flag byte instead of colour:
//   bit 0 progressive, 1 PAL, 4 HSync (active low), 5 VSync (active low),
//   6 field (odd/even), 7 CSync (active low)
// 30 kHz modes: CSel toggles every 2 cycles (Y C Y C ...). 15 kHz modes at
// VClock 54 MHz: every 4 cycles (Y Y C C ...); the colour byte is taken once
//
// the pipeline (all on the rising VClock edge, vdata/csel already captured in
// the I/O blocks by vi_input_capture.sv): two input registers, the decode
// stage, the output stage of the VHDL decoder, then the gc_frontend output
// register. Outputs are stable between o_pix_ce pulses
// -----------------------------------------------------------------------------

module gc_decoder (
    // captured bus (VClock, vi_input_capture)
    input  wire       i_vclk,
    input  wire [7:0] i_vdata,
    input  wire       i_csel,

    // pixel stream, valid when o_pix_ce
    output wire       o_pix_ce,
    output wire [7:0] o_pix_y,
    output wire [7:0] o_pix_c,          // Cb when o_pix_is_cb, else Cr
    output wire       o_pix_is_cb,
    output wire       o_pix_de,         // active video (not blanking)
    output wire       o_pix_hs,         // active high
    output wire       o_pix_vs,         // active high
    output wire       o_pix_field,      // flag bit 6, latched like the syncs
    output wire [7:0] o_pix_flags,      // the raw flag byte, latched like the syncs

    // mode flags (not pixel exact)
    output wire       o_is_progressive,
    output wire       o_is_30khz,
    output wire       o_is_pal
);

// ---------------------------------------------------------------- outputs
// the VHDL's output registers, under their VHDL-side names
logic       pix_ce         = 1'b0;
logic [7:0] pix_y          = 8'd0;
logic [7:0] pix_c          = 8'd0;
logic       pix_is_cb      = 1'b0;
logic       pix_de         = 1'b0;
logic       pix_hs         = 1'b0;
logic       pix_vs         = 1'b0;
logic       pix_field      = 1'b0;
logic [7:0] pix_flags      = 8'd0;
logic       is_progressive = 1'b0;
logic       is_30khz       = 1'b0;
logic       is_pal         = 1'b0;

// ---------------------------------------------------------------- input regs
logic [7:0] vd2     = 8'd0;
logic [7:0] vd      = 8'd0;
logic       cs2     = 1'b0;
logic       cs      = 1'b0;
logic       cs_prev = 1'b0;

// ---------------------------------------------------------------- decode
logic [7:0] cur_y     = 8'd0;
logic [7:0] cur_cb    = 8'd0;
logic [7:0] cur_cr    = 8'd0;
logic [7:0] cur_flags = 8'd0;
logic       in_blank  = 1'b0;
logic       in_30k    = 1'b0;
logic [1:0] mcnt      = 2'd0;    // cycles since the CSel edge (wraps, as the VHDL synthesises)

// ---------------------------------------------------------------- decoder outputs
logic       d_ce    = 1'b0;
logic       d_blank = 1'b0;
logic       d_hs    = 1'b0;
logic       d_vs    = 1'b0;
logic       d_field = 1'b0;
logic       d_prog  = 1'b0;
logic       d_pal   = 1'b0;
logic       d_30k   = 1'b0;
logic [7:0] d_y     = 8'd0;
logic [7:0] d_cb    = 8'd0;
logic [7:0] d_cr    = 8'd0;
logic [7:0] d_flags = 8'd0;
logic       d_is_cb = 1'b0;

wire edge_cs = (cs_prev != cs);

always_ff @(posedge i_vclk) begin : decode
    vd2     <= i_vdata;
    cs2     <= i_csel;
    vd      <= vd2;
    cs      <= cs2;
    cs_prev <= cs;

    if (edge_cs) begin
        // first byte after a CSel edge: Y (0x00 = blanking, flags follow)
        cur_y    <= vd;
        in_blank <= (vd == 8'h00);
        mcnt     <= 2'd0;
        in_30k   <= (mcnt < 2'd2);
    end
    else begin
        mcnt <= mcnt + 2'd1;
        // colour / flag byte: every cycle in 30 kHz modes, once in 15 kHz
        if (in_30k || mcnt == 2'd1) begin
            if (in_blank)  cur_flags <= vd;
            else if (!cs)  cur_cb    <= vd;
            else           cur_cr    <= vd;
        end
    end

    if (edge_cs) begin
        d_ce    <= 1'b1;
        d_blank <= in_blank;
        d_hs    <= !cur_flags[4];
        d_vs    <= !cur_flags[5];
        d_prog  <= cur_flags[0];
        d_pal   <= cur_flags[1];
        d_field <= cur_flags[6];
        d_flags <= cur_flags;
        if (in_blank)
            d_y <= 8'h10;           // Cb / Cr keep their last values
        else begin
            d_y  <= cur_y;
            d_cb <= cur_cb;
            d_cr <= cur_cr;
        end
        d_is_cb <= !cs_prev;
        d_30k   <= in_30k;
    end
    else
        d_ce <= 1'b0;

    // ---- output register (gc_frontend) ----
    pix_ce <= d_ce;
    if (d_ce) begin
        pix_y     <= d_y;
        pix_c     <= d_is_cb ? d_cb : d_cr;
        pix_is_cb <= d_is_cb;
        pix_de    <= !d_blank;
        pix_hs    <= d_hs;
        pix_vs    <= d_vs;
        pix_field <= d_field;
        pix_flags <= d_flags;
    end
    is_progressive <= d_prog;
    is_30khz       <= d_30k;
    is_pal         <= d_pal;
end

assign o_pix_ce          = pix_ce;
assign o_pix_y           = pix_y;
assign o_pix_c           = pix_c;
assign o_pix_is_cb       = pix_is_cb;
assign o_pix_de          = pix_de;
assign o_pix_hs          = pix_hs;
assign o_pix_vs          = pix_vs;
assign o_pix_field       = pix_field;
assign o_pix_flags       = pix_flags;
assign o_is_progressive  = is_progressive;
assign o_is_30khz        = is_30khz;
assign o_is_pal          = is_pal;

endmodule
