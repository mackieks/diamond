// -----------------------------------------------------------------------------
// raster_position: where the output raster is: the pixel within the line, the line
// within the frame, and a pulse at each frame and line start
//
// clock: i_clk is clk_lcd
//
// latency: o_x and o_y are valid with the pixel one clock after i_de (they count
// what has gone by); o_frame_start and o_line_start are combinational
// -----------------------------------------------------------------------------

module raster_position (
    input  wire        i_clk,
    input  wire        i_vs_n,
    input  wire        i_de,

    output wire [10:0] o_x,              // pixels since the DE line began
    output wire [9:0]  o_y,              // DE lines since the VSync
    output wire        o_frame_start,    // one clock, as VSync begins
    output wire        o_line_start      // one clock, with a line's first pixel
);

logic [10:0] pixel  = 11'd0;    // within the DE line
logic [9:0]  line   = 10'd0;    // within the frame
logic        de_q   = 1'b0;
logic        vs_n_q = 1'b1;

wire frame_start = !i_vs_n && vs_n_q;
wire line_end    = !i_de && de_q;

always_ff @(posedge i_clk) begin : position
    de_q   <= i_de;
    vs_n_q <= i_vs_n;
    if (i_de) begin
        pixel <= pixel + 11'd1;
    end else begin
        pixel <= 11'd0;
    end
    if (frame_start) begin
        line <= 10'd0;
    end else if (line_end) begin
        line <= line + 10'd1;
    end
end

assign o_x           = pixel;
assign o_y           = line;
assign o_frame_start = frame_start;
assign o_line_start  = i_de && !de_q;

endmodule
