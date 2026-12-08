// -----------------------------------------------------------------------------
// osd_memory: the OSD's two memories, and who reads them when
//
// clocks: i_clk is clk_lcd. i_init_clk (the 25 MHz oscillator) only reads the layout
// RAM's second port, for the panel's init sequence
//
// latency: o_glyph_data and o_layout_data_early come one clock after their address,
// o_layout_data two clocks after (one more register, for timing)
//
// the memories (both written by tools/osd_gen.py into src/osd/gen/):
//   the glyph ROM, 1K x 16: glyph and icon columns (bit i = pixel row i), then the demo
//     script at DEMO_BASE
//   the layout RAM, 1K x 18, true dual port:
//     element lists (LIST_*), two words per element:
//       word 0 = row [8:0], height [13:9], kind [17:14]
//       word 1 = x [8:0], argument [17:9] (string, enum table, setting, icon ...)
//       a list ends with a word of kind END. A page's own list ends with kind FOOTER
//       instead: it goes on in the footer's list (LIST_FOOTER), which every page shares
//     strings at STRINGS_BASE, three 6-bit glyph ids per word, GLYPH_END ends a string;
//       the Status page's live strings are rewritten by osd_status in the idle time
//     enum tables at ENUM_TABLES_BASE: the setting's id, then one string address per value
//     the Verdana glyph index at VERDANA_INDEX_BASE: first column | width << 10
//     the panel init sequence at INIT_BASE (lcd_spi_init, through port B)
//     logo column masks at LOGO_BASE: dot rows [11:0], gap code [13:12]
//     the Status formatter program at FMT_BASE (osd_status)
//
// who reads: while a window's line is being drawn (i_render_busy) the addresses are
// osd_draw's. The rest of the time the layout RAM is osd_status's, to read and to write,
// and in the osddemo build (DEMO = 1) the glyph ROM is the demo script's
// -----------------------------------------------------------------------------

module osd_memory #(
    parameter DEMO = 0                      // 1: the demo script reads the glyph ROM too
)(
    input  wire        i_clk,

    // ---- osd_draw, while it draws
    input  wire        i_render_busy,
    input  wire [9:0]  i_draw_glyph_addr,
    input  wire [9:0]  i_draw_layout_addr,

    // ---- osd_status and the demo script, while it doesn't
    input  wire [9:0]  i_status_addr,
    input  wire        i_status_we,
    input  wire [9:0]  i_status_waddr,
    input  wire [17:0] i_status_wdata,
    input  wire [9:0]  i_demo_addr,

    // ---- the data, to all of them
    output wire [15:0] o_glyph_data,
    output wire [17:0] o_layout_data_early,
    output wire [17:0] o_layout_data,

    // ---- the layout RAM's second port: the NV3052C init sequence (i_init_clk)
    input  wire        i_init_clk,
    input  wire [7:0]  i_init_addr,         // word within the init region
    output wire [17:0] o_init_data
);

`include "osd_defs.vh"

// ============================================================ declarations
logic [15:0] glyph_rom [0:1023];
logic [17:0] layout_ram [0:1023];
logic [15:0] glyph_data        = 16'd0;
logic [17:0] layout_data_early = 18'd0;    // the layout RAM's output register ...
logic [17:0] layout_data       = 18'd0;    // ... and one more, for timing
logic [17:0] init_data         = 18'd0;

initial begin
`include "osd_glyph_rom.vh"
`include "osd_layout_ram.vh"
end

// ============================================================ the glyph ROM
wire [9:0] glyph_rom_addr;
generate
    if (DEMO) begin : g_demo
        assign glyph_rom_addr = i_render_busy ? i_draw_glyph_addr : i_demo_addr;
    end else begin : g_no_demo
        assign glyph_rom_addr = i_draw_glyph_addr;
    end
endgenerate

always_ff @(posedge i_clk) begin : glyph_rom_read
    glyph_data <= glyph_rom[glyph_rom_addr];
end

// ============================================================ the layout RAM
// port A (clk_lcd): osd_draw reads, or osd_status reads and writes in the idle time.
// Normal write mode: the output holds during a write
wire [9:0] layout_ram_addr  = i_render_busy ? i_draw_layout_addr : i_status_addr;
wire [9:0] layout_port_addr = i_status_we ? i_status_waddr : layout_ram_addr;

// (a plain "always": the RAM also gets its contents from the "initial" above, and an
// always_ff may be the only thing that writes its variables)
always @(posedge i_clk) begin : layout_ram_port_a
    if (i_status_we) begin
        layout_ram[layout_port_addr] <= i_status_wdata;
    end else begin
        layout_data_early <= layout_ram[layout_port_addr];
    end
    layout_data <= layout_data_early;
end

// port B (init_clk): the panel's init sequence
always_ff @(posedge i_init_clk) begin : layout_ram_port_b
    init_data <= layout_ram[INIT_BASE + i_init_addr];
end

// ============================================================ outputs
assign o_glyph_data        = glyph_data;
assign o_layout_data_early = layout_data_early;
assign o_layout_data       = layout_data;
assign o_init_data         = init_data;

endmodule
