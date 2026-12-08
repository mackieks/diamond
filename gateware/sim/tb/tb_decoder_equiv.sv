// -----------------------------------------------------------------------------
// tb_decoder_equiv: gc_decoder.sv against the decoder it was rewritten from
//
// The reference is GCVideo's gc_frontend.vhd with its line doubler off, turned into a
// Verilog netlist by GHDL (sim/run_decoder_equiv.sh does that). Both get the same VI bus,
// and every output of the two is compared on every VClock
//
//   +stim=<hex file> +len=<clocks>   one frame of stimulus, {CSel, VData} per clock
//                                    (sim/gen/make_stim.py), played +loops times
//   +random=<clocks>                 or a random bus: random bytes, CSel toggling every
//                                    1 to 5 clocks, with spells where it's stuck
//
// run: sim/run_decoder_equiv.sh
// -----------------------------------------------------------------------------
`timescale 1ns/1ps

module tb_decoder_equiv;

localparam integer STIM_MAX = 2_000_000;        // clocks of stimulus at most

// ---- clock: VClock, 54 MHz
logic vclk = 1'b0;
always #9.259 vclk = ~vclk;

// ---- the bus
logic [7:0] vdata = 8'h00;
logic       csel = 1'b0;

// ---- the new decoder
wire       new_ce, new_is_cb, new_de, new_hs, new_vs, new_field;
wire       new_progressive, new_30khz, new_pal;
wire [7:0] new_y, new_c, new_flags;

gc_decoder dut (
    .i_vclk           (vclk),
    .i_vdata          (vdata),
    .i_csel           (csel),
    .o_pix_ce         (new_ce),
    .o_pix_y          (new_y),
    .o_pix_c          (new_c),
    .o_pix_is_cb      (new_is_cb),
    .o_pix_de         (new_de),
    .o_pix_hs         (new_hs),
    .o_pix_vs         (new_vs),
    .o_pix_field      (new_field),
    .o_pix_flags      (new_flags),
    .o_is_progressive (new_progressive),
    .o_is_30khz       (new_30khz),
    .o_is_pal         (new_pal)
);

// ---- the reference: GCVideo's VHDL (GHDL --synth, EnableLinedoubler = false)
wire       ref_ce, ref_is_cb, ref_de, ref_hs, ref_vs;
wire       ref_progressive, ref_30khz, ref_pal;
wire [7:0] ref_y, ref_c;

gc_frontend u_ref (
    .VClock         (vclk),
    .VData          (vdata),
    .CSel           (csel),
    .pix_ce         (ref_ce),
    .pix_y          (ref_y),
    .pix_c          (ref_c),
    .pix_is_cb      (ref_is_cb),
    .pix_de         (ref_de),
    .pix_hsync      (ref_hs),
    .pix_vsync      (ref_vs),
    .is_progressive (ref_progressive),
    .is_30khz       (ref_30khz),
    .is_pal         (ref_pal)
);

// ---- stimulus
logic [8:0]    stim [0:STIM_MAX-1];
logic [1023:0] stim_file;
integer        len, loops, random_clocks, i, loop, pick;
integer        csel_run = 0;                    // clocks until CSel toggles next
integer        seed = 12345;

// ---- the comparison, on the falling edge: both have updated by then
integer clocks = 0, errors = 0, pixels = 0, active_pixels = 0, hs_edges = 0, vs_edges = 0;
logic   hs_q = 1'b0, vs_q = 1'b0;

wire [23:0] new_outputs = {new_ce, new_y, new_c, new_is_cb, new_de, new_hs, new_vs, new_progressive,
                           new_30khz, new_pal};
wire [23:0] ref_outputs = {ref_ce, ref_y, ref_c, ref_is_cb, ref_de, ref_hs, ref_vs, ref_progressive,
                           ref_30khz, ref_pal};

always @(negedge vclk) begin
    clocks = clocks + 1;
    if (new_outputs !== ref_outputs) begin
        if (errors < 10) begin
            $write("MISMATCH cycle %0d: new ce%b y%h c%h cb%b de%b hs%b vs%b p%b 30k%b pal%b", clocks,
                   new_ce, new_y, new_c, new_is_cb, new_de, new_hs, new_vs, new_progressive, new_30khz,
                   new_pal);
            $display(" | ref ce%b y%h c%h cb%b de%b hs%b vs%b p%b 30k%b pal%b",
                     ref_ce, ref_y, ref_c, ref_is_cb, ref_de, ref_hs, ref_vs, ref_progressive, ref_30khz,
                     ref_pal);
        end
        errors = errors + 1;
    end
    // what went past, so that a pass says how much was compared
    if (ref_ce) begin
        pixels = pixels + 1;
        if (ref_de) begin
            active_pixels = active_pixels + 1;
        end
        if (ref_hs && !hs_q) begin
            hs_edges = hs_edges + 1;
        end
        if (ref_vs && !vs_q) begin
            vs_edges = vs_edges + 1;
        end
        hs_q = ref_hs;
        vs_q = ref_vs;
    end
end

// ---- the test
initial begin
    if ($value$plusargs("random=%d", random_clocks)) begin
        // a random bus. Bytes lean towards 0x00 (blanking) so that the flag decoding gets
        // used; CSel holds for 1 to 5 clocks, now and then for much longer
        for (i = 0; i < random_clocks; i = i + 1) begin
            @(posedge vclk);
            #2;
            if (csel_run <= 0) begin
                csel = ~csel;
                pick = $urandom(seed) % 100;
                if (pick < 40) begin
                    csel_run = 2;
                end else if (pick < 70) begin
                    csel_run = 4;
                end else if (pick < 97) begin
                    csel_run = 1 + $urandom(seed) % 5;
                end else begin
                    csel_run = 20 + $urandom(seed) % 200;
                end
            end
            csel_run = csel_run - 1;
            pick = $urandom(seed) % 4;
            if (pick == 0) begin
                vdata = 8'h00;
            end else begin
                vdata = $urandom(seed);
            end
        end
    end else begin
        if (!$value$plusargs("stim=%s", stim_file)) begin
            $display("need +stim or +random");
            $finish;
        end
        if (!$value$plusargs("len=%d", len)) begin
            $display("need +len");
            $finish;
        end
        if (!$value$plusargs("loops=%d", loops)) begin
            loops = 2;
        end
        $readmemh(stim_file, stim, 0, len - 1);
        for (loop = 0; loop < loops; loop = loop + 1) begin
            for (i = 0; i < len; i = i + 1) begin
                @(posedge vclk);
                #2;
                {csel, vdata} = stim[i];
            end
        end
    end

    repeat (8) @(posedge vclk);
    $display("cycles %0d, pixels %0d (active %0d), HSync %0d, VSync %0d, mismatches %0d",
             clocks, pixels, active_pixels, hs_edges, vs_edges, errors);
    if (errors == 0 && pixels > 0) begin
        $display("RESULT: PASS");
    end else begin
        $display("RESULT: FAIL");
    end
    $finish;
end

endmodule
