// -----------------------------------------------------------------------------
// rec_pkg: the records of the timing-record capture (rec_capture_top.sv)
//
// each is a packed struct: one bundle of wires whose fields have names, the first field
// listed at the top bits. tools/rec_decode.py reads record_t, record_ext_t and entry_t
// by bit position, so their layout is fixed: change one and change the tool with it
//
//   field_timing_t   what was measured of one field's timing
//   record_ext_t     flag changes seen inside the field
//   field_stats_t    one field's statistics, as vi_field_stats hands them over
//   record_t         one record: a VSync, a timeout or a KEY press (144 bits)
//   entry_t          one entry of the flight recorder's ring (177 bits)
// -----------------------------------------------------------------------------

package rec_pkg;

// one field's timing. A field here is the interval from one VSync start to the next
typedef struct packed {
    logic [21:0] period;          // VClocks, VSync start to VSync start (saturates)
    logic [9:0]  lines;           // HSync starts in the interval (saturates at 1023)
    logic [9:0]  active_lines;    // lines that had DE
    logic [9:0]  first_active;    // HSync count at the first DE line (1023: none)
    logic [11:0] line_min;        // shortest complete line, VClocks (HSync start to start)
    logic [11:0] line_max;        // longest complete line
    logic [9:0]  de_width;        // widest DE run in a line, pixels
    logic [9:0]  de_start;        // pixels from HSync start to DE start, first active line
    logic [11:0] vs_offset;       // VClocks from the last HSync start to the VSync start
} field_timing_t;

// the flag byte comes on every line. This says whether a mode change showed up in the
// flags before the VSync that ended the field (the 240p -> 480i garbage field)
typedef struct packed {
    // HSync count at the first flag byte whose mode bits (b0 progressive, b1 PAL) differ
    // from the byte at the VSync that started the field (1023: none)
    logic [9:0] change_line;
    logic [4:0] change_flags;         // flag bits {b6 F, b3 B, b2 K, b1 N, b0 I} at change_line
    logic       field_bit_changed;    // the field bit (flag byte bit 6) changed inside the field
} record_ext_t;

// one field's statistics, taken at the VSync that ended it
typedef struct packed {
    field_timing_t timing;
    record_ext_t   ext;
    logic          csel_stalled;     // CSel stood still for 32 VClocks or more somewhere in it
    logic          cadence_fault;    // a CSel cadence fault somewhere in it (vi_input_capture)
    logic          bus_30khz;        // the decoder's view at the VSync: 30 kHz bus
    logic          field;            // ... the field bit (flag byte bit 6)
    logic          pal;
    logic          progressive;
} field_stats_t;

// what a record is
typedef enum logic [1:0] {
    REC_VSYNC,      // a VSync: the statistics of the field that just ended
    REC_TIMEOUT,    // no VSync for 2^20 oscillator clocks (about 42 ms): the statistics are stale
    REC_KEY,        // KEY was pressed: a marker
    REC_END         // the flight recorder froze (only it writes this one)
} record_kind_t;

typedef struct packed {
    logic vclk_alive;      // VClock was running when the record was taken
    logic key_held;
    logic csel_stalled;    // these six as in field_stats_t
    logic cadence_fault;
    logic bus_30khz;
    logic field;
    logic pal;
    logic progressive;
} record_flags_t;

// one record, 144 bits
typedef struct packed {
    record_kind_t  kind;
    logic [5:0]    seq;    // counts the records
    logic [19:0]   dt;     // oscillator clocks since the record before
    field_timing_t timing;
    record_flags_t flags;
} record_t;

// one entry of the flight recorder's ring, 177 bits: what GAO reads out
typedef struct packed {
    record_ext_t ext;
    logic        trigger;    // this entry is the change that triggered the recorder
    logic [15:0] skipped;    // records left out just before this one (they repeated)
    record_t     record;
} entry_t;

localparam integer ENTRY_BITS = 177;        // the width of entry_t (rec_blackbox checks it)

// the flight recorder's state
typedef enum logic [1:0] {
    BB_WAIT,        // recording, waiting for steady video
    BB_ARMED,       // steady: the next change is the trigger
    BB_RECORDING,   // triggered: recording on for a while
    BB_FROZEN       // replaying the ring for GAO
} recorder_state_t;

endpackage
