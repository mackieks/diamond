// -----------------------------------------------------------------------------
// osd_demo: plays the demo script, a list of menu events with the time between them
// (the osddemo build)
//
// clock: i_clk is clk_lcd
//
// the script is in the glyph ROM at DEMO_BASE (tools/osd_gen.py --demo): one word per
// step, the frames to wait in bits [13:4] and then the event to send in bits [3:0]
//
// how it works:
//   1. once video has been showing for DEMO_START_FRAMES frames, the script starts at
//      its first step
//   2. a step's word is read in the frame's idle time, when the glyph ROM isn't drawing
//      (i_idle_start). The step waits its frames, sends its event for one clock, and
//      the next step's word is read
//   3. after the last step the script starts again; an EVENT_STOP step ends it until
//      video has been off and on again
// -----------------------------------------------------------------------------

module osd_demo (
    input  wire        i_clk,
    input  wire        i_idle_start,    // once a frame: the glyph ROM is free
    input  wire        i_showing,       // video is shown

    // the script in the glyph ROM
    output wire [9:0]  o_demo_addr,
    input  wire [15:0] i_demo_data,

    output wire [3:0]  o_event          // one clock: the step's event (EVENT_*)
);

`include "osd_defs.vh"

localparam [8:0] DEMO_START_FRAMES = 9'd180;        // the demo starts ~3 s after video
// a script word is taken this many clocks after its glyph ROM address is set
localparam [2:0] DEMO_READ_CLOCKS  = 3'd3;

typedef enum logic {
    DEMO_WAIT,              // for video
    DEMO_RUN                // playing the script
} demo_state_t;

demo_state_t demo_state       = DEMO_WAIT;
logic [8:0]  demo_wait        = 9'd0;     // frames of video so far
logic [9:0]  demo_step        = 10'd0;    // the script step
logic [9:0]  demo_frames_left = 10'd0;    // frames until it fires
logic [3:0]  demo_step_event  = 4'd0;     // its event
logic [2:0]  demo_read_left   = 3'd0;     // a glyph ROM read in progress: clocks left
logic [3:0]  demo_event       = 4'd0;

// the two fields of a script word
wire [3:0] word_event  = i_demo_data[3:0];
wire [9:0] word_frames = i_demo_data[13:4];

always_ff @(posedge i_clk) begin : demo_sequencer
    demo_event <= EVENT_NONE;
    if (demo_read_left != 3'd0) begin
        // the step's word is on its way from the glyph ROM
        demo_read_left <= demo_read_left - 3'd1;
        if (demo_read_left == 3'd1) begin
            demo_step_event  <= word_event;
            demo_frames_left <= word_frames;
            demo_state       <= DEMO_RUN;
        end
    end else if (i_idle_start) begin
        case (demo_state)
            DEMO_WAIT: begin
                if (!i_showing) begin
                    demo_wait <= 9'd0;
                end else if (demo_wait == DEMO_START_FRAMES) begin
                    demo_step      <= 10'd0;
                    demo_read_left <= DEMO_READ_CLOCKS;
                end else begin
                    demo_wait <= demo_wait + 9'd1;
                end
            end
            DEMO_RUN: begin
                if (demo_frames_left != 10'd0) begin
                    demo_frames_left <= demo_frames_left - 10'd1;
                end else if (demo_step_event == EVENT_STOP) begin
                    demo_state <= DEMO_WAIT;
                    demo_wait  <= 9'd0;
                end else begin
                    demo_event <= demo_step_event;
                    if (demo_step == DEMO_STEPS - 10'd1) begin
                        demo_step <= 10'd0;
                    end else begin
                        demo_step <= demo_step + 10'd1;
                    end
                    demo_read_left <= DEMO_READ_CLOCKS;
                end
            end
        endcase
    end
end

assign o_demo_addr = DEMO_BASE + demo_step;
assign o_event     = demo_event;

endmodule
