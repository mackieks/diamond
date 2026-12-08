// -----------------------------------------------------------------------------
// out_ctrl_pkg: the records that out_ctrl's modules pass to each other, and the numbers
// they share
//
// each record is a packed struct: one bundle of wires whose fields have names. A module
// that takes one reads a field as i_report.lines; the first field listed is the top bits
//
//   report_t   the field that just ended, as in_timing measured it
//   live_t     the fields in the line store: the one in progress and the one before
//   window_t   the next frame's window: which lines and pixels of the field it shows
//   timing_t   the next frame's line length and scaling steps
//
// the tools want the package's name on every use (out_ctrl_pkg::report_t): yosys, which
// sim/equiv.sh runs on, has no "import"
// -----------------------------------------------------------------------------

package out_ctrl_pkg;

// the output's first active line starts this many input lines after the first line it
// shows began to arrive, which keeps the line store's writer ahead of its reader
localparam integer LEAD_LINES = 4;

// the field that just ended (report_crossing brings it over from VClock, once per field)
typedef struct packed {
    logic [9:0]  lines;         // lines of the field
    logic [11:0] line_vclks;    // line length, VClocks
    logic [9:0]  first_line;    // HSync count of the first active line
    logic [9:0]  active;        // active lines
    logic [9:0]  de_start;      // DE start, pixels
    logic [9:0]  de_width;      // active width, pixels
    logic        bus_30khz;     // 30 kHz bus (480p / 576p)
    logic        pal;
    logic        blank;
    logic        interlaced;
    logic        stable;
} report_t;

// the field in progress, updated every line ...
typedef struct packed {
    logic [9:0] lines;         // lines so far
    logic [9:0] first_line;    // HSync count of its first active line
    logic [9:0] de_start;
    logic [9:0] de_width;
    logic [9:0] written;       // lines written to the store so far
    logic       vs_mid;        // its VSync was mid-line (the lower field)
    logic       ok;
    logic [2:0] seq;           // field number, counts up
    // ... and the final values of the field before it
    logic [9:0] prev_first_line;
    logic [9:0] prev_written;
    logic [9:0] prev_de_start;
    logic [9:0] prev_de_width;
    logic       prev_ok;
} live_t;

// the next frame's window (window_policy)
typedef struct packed {
    logic       locked;        // the input is stable: lock the frame to it
    logic       show;          // ... and there's a picture to show
    logic       interlaced;
    logic [9:0] first_line;    // the window's first line, in the field
    logic [9:0] height;        // window lines shown on the panel's active lines
    logic [9:0] de_start;      // the window's DE start
} window_t;

// the next frame's timing (frame_timing); scaler_pkg has the formats
typedef struct packed {
    logic [11:0]        line_clocks;    // output line length, whole clocks
    logic [15:0]        line_rem;       // ... and its fraction, rem / den
    logic [15:0]        line_den;
    logic [17:0]        vstep;          // source lines per output line (a step)
    logic [17:0]        hstep;          // source pixels per output pixel (a step)
    logic [6:0]         vsharp;         // vertical sharpness
    logic [6:0]         hsharp;         // horizontal sharpness
    logic signed [27:0] x0;             // the first pixel's place in the window (a position)
} timing_t;

endpackage
