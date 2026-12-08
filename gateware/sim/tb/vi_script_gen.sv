// -----------------------------------------------------------------------------
// vi_script_gen: plays a raster script onto the VI bus, for the benches
//
// The script is a text file from sim/gen/script_from_records.py, one line of numbers per
// video line (+SCRIPT=<path>):
//   kind  pixels  clocks-per-pixel  DE-start  DE-width  source-line  VSync-pixel
//   VSync-pixels  flags  flags-after-VSync  field
// kind 1 is a video line; other kinds are skipped. VSync-pixel is the pixel at which
// VSync starts in this line (-1: it doesn't), VSync-pixels how long it lasts
//
// on the bus, one byte per VClock: per pixel Y then C (30 kHz bus, 2 clocks per pixel), or
// Y Y C C (15 kHz, 4 clocks). In blanking Y is 0x00 and C is the flag byte. CSel is the
// pixel's parity (Cb on even pixels)
//
// active pixels carry a pattern made from the field, the source line and x, which
// pattern_y() and pattern_c() give again to a bench's checker
// -----------------------------------------------------------------------------
`timescale 1ns/1ps

module vi_script_gen (
    input  wire         i_vclk,
    output logic [7:0]  o_vdata = 8'h00,
    output logic        o_csel = 1'b0,
    output logic        o_done = 1'b0,      // the script has been played
    output logic [15:0] o_field = 16'd0     // the field number of the line being sent
);

localparam integer HSYNC_PIXELS = 64;       // HSync is the first pixels of every line

function [7:0] pattern_y(input integer field, input integer src_line, input integer x);
    begin
        pattern_y = 16 + ((x * 3 + src_line * 5 + field * 7) % 219);
    end
endfunction

// x even: Cb, x odd: Cr
function [7:0] pattern_c(input integer field, input integer src_line, input integer x);
    begin
        if (x % 2 == 0) begin
            pattern_c = 16 + (((x >> 1) * 5 + src_line * 3 + field) % 224);
        end else begin
            pattern_c = 16 + (((x >> 1) * 7 + src_line + field * 3) % 224);
        end
    end
endfunction

// ---- one script line
integer script_file, numbers_read;
integer kind, line_pixels, clocks_per_pixel, de_start, de_width, src_line;
integer vs_pixel, vs_pixels, flags_before, flags_after, field;

// ---- playing it
integer pixel, beat, vs_left, x, mode_flags;
logic   hs, vs, de;
logic [7:0] y_byte, c_byte, flag_byte;
logic [8*256-1:0] path;

initial begin
    if (!$value$plusargs("SCRIPT=%s", path)) begin
        $display("need +SCRIPT");
        $finish;
    end
    script_file = $fopen(path, "r");
    if (script_file == 0) begin
        $display("cannot open script");
        $finish;
    end

    vs_left = 0;
    while (!$feof(script_file)) begin
        numbers_read = $fscanf(script_file, "%d %d %d %d %d %d %d %d %d %d %d\n",
                               kind, line_pixels, clocks_per_pixel, de_start, de_width, src_line,
                               vs_pixel, vs_pixels, flags_before, flags_after, field);
        if (numbers_read == 11 && kind == 1) begin
            o_field = field;
            for (pixel = 0; pixel < line_pixels; pixel = pixel + 1) begin
                if (pixel == vs_pixel) begin
                    vs_left = vs_pixels;
                end
                hs = (pixel < HSYNC_PIXELS);
                vs = (vs_left > 0);
                if (vs_left > 0) begin
                    vs_left = vs_left - 1;
                end
                de = (de_width > 0) && (pixel >= de_start) && (pixel < de_start + de_width);

                // the flag byte: the mode bits change at the line's VSync, if it has one
                if (vs_pixel >= 0 && pixel >= vs_pixel) begin
                    mode_flags = flags_after;
                end else begin
                    mode_flags = flags_before;
                end
                flag_byte = {!(hs || vs), mode_flags[2], !vs, !hs, 1'b1, 1'b1, mode_flags[1],
                             mode_flags[0]};

                x      = pixel - de_start;
                y_byte = de ? pattern_y(field, src_line, x) : 8'h00;
                c_byte = de ? pattern_c(field, src_line, x) : flag_byte;
                for (beat = 0; beat < clocks_per_pixel; beat = beat + 1) begin
                    @(posedge i_vclk);
                    #2;
                    o_csel  = pixel[0];
                    o_vdata = (beat < clocks_per_pixel / 2) ? y_byte : c_byte;
                end
            end
        end
    end
    $fclose(script_file);
    o_done = 1'b1;
end

endmodule
