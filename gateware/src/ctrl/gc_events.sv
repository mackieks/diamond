// -----------------------------------------------------------------------------
// gc_events: turns GameCube controller buttons into OSD events
//
// clock: i_clk is the 25 MHz oscillator. i_menu_open comes from clk_lcd; it changes
// only on a menu event, so it's used as it is
//
// the buttons: i_buttons = {reply byte 0, byte 1} of a 0x40 read (gc_joybus). The
// digital L and R are the trigger clicks
//
// the events:
//   L + R + Start held 1 s      OPEN (menu closed) / CLOSE (menu open, no save)
//   L + R + Up / Down           BRIGHT_UP / BRIGHT_DN, with auto-repeat
//   menu open, without L + R:   the D-pad as UP / DOWN / LEFT / RIGHT (repeating after
//                               400 ms, then every 100 ms), A, B
// buttons count as released when no read arrived for STALE (controller unplugged,
// nobody polling). An event leaves as a code plus a toggle, at most one per clock
// -----------------------------------------------------------------------------

module gc_events #(
    parameter HOLD         = 25_000_000,    // 1 s
    parameter REPEAT_FIRST = 10_000_000,    // 400 ms
    parameter REPEAT       = 2_500_000,     // 100 ms
    parameter STALE        = 2_500_000      // 100 ms
)(
    input  wire        i_clk,

    // from gc_joybus
    input  wire [15:0] i_buttons,
    input  wire        i_update,

    input  wire        i_menu_open,

    // to osd_menu: a new event when o_event_toggle flips
    output wire [3:0]  o_event,
    output wire        o_event_toggle
);

`include "osd_defs.vh"

// ---- button bits in i_buttons
localparam integer BTN_LEFT  = 0;
localparam integer BTN_RIGHT = 1;
localparam integer BTN_DOWN  = 2;
localparam integer BTN_UP    = 3;
localparam integer BTN_R     = 5;
localparam integer BTN_L     = 6;
localparam integer BTN_A     = 8;
localparam integer BTN_B     = 9;
localparam integer BTN_START = 12;

// ---- D-pad direction (the first held of Up, Down, Left, Right)
typedef enum logic [2:0] {
    DIR_NONE,
    DIR_UP,
    DIR_DOWN,
    DIR_LEFT,
    DIR_RIGHT
} direction_t;

// ---- the timers' widths, from the times they have to reach
localparam integer STALE_BITS  = $clog2(STALE + 1);
localparam integer HOLD_BITS   = $clog2(HOLD + 1);
localparam integer REPEAT_BITS = $clog2(REPEAT_FIRST + 1);

// ---- buttons
logic [STALE_BITS-1:0] since_update = '0;
logic [15:0]           buttons      = 16'd0;    // the current buttons, cleared when stale

// ---- chord, direction repeat, A / B edges
logic [HOLD_BITS-1:0]   chord_timer  = '0;
logic                   chord_done   = 1'b0;
direction_t             dir_q        = DIR_NONE;
logic [REPEAT_BITS-1:0] repeat_timer = '0;
logic                   a_q          = 1'b0;
logic                   b_q          = 1'b0;

// ---- the event this clock
wire [3:0]  chord_event;
logic [3:0] dir_event;
logic [3:0] button_event;
logic [3:0] event_now;
logic [3:0] event_r        = 4'd0;
logic       event_toggle_r = 1'b0;

always_ff @(posedge i_clk) begin : stale_buttons
    if (i_update) begin
        since_update <= '0;
        buttons      <= i_buttons;
    end else if (since_update != STALE) begin
        since_update <= since_update + 1'b1;
    end else begin
        buttons <= 16'd0;
    end
end

wire btn_a     = buttons[BTN_A];
wire btn_b     = buttons[BTN_B];
wire btn_start = buttons[BTN_START];
wire l_and_r   = buttons[BTN_R] && buttons[BTN_L];

// the D-pad direction: the first held of Up, Down, Left, Right
direction_t dir;
always_comb begin : direction_held
    if (buttons[BTN_UP]) begin
        dir = DIR_UP;
    end else if (buttons[BTN_DOWN]) begin
        dir = DIR_DOWN;
    end else if (buttons[BTN_LEFT]) begin
        dir = DIR_LEFT;
    end else if (buttons[BTN_RIGHT]) begin
        dir = DIR_RIGHT;
    end else begin
        dir = DIR_NONE;
    end
end

wire chord_held  = l_and_r && btn_start;
wire chord_fires = chord_held && (chord_timer == HOLD) && !chord_done;
// a new direction fires at once, a held one when the repeat timer runs out
wire dir_fires   = (dir != DIR_NONE) && !btn_start && ((dir != dir_q) || (repeat_timer == 0));

// the event a direction makes: brightness with L + R held, else a menu move
always_comb begin : direction_to_event
    dir_event = EVENT_NONE;
    if (dir_fires) begin
        if (l_and_r) begin
            if (dir == DIR_UP) begin
                dir_event = EVENT_BRIGHT_UP;
            end else if (dir == DIR_DOWN) begin
                dir_event = EVENT_BRIGHT_DN;
            end
        end else if (i_menu_open) begin
            case (dir)
                DIR_UP:   dir_event = EVENT_UP;
                DIR_DOWN: dir_event = EVENT_DOWN;
                DIR_LEFT: dir_event = EVENT_LEFT;
                default:  dir_event = EVENT_RIGHT;     // DIR_RIGHT
            endcase
        end
    end
end

// A or B, on its press, in the menu without L + R
always_comb begin : button_to_event
    button_event = EVENT_NONE;
    if (i_menu_open && !l_and_r) begin
        if (btn_a && !a_q) begin
            button_event = EVENT_A;
        end else if (btn_b && !b_q) begin
            button_event = EVENT_B;
        end
    end
end

// one event per clock: the chord, else a direction, else A or B
always_comb begin : pick_event
    if (chord_event != EVENT_NONE) begin
        event_now = chord_event;
    end else if (dir_event != EVENT_NONE) begin
        event_now = dir_event;
    end else begin
        event_now = button_event;
    end
end

wire [3:0] chord_kind = i_menu_open ? EVENT_CLOSE : EVENT_OPEN;
assign chord_event = chord_fires ? chord_kind : EVENT_NONE;

// L + R + Start: count while held, fire once
always_ff @(posedge i_clk) begin : chord
    if (chord_held) begin
        if (chord_timer != HOLD) begin
            chord_timer <= chord_timer + 1'b1;
        end else if (!chord_done) begin
            chord_done <= 1'b1;
        end
    end else begin
        chord_timer <= '0;
        chord_done  <= 1'b0;
    end
end

always_ff @(posedge i_clk) begin : direction_repeat
    dir_q <= dir;
    if (dir != dir_q) begin
        repeat_timer <= REPEAT_FIRST;
    end else if (repeat_timer != 0) begin
        repeat_timer <= repeat_timer - 1'b1;
    end else if (dir != DIR_NONE) begin
        repeat_timer <= REPEAT;
    end
end

// A / B edges are taken only in a clock without a chord or direction event, so an
// edge that comes with one waits a clock; B also waits a clock when A fires
always_ff @(posedge i_clk) begin : button_edges
    if (chord_event == EVENT_NONE && dir_event == EVENT_NONE) begin
        a_q <= btn_a;
        if (button_event != EVENT_A) begin
            b_q <= btn_b;
        end
    end
end

always_ff @(posedge i_clk) begin : send_event
    if (event_now != EVENT_NONE) begin
        event_r        <= event_now;
        event_toggle_r <= ~event_toggle_r;
    end
end

assign o_event        = event_r;
assign o_event_toggle = event_toggle_r;

endmodule
