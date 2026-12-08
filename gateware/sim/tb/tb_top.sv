// -----------------------------------------------------------------------------
// tb_top: the whole design (lcd_top) as the board sees it, pins to pins
//
// lcd_top runs with SIM = 1: models stand in for the oscillator, the PLL and the output
// registers; the input delay and DDR cells are Gowin's own models. The VI bus on the pins
// comes from a raster script made from a hardware capture
//
// what it checks (sim/run_top.sh and sim/run_novclk.sh read the log):
//   the pins stay quiet until the PLL has locked and the panel is initialised
//   the panel's SPI init: how many words, and the registers that set its mode
//   the frames as the panel sees them, sampled on the falling edge of DOTCLK
//   the LEDs, and KEY switching the panel type (640 -> 800 -> 640)
//
// log lines:
//   PFRM   every frame at the pins        STATE  the design's state at a point of the test
//   UND    an underrun, with its cause    SRC    the clock source changed
//   END    the closing counts
//
//   +SCRIPT=<script.txt>   the raster script (every mode)
//   (none)        the default test: KEY and the OSD's Panel row switch the panel type
//   +SHORT        ... its first part only: locked and showing on the 640 panel
//   +ROWS         ... with the top lines of each frame as runs of colour (ROW lines)
//   +NOVCLK       no VClock at power-on, then VClock starts
//   +VCLKLOSS     video shown, then VClock stops
//   +VCLKNOISE    ... and the dead VClock pin sees bursts of chatter
//   +VCLKCOUPLE   ... or a 25 MHz clock coupled onto it
//   +BOTTOM       the last 40 lines of each frame and their line mapping (BOT, MAP lines)
//
// The bench reads registers inside the design by their path (dut.u_out_ctrl.u_mapper and
// so on) where no pin shows what it needs
//
// The tests are written for the default panel as shipped, 640x480 (SPI): the init's word
// counts and the order of the panel switches follow from it. With another
// settings_pkg::DEFAULT_PANEL the scripts' checks don't apply
//
// run: sim/run_top.sh, sim/run_novclk.sh
// -----------------------------------------------------------------------------
`timescale 1ns/1ps

module tb_top;

localparam integer NEVER = 99999;               // start value for a running minimum
// the panel samples a line's pixels this many DOTCLKs after HSync starts (640 of them)
localparam integer SAMPLE_FIRST = 180, SAMPLE_END = 820;
localparam integer FIRST_ACTIVE_LINE = 23;      // of the raster (lcd_top's VA)

// Gowin's primitives want a global set / reset
GSR GSR (.GSRI(1'b1));

// ============================================================ the pins
// ---- VClock, which the tests can stop
logic vclk_running = 1'b1, vclk = 1'b0;
always #9.268 vclk = vclk_running ? ~vclk : 1'b0;

// ---- the VI bus: the generator drives the pins on the VClock it sees
wire [7:0]  vdata;
wire        csel, script_done;
wire [15:0] script_field;

vi_script_gen u_script (
    .i_vclk  (vclk),
    .o_vdata (vdata),
    .o_csel  (csel),
    .o_done  (script_done),
    .o_field (script_field)
);

logic       key = 1'b1;                         // active low
wire        ran_led, led_75, led_76;
wire        lcd_hs, lcd_vs, lcd_de, lcd_dotclk;
wire [7:0]  lcd_r, lcd_g, lcd_b;
wire        spi_res, spi_cs, spi_clk, spi_di;

lcd_top #(
    .SIM (1)
) dut (
    .VClock     (vclk),
    .VData      (vdata),
    .CSel       (csel),
    .KEY        (key),
    .RAN_LED    (ran_led),
    .LED_75     (led_75),
    .LED_76     (led_76),
    .LCD_HS     (lcd_hs),
    .LCD_VS     (lcd_vs),
    .LCD_DE     (lcd_de),
    .LCD_DOTCLK (lcd_dotclk),
    .LCD_R      (lcd_r),
    .LCD_G      (lcd_g),
    .LCD_B      (lcd_b),
    .spi_res    (spi_res),
    .spi_cs     (spi_cs),
    .spi_clk    (spi_clk),
    .spi_di     (spi_di)
);

wire [23:0] lcd_rgb = {lcd_r, lcd_g, lcd_b};

// ============================================================ options
logic rows_on = 1'b0, short_run = 1'b0, bottom_on = 1'b0;
logic no_vclock = 1'b0, vclk_loss = 1'b0, vclk_noise = 1'b0, vclk_couple = 1'b0;

// ============================================================ the panel's SPI
// ---- words (the periods CS is low) and resets
integer spi_words = 0, spi_resets = 0;
// ---- the words themselves: 9 bits, the data / command bit first, taken on the rising
// edge of the SPI clock
logic [8:0]  spi_shift = 9'd0;
integer      spi_bits = 0;
integer      spi_data_index = 0;                // data bytes since the last command
logic [7:0]  spi_command = 8'h00;
logic [7:0]  spi_page = 8'hFF;                  // the byte written to FFh after 30h, 52h
logic [15:0] spi_ff_bytes = 16'h0000;           // the last two bytes written to FFh
// ---- what the panel received: page 1's RGB interface registers 0x23 .. 0x27, and page
// 0's MADCTL (0x0A plain, 0x09 turned by 180 degrees)
logic [7:0]  page1_regs [0:4];
logic [7:0]  madctl = 8'h00;

initial begin
    page1_regs[0] = 0;
    page1_regs[1] = 0;
    page1_regs[2] = 0;
    page1_regs[3] = 0;
    page1_regs[4] = 0;
end

always @(negedge spi_cs) begin
    spi_words = spi_words + 1;
    spi_bits  = 0;
end

always @(negedge spi_res) begin
    spi_resets = spi_resets + 1;
end

always @(posedge spi_clk) begin
    if (!spi_cs) begin
        spi_shift = {spi_shift[7:0], spi_di};
        spi_bits  = spi_bits + 1;
    end
end

always @(posedge spi_cs) begin
    if (spi_bits == 9) begin
        if (!spi_shift[8]) begin
            // a command
            spi_command    = spi_shift[7:0];
            spi_data_index = 0;
        end else begin
            // a data byte
            if (spi_command == 8'hFF) begin
                if (spi_ff_bytes == 16'h3052) begin
                    spi_page = spi_shift[7:0];
                end
                spi_ff_bytes = {spi_ff_bytes[7:0], spi_shift[7:0]};
            end
            if (spi_page == 8'h01 && spi_data_index == 0 &&
                spi_command >= 8'h23 && spi_command <= 8'h27) begin
                page1_regs[spi_command - 8'h23] = spi_shift[7:0];
            end
            if (spi_page == 8'h00 && spi_data_index == 0 && spi_command == 8'h36) begin
                madctl = spi_shift[7:0];
            end
            spi_data_index = spi_data_index + 1;
        end
    end
end

// ============================================================ quiet until enabled
// a DOTCLK or DE edge before the 640 panel's init is done is an error
integer early_edges = 0;

always @(posedge lcd_dotclk) begin
    if (!dut.u_panel_init.done_r && !dut.panel800) begin
        early_edges = early_edges + 1;
    end
end

always @(posedge lcd_de) begin
    if (!dut.u_panel_init.done_r && !dut.panel800) begin
        early_edges = early_edges + 1;
    end
end

// ============================================================ the panel's view
// everything here is taken on the falling edge of DOTCLK, as the panel does
// ---- this frame
integer dot_clocks = 0;                         // DOTCLKs since the start
integer frame_number = 0;
integer de_pixels = 0, de_lines = 0, nonblack = 0;
integer width_min = NEVER, width_max = 0;       // DE pixels per line
integer line_min = NEVER, line_max = 0;         // DOTCLKs per line, HSync to HSync
integer frame_lines = 0;                        // lines in the frame before
integer early_nonblack = 0;                     // lit pixels in the sample window before DE
// ---- sync to DE
integer hs_time = 0, hs_time_before = 0;
integer hs_to_de_min = NEVER, hs_to_de_max = 0;
integer lines_since_vs = 0, vs_to_de_lines = -1;
logic   de_q = 1'b0, vs_q = 1'b1, hs_q = 1'b1;
// ---- +ROWS: one line as runs of colour
logic [23:0] run_colour = 24'd0;
integer      run_length = 0;
string       runs = "";

// ---- worked out in the block below, after it has updated the counters they read
logic in_sample_window, row_wanted;

always @(negedge lcd_dotclk) begin
    dot_clocks = dot_clocks + 1;

    // an HSync starts: the line's length, in DOTCLKs
    if (!lcd_hs && hs_q) begin
        if (hs_time_before != 0 && dot_clocks - hs_time_before < line_min) begin
            line_min = dot_clocks - hs_time_before;
        end
        if (hs_time_before != 0 && dot_clocks - hs_time_before > line_max) begin
            line_max = dot_clocks - hs_time_before;
        end
        hs_time_before = dot_clocks;
        hs_time        = dot_clocks;
        lines_since_vs = lines_since_vs + 1;
    end

    // lit pixels where the panel samples, on the lines before the first DE line
    in_sample_window = (dot_clocks - hs_time >= SAMPLE_FIRST) && (dot_clocks - hs_time < SAMPLE_END);
    if (!lcd_de && de_lines == 0 && in_sample_window && lcd_rgb != 24'd0) begin
        early_nonblack = early_nonblack + 1;
    end

    if (!lcd_vs && vs_q) begin
        frame_lines    = lines_since_vs;
        lines_since_vs = 0;
    end

    // +ROWS: the sample window of this line as runs, like "16xffff00 16x00ffff 608x000000",
    // for the lines up to the second DE line and one in the middle
    row_wanted = rows_on && dut.showing &&
                 (lines_since_vs <= 26 || lines_since_vs == FIRST_ACTIVE_LINE + 215) &&
                 !(lines_since_vs == 0 && !lcd_vs);
    if (row_wanted) begin
        if (dot_clocks - hs_time == SAMPLE_FIRST) begin
            run_colour = lcd_rgb;
            run_length = 0;
            runs       = "";
        end
        if (in_sample_window) begin
            if (lcd_rgb != run_colour) begin
                runs       = {runs, $sformatf(" %0dx%06x", run_length, run_colour)};
                run_colour = lcd_rgb;
                run_length = 0;
            end
            run_length = run_length + 1;
            if (dot_clocks - hs_time == SAMPLE_END - 1) begin
                $display("ROW frame %0d line %0d de %0d:%s %0dx%06x", frame_number, lines_since_vs,
                         lcd_de, runs, run_length, run_colour);
            end
        end
    end

    // a DE line starts
    if (lcd_de && !de_q) begin
        if (dot_clocks - hs_time < hs_to_de_min) begin
            hs_to_de_min = dot_clocks - hs_time;
        end
        if (dot_clocks - hs_time > hs_to_de_max) begin
            hs_to_de_max = dot_clocks - hs_time;
        end
        if (de_lines == 0) begin
            vs_to_de_lines = lines_since_vs;
        end
    end
    hs_q <= lcd_hs;

    if (lcd_de) begin
        de_pixels = de_pixels + 1;
        if (lcd_rgb != 24'd0) begin
            nonblack = nonblack + 1;
        end
    end else if (de_q) begin
        // a DE line ended
        de_lines = de_lines + 1;
        if (de_pixels < width_min) begin
            width_min = de_pixels;
        end
        if (de_pixels > width_max) begin
            width_max = de_pixels;
        end
        de_pixels = 0;
    end

    // a VSync starts: the frame's line, and start over
    if (!lcd_vs && vs_q) begin
        $write("PFRM t=%0t lines %0d width %0d-%0d nonblack %0d panel800 %0d showing %0d leds %b%b%b",
               $time, de_lines, width_min, width_max, nonblack, dut.panel800, dut.showing, ran_led,
               led_75, led_76);
        $display(" hs2de %0d-%0d vs2de %0d vtot %0d llen %0d-%0d pre_nb %0d",
                 hs_to_de_min, hs_to_de_max, vs_to_de_lines, frame_lines, line_min, line_max,
                 early_nonblack);
        de_lines       = 0;
        width_min      = NEVER;
        width_max      = 0;
        nonblack       = 0;
        hs_to_de_min   = NEVER;
        hs_to_de_max   = 0;
        vs_to_de_lines = -1;
        line_min       = NEVER;
        line_max       = 0;
        early_nonblack = 0;
        frame_number   = frame_number + 1;
    end
    de_q <= lcd_de;
    vs_q <= lcd_vs;
end

// ============================================================ underruns
// the first 40, each with the line and the cause (und: the line is still to come; ovr:
// its slot was used again)
integer      underruns_shown = 0;
logic [15:0] underruns_q = 16'd0;

always @(posedge dut.clk) begin
    if (dut.underruns != underruns_q && underruns_shown < 40) begin
        underruns_shown = underruns_shown + 1;
        $write("UND t=%0t panel800 %0d v %0d und %0d ovr %0d j %0d v0 %0d v1 %0d",
               $time, dut.panel800, dut.u_out_ctrl.u_raster.v_count,
               dut.u_out_ctrl.u_mapper.writer_behind, dut.u_out_ctrl.u_mapper.writer_lapped,
               dut.u_out_ctrl.u_mapper.store_line,
               dut.u_out_ctrl.u_mapper.top_stored, dut.u_out_ctrl.u_mapper.bottom_stored);
        $display(" e_cur %0d e_written %0d l_written %0d e_first %0d",
                 dut.u_out_ctrl.u_mapper.shown_is_live, dut.u_out_ctrl.u_mapper.shown_written,
                 dut.u_out_ctrl.live.written, dut.u_out_ctrl.u_mapper.shown_first);
    end
    underruns_q <= dut.underruns;
end

// ============================================================ the clock source
always @(posedge dut.use_osc or negedge dut.use_osc) begin
    $display("SRC t=%0t src_osc %0d", $time, dut.use_osc);
end

// ============================================================ +BOTTOM
// per showing frame, the last 40 DE lines as the panel samples them (lit pixels and a
// checksum), and out_ctrl's mapping for each (the 572-line 576i bottom flicker)
integer bottom_nonblack = 0, bottom_sum = 0;

always @(negedge lcd_dotclk) begin
    if (bottom_on && dut.showing) begin
        if (lcd_de) begin
            if (lcd_rgb != 24'd0) begin
                bottom_nonblack = bottom_nonblack + 1;
            end
            bottom_sum = (bottom_sum * 31 + lcd_r + lcd_g * 3 + lcd_b * 7) % 1000003;
        end else if (de_q) begin
            if (de_lines >= 440) begin
                $display("BOT frame %0d line %0d nonblack %0d sum %0d", frame_number, de_lines,
                         bottom_nonblack, bottom_sum);
            end
            bottom_nonblack = 0;
            bottom_sum      = 0;
        end
    end
end

always @(posedge dut.u_out_ctrl.u_mapper.scaler_go_r) begin
    if (bottom_on && dut.u_out_ctrl.u_raster.v_count >= FIRST_ACTIVE_LINE + 440) begin
        // after this clock's updates: the line's black flag is set with its go
        #1;
        $write("MAP frame %0d line %0d black %0d j %0d wv %0d v0 %0d v1 %0d",
               frame_number, dut.u_out_ctrl.u_raster.v_count - FIRST_ACTIVE_LINE,
               dut.u_out_ctrl.u_mapper.scaler_black_r, dut.u_out_ctrl.u_mapper.store_line,
               dut.u_out_ctrl.u_mapper.weight, dut.u_out_ctrl.u_mapper.top_stored,
               dut.u_out_ctrl.u_mapper.bottom_stored);
        $display(" cur %0d prev %0d und %0d ok %0d",
                 dut.u_out_ctrl.u_mapper.shown_is_live, dut.u_out_ctrl.u_mapper.shown_is_prev,
                 dut.u_out_ctrl.u_mapper.writer_behind, dut.u_out_ctrl.u_mapper.shown_ok);
    end
end

// ============================================================ flash saves
// a KEY switch is saved to the user flash: count the requests
integer flash_saves = 0;

always @(posedge dut.osc) begin
    if (dut.flash_save) begin
        flash_saves = flash_saves + 1;
    end
end

// ============================================================ tasks
task show_state(input [8*40-1:0] what);
    begin
        $display("STATE t=%0t spi_words %0d resets %0d panel800 %0d pvar %0d showing %0d r36 %02x (%0s)",
                 $time, spi_words, spi_resets, dut.panel800, dut.panel_variant, dut.showing, madctl,
                 what);
    end
endtask

// hold KEY for so many ms, then give the design 100 ms
task key_hold(input integer ms, input [8*40-1:0] what);
    begin
        key = 1'b0;
        #(ms * 1_000_000);
        key = 1'b1;
        #100_000_000;
        show_state(what);
    end
endtask

// one controller event for the menu (EVENT_* of osd_defs.vh: OPEN 1, DOWN 4, LEFT 5,
// RIGHT 6, A 7), put straight onto the menu's input
task menu_event(input [3:0] code);
    begin
        @(negedge dut.clk);
        force dut.u_menu.i_event = code;
        @(negedge dut.clk);
        release dut.u_menu.i_event;
        #2_000_000;
    end
endtask

// ---- the default test. KEY short: 800x480 <-> 640x480 (no SPI init), never an SPI init.
// KEY held 2 s (5 ms here): 640x480 with SPI init. The OSD's Panel row browses with LEFT
// and RIGHT and applies with A only: scrolling past a type sends nothing
task default_test;
    begin
        // about 9 fields: locked and showing on the 640 panel
        #150_000_000;
        $write("STATE t=%0t spi_words %0d resets %0d init_done %0d early %0d showing %0d",
               $time, spi_words, spi_resets, dut.u_panel_init.done_r, early_edges, dut.showing);
        $display(" p1regs %02x%02x%02x%02x%02x r36 %02x panel800 %0d pvar %0d",
                 page1_regs[0], page1_regs[1], page1_regs[2], page1_regs[3], page1_regs[4], madctl,
                 dut.panel800, dut.panel_variant);
        if (short_run) begin
            #40_000_000;
            $finish;
        end

        key_hold(2, "KEY short: 640 no SPI");
        key_hold(2, "KEY short: 800");

        // open the menu and go to Options
        menu_event(4'd1);
        menu_event(4'd4);
        menu_event(4'd4);
        menu_event(4'd4);
        menu_event(4'd7);
        // browse to 640 SPI, then to 640 no SPI: nothing is sent
        menu_event(4'd6);
        menu_event(4'd6);
        #20_000_000;
        show_state("menu: browsed past 640 SPI");
        // A: apply 640 no SPI
        menu_event(4'd7);
        #100_000_000;
        show_state("menu: A -> 640 no SPI");
        // on to 640 turned by 180, and A
        menu_event(4'd6);
        menu_event(4'd7);
        #100_000_000;
        show_state("menu: A -> 640 SPI 180");

        key_hold(8, "KEY held: 640 SPI");
        $display("END early %0d underruns %0d fl_saves %0d", early_edges, dut.underruns, flash_saves);
        $finish;
    end
endtask

// ---- +NOVCLK: no VClock at power-on. The raster runs from the oscillator and the OSD
// opens on Status after the (shortened) 10 s; then VClock starts, the design goes back to
// the PLL and shows video
task no_vclock_test;
    begin
        #30_000_000;
        $write("NOV t=%0t src_osc %0d open %0d page %0d valid %0d tests %b showing %0d spi_words %0d",
               $time, dut.use_osc, dut.menu_open, dut.menu_page, dut.u_status.u_values.held_valid,
               dut.selftest_results_lcd, dut.showing, spi_words);
        $display(" p1regs %02x%02x%02x%02x%02x",
                 page1_regs[0], page1_regs[1], page1_regs[2], page1_regs[3], page1_regs[4]);
        vclk_running = 1'b1;
        #200_000_000;
        $display("NOV2 t=%0t src_osc %0d open %0d page %0d valid %0d showing %0d", $time, dut.use_osc,
                 dut.menu_open, dut.menu_page, dut.u_status.u_values.held_valid, dut.showing);
        $display("END early %0d underruns %0d overrun %0d", early_edges, dut.underruns, dut.osd_overrun);
        $finish;
    end
endtask

// ---- +VCLKLOSS: video shown, then VClock stops. The raster should move to the
// oscillator and the OSD open on Status after the (shortened) 10 s
task vclk_loss_test;
    begin
        #150_000_000;
        $display("LOSS0 t=%0t src_osc %0d open %0d page %0d showing %0d", $time, dut.use_osc,
                 dut.menu_open, dut.menu_page, dut.showing);
        vclk_running = 1'b0;
        #40_000_000;
        $display("LOSS1 t=%0t src_osc %0d nov10 %0d open %0d page %0d showing %0d out_en %0d", $time,
                 dut.use_osc, dut.vclk_gone, dut.menu_open, dut.menu_page, dut.showing,
                 dut.pins_enabled);
        $display("END early %0d underruns %0d", early_edges, dut.underruns);
        $finish;
    end
endtask

// ---- +VCLKNOISE: the dead VClock pin still sees chatter, as a floating input would:
// 40 edges at 50 MHz every 2 ms
task vclk_noise_source;
    integer edge_number;
    begin
        #151_000_000;
        forever begin
            #2_000_000;
            for (edge_number = 0; edge_number < 40; edge_number = edge_number + 1) begin
                force vclk = 1'b1;
                #10;
                force vclk = 1'b0;
                #10;
            end
            release vclk;
        end
    end
endtask

// ---- +VCLKCOUPLE: a 25 MHz clock coupled onto the dead pin (DOTCLK or oscillator
// crosstalk)
task vclk_couple_source;
    begin
        #151_000_000;
        forever begin
            force vclk = 1'b1;
            #20;
            force vclk = 1'b0;
            #20;
        end
    end
endtask

// ---- +BOTTOM runs 400 ms
task bottom_test;
    begin
        #400_000_000;
        $display("END early %0d underruns %0d", early_edges, dut.underruns);
        $finish;
    end
endtask

// ============================================================ the test
// the options are read first, then every part that an option asks for runs side by side
initial begin
    if ($test$plusargs("ROWS")) begin
        rows_on = 1'b1;
    end
    if ($test$plusargs("SHORT")) begin
        short_run = 1'b1;
    end
    if ($test$plusargs("BOTTOM")) begin
        bottom_on = 1'b1;
    end
    if ($test$plusargs("NOVCLK")) begin
        no_vclock    = 1'b1;
        vclk_running = 1'b0;
    end
    if ($test$plusargs("VCLKLOSS")) begin
        vclk_loss = 1'b1;
    end
    if ($test$plusargs("VCLKNOISE")) begin
        vclk_loss  = 1'b1;
        vclk_noise = 1'b1;
    end
    if ($test$plusargs("VCLKCOUPLE")) begin
        vclk_loss   = 1'b1;
        vclk_couple = 1'b1;
    end

    fork
        if (no_vclock) begin
            no_vclock_test;
        end
        if (vclk_loss) begin
            vclk_loss_test;
        end
        if (vclk_noise) begin
            vclk_noise_source;
        end
        if (vclk_couple) begin
            vclk_couple_source;
        end
        if (!no_vclock && bottom_on) begin
            bottom_test;
        end
        if (!no_vclock && !bottom_on && !vclk_loss) begin
            default_test;
        end
    join
end

endmodule
