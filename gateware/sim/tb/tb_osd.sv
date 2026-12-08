// -----------------------------------------------------------------------------
// tb_osd: the OSD on a made-up raster: osd_menu, osd_status and osd_render
//
// The raster is 640x480 with grey video. Controller events are applied between frames,
// and chosen frames are written to sim/work/osd/frames.txt as one character per pixel.
// sim/osd_check.py compares each with what the reference renderer (tools/osd_gen.py)
// draws for the same menu state
//
// the dump: "FRAME name", then 480 lines of 640 characters
//   .  video      0  backdrop      1  white      2  red      3  blue      ?  anything else
//
// run: sim/run_osd.sh
// -----------------------------------------------------------------------------
`timescale 1ns/1ps

module tb_osd;

`include "osd_defs.vh"

// ---- the raster: a line is 1000 clocks, a frame 525 lines
localparam [9:0]  LINE_CLOCKS  = 10'd1000;
localparam [9:0]  FRAME_LINES  = 10'd525;
localparam [9:0]  HSYNC_CLOCKS = 10'd20;
localparam [9:0]  VSYNC_LINES  = 10'd2;
localparam [9:0]  DE_H_FIRST   = 10'd180, DE_H_END = 10'd820;   // 640 pixels
localparam [9:0]  DE_V_FIRST   = 10'd23,  DE_V_END = 10'd503;   // 480 lines
localparam integer WIDTH       = 640;
// ---- its colours
localparam [23:0] VIDEO_GREY   = 24'h808080;
localparam [23:0] BACKDROP     = 24'h222222;    // that grey, dimmed by the OSD
localparam [23:0] WHITE = 24'hFFFFFF, RED = 24'hFF0000, BLUE = 24'h0094FF;

// ---- clock: the panel clock, 31.5 MHz
logic clk = 1'b0;
always #15.873 clk = ~clk;

// ============================================================ the raster
logic [9:0] h_count = 10'd0, v_count = 10'd0;

always @(posedge clk) begin
    if (h_count == LINE_CLOCKS - 10'd1) begin
        h_count <= 10'd0;
        v_count <= (v_count == FRAME_LINES - 10'd1) ? 10'd0 : v_count + 10'd1;
    end else begin
        h_count <= h_count + 10'd1;
    end
end

wire        hs_n = !(h_count < HSYNC_CLOCKS);
wire        vs_n = !(v_count < VSYNC_LINES);
wire        de   = (h_count >= DE_H_FIRST) && (h_count < DE_H_END) &&
                   (v_count >= DE_V_FIRST) && (v_count < DE_V_END);
wire [23:0] rgb  = VIDEO_GREY;

// one clock at the start of each frame
logic vs_n_q = 1'b1;
always @(posedge clk) begin
    vs_n_q <= vs_n;
end
wire frame = !vs_n && vs_n_q;

// ============================================================ the OSD under test
logic [3:0] event_code = 4'd0;
wire        idle_start, overrun;
wire [9:0]  layout_addr, layout_waddr, demo_addr;
wire [17:0] layout_data, layout_wdata;
wire        layout_we;
wire [15:0] glyph_data;
wire        menu_open, menu_grid, menu_confirm, overlay_on, save_req, panel_toggle;
wire [2:0]  menu_page, menu_row, grid_cell;
wire [63:0] setting_values;
wire [5:0]  scan_modes, scaling;
wire [3:0]  bright, contrast, saturation, gamma, scan_level;
wire        chroma_on;

osd_menu #(
    .DEMO (0)
) u_menu (
    .i_clk            (clk),
    .i_panel_type     (settings_pkg::PANEL_640_SPI),
    .i_frame          (frame),
    .i_idle_start     (idle_start),
    .i_showing        (1'b1),
    .i_event          (event_code),
    .i_auto_status    (1'b0),
    .o_demo_addr      (demo_addr),
    .i_demo_data      (glyph_data),
    .o_menu_open      (menu_open),
    .o_page           (menu_page),
    .o_row            (menu_row),
    .o_grid           (menu_grid),
    .o_grid_cell      (grid_cell),
    .o_confirm        (menu_confirm),
    .o_overlay_on     (overlay_on),
    .o_setting_values (setting_values),
    .o_scan_modes     (scan_modes),
    .o_scaling        (scaling),
    .o_panel_toggle   (panel_toggle),
    .o_bright         (bright),
    .o_chroma_on      (chroma_on),
    .o_contrast       (contrast),
    .o_saturation     (saturation),
    .o_gamma          (gamma),
    .o_scan_level     (scan_level),
    .o_save_req       (save_req),
    .o_ctrl_poll      (),
    .o_settings       (),
    .i_stored         (43'd0),
    .i_load_toggle    (1'b0)
);

// the Status page's input: NTSC 480p, 640 x 480, the output trailing by 26 lines
osd_status u_status (
    .i_clk                 (clk),
    .i_go                  (idle_start),
    .i_showing             (1'b1),
    .i_vclk_ok             (1'b1),
    .i_status_valid        (1'b1),
    .i_status_pal          (1'b0),
    .i_status_30khz        (1'b1),
    .i_status_interlaced   (1'b0),
    .i_status_cinematic    (1'b0),
    .i_status_lines        (10'd525),
    .i_status_prev_lines   (10'd525),
    .i_status_line_vclks   (12'd1716),
    .i_status_active       (10'd480),
    .i_status_de_width     (10'd640),
    .i_status_shown_lines  (10'd480),
    .i_status_margin_lines (10'd26),
    .i_status_out_width    (10'd640),
    .i_status_de_start     (10'd121),
    .i_status_first_line   (10'd36),
    .o_layout_addr         (layout_addr),
    .i_layout_data         (layout_data),
    .o_layout_we           (layout_we),
    .o_layout_waddr        (layout_waddr),
    .o_layout_wdata        (layout_wdata)
);

wire        out_hs_n, out_vs_n, out_de;
wire [23:0] out_rgb;

osd_render u_osd (
    .i_clk            (clk),
    .i_panel800       (1'b0),
    .i_hs_n           (hs_n),
    .i_vs_n           (vs_n),
    .i_de             (de),
    .i_rgb            (rgb),
    .o_hs_n           (out_hs_n),
    .o_vs_n           (out_vs_n),
    .o_de             (out_de),
    .o_rgb            (out_rgb),
    .i_menu_open      (menu_open),
    .i_page           (menu_page),
    .i_row            (menu_row),
    .i_grid           (menu_grid),
    .i_grid_cell      (grid_cell),
    .i_confirm        (menu_confirm),
    .i_overlay_on     (overlay_on),
    .i_setting_values (setting_values),
    .i_scan_modes     (scan_modes),
    .i_tests          (10'b1111111011),
    .o_idle_start     (idle_start),
    .i_status_addr    (layout_addr),
    .o_layout_data    (layout_data),
    .i_status_we      (layout_we),
    .i_status_waddr   (layout_waddr),
    .i_status_wdata   (layout_wdata),
    .i_demo_addr      (demo_addr),
    .o_glyph_data     (glyph_data),
    .i_init_clk       (clk),
    .i_init_addr      (8'd0),
    .o_init_data      (),
    .o_overrun        (overrun)
);

// ============================================================ capturing frames
integer     file;
logic [7:0] line [0:WIDTH-1];                   // one output line, as characters
integer     x, y;
logic       dumping = 1'b0, out_de_q = 1'b0, out_vs_n_q = 1'b1;

always @(posedge clk) begin
    out_de_q   <= out_de;
    out_vs_n_q <= out_vs_n;

    // a frame starts
    if (!out_vs_n && out_vs_n_q) begin
        y = 0;
        x = 0;
    end

    // a pixel
    if (out_de) begin
        if (dumping) begin
            if (out_rgb == VIDEO_GREY) begin
                line[x] = ".";
            end else if (out_rgb == BACKDROP) begin
                line[x] = "0";
            end else if (out_rgb == WHITE) begin
                line[x] = "1";
            end else if (out_rgb == RED) begin
                line[x] = "2";
            end else if (out_rgb == BLUE) begin
                line[x] = "3";
            end else begin
                line[x] = "?";
            end
        end
        x = x + 1;
    end

    // a line ends
    if (!out_de && out_de_q) begin
        if (dumping) begin
            for (x = 0; x < WIDTH; x = x + 1) begin
                $fwrite(file, "%s", line[x]);
            end
            $fwrite(file, "\n");
        end
        x = 0;
        y = y + 1;
    end
end

// ============================================================ tasks
task wait_frame;
    begin
        @(posedge clk);
        while (!frame) begin
            @(posedge clk);
        end
    end
endtask

// one controller event, and time for the menu to take it
task send(input [3:0] code);
    begin
        @(posedge clk);
        event_code <= code;
        @(posedge clk);
        event_code <= 4'd0;
        repeat (20) @(posedge clk);
    end
endtask

// dump the next whole frame (the output side starts 2 clocks after the raster)
task dump(input [8*24-1:0] name);
    begin
        wait_frame;
        $fwrite(file, "FRAME %0s\n", name);
        dumping = 1'b1;
        wait_frame;
        dumping = 1'b0;
    end
endtask

// ============================================================ the test
initial begin
    file = $fopen("sim/work/osd/frames.txt", "w");
    // three frames: the Status page's text gets written in the idle time
    wait_frame;
    wait_frame;
    wait_frame;
    dump("closed");

    send(EVENT_OPEN);
    dump("main");

    send(EVENT_DOWN);
    send(EVENT_A);
    dump("scaling0");

    send(EVENT_DOWN);
    send(EVENT_DOWN);
    send(EVENT_RIGHT);
    dump("scaling_palh_crop");

    send(EVENT_B);
    send(EVENT_DOWN);
    send(EVENT_A);
    dump("picture0");

    send(EVENT_DOWN);
    send(EVENT_DOWN);
    send(EVENT_DOWN);
    send(EVENT_DOWN);
    send(EVENT_DOWN);
    dump("picture_grid0");

    send(EVENT_RIGHT);
    send(EVENT_DOWN);
    send(EVENT_DOWN);
    send(EVENT_A);
    dump("picture_grid5_on");

    send(EVENT_DOWN);
    dump("picture_back");

    send(EVENT_B);
    send(EVENT_DOWN);
    send(EVENT_A);
    dump("options0");

    send(EVENT_DOWN);
    send(EVENT_LEFT);
    send(EVENT_LEFT);
    send(EVENT_DOWN);
    send(EVENT_DOWN);
    send(EVENT_DOWN);
    send(EVENT_RIGHT);
    send(EVENT_DOWN);
    send(EVENT_A);
    dump("options_reset_confirm");

    send(EVENT_B);
    send(EVENT_B);
    send(EVENT_UP);
    send(EVENT_UP);
    send(EVENT_UP);
    send(EVENT_A);
    dump("status");

    send(EVENT_BRIGHT_DN);
    dump("status_ovl");

    send(EVENT_CLOSE);
    dump("ovl_alone");

    $fclose(file);
    $display("END overrun %0d", overrun);
    $finish;
end

endmodule
