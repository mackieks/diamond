// -----------------------------------------------------------------------------
// rec_blackbox: a flight recorder for the timing records of rec_capture_top. It keeps
// the records around a change in a ring and plays them back for GAO, so it no longer
// matters when GAO's capture window opens. Diagnostic: not part of the LCD design
//
// clock: i_clk is the 25 MHz oscillator
//
// how it works:
//   1. the filter. Steady video repeats: progressive fields A A A, interlaced A B A B.
//      A record whose key equals that of the record two back continues the pattern and
//      is only counted. Any other record is stored as a ring entry {extension, trigger,
//      skipped, record}, skipped being the records left out just before it. Steady
//      video so costs nothing, and the ring covers minutes.
//      The key is the record without what changes anyway: its number, its time, the
//      field bit and KEY held
//   2. BB_WAIT: recording. After ARM_RECORDS pattern records in a row: BB_ARMED
//   3. BB_ARMED: the next stored entry (any change: mode, timing, a dropout's timeout,
//      a KEY marker) is the trigger and has its trigger bit set: BB_RECORDING
//   4. BB_RECORDING: on for POST_ENTRIES more stored entries or POST_RECORDS records,
//      whichever comes first; then an END entry (kind REC_END, skipped = the records
//      counted since the last entry) and BB_FROZEN
//   5. BB_FROZEN: the newest REPLAY_MAX entries are played back in a loop, one a clock:
//      o_first for one clock, LEAD clocks before the oldest entry, then o_valid with
//      each entry in o_entry. GAO triggers on o_first and stores one pass. i_rearm
//      (KEY) goes back to BB_WAIT
//
// latency: the ring's read data comes one clock after its address, and the outputs are
// registered after that
// -----------------------------------------------------------------------------

module rec_blackbox #(
    parameter ADDR_BITS    = 10,     // the ring holds 2^ADDR_BITS entries
    parameter REPLAY_MAX   = 1008,   // entries played back (the newest), at most the ring
    parameter PRE          = 256,    // entries kept from before the trigger
    parameter LEAD         = 8,      // o_first leads the first entry by this many clocks
    parameter ARM_RECORDS  = 16,     // pattern records in a row before arming
    parameter POST_RECORDS = 4095    // records after the trigger at most (68 s at 60 Hz)
)(
    input  wire        i_clk,

    // ---- records in (rec_capture_top)
    input  wire        i_record_valid,      // one clock: i_record and i_ext are a new record
    input  rec_pkg::record_t     i_record,
    input  rec_pkg::record_ext_t i_ext,
    input  wire        i_rearm,             // one clock: from BB_FROZEN back to BB_WAIT

    // ---- state, for the LEDs
    output rec_pkg::recorder_state_t o_state,

    // ---- playback, for GAO
    output wire        o_first,             // one clock, LEAD clocks before the oldest entry
    output wire        o_valid,             // o_entry is an entry
    output rec_pkg::entry_t o_entry
);

// ============================================================ constants
localparam integer DEPTH        = 1 << ADDR_BITS;
// stored entries from the trigger on, the END entry not counted
localparam integer POST_ENTRIES = REPLAY_MAX - PRE - 1;
// the playback loop waits GAP_CLOCKS between passes; o_first comes LEAD before its end
localparam [4:0]  GAP_CLOCKS  = 5'd16;
localparam [15:0] SKIPPED_MAX = 16'hFFFF;
localparam [7:0]  RUN_MAX     = 8'hFF;

// ============================================================ declarations
// ---- the ring. Its words are entry_t, declared as plain vectors of that width: yosys
// reads an array of a struct type as one struct, without a word
rec_pkg::entry_t ring_wdata = '0;
rec_pkg::entry_t ring_rdata = '0;
// synthesis translate_off
initial begin
    if ($bits(ring_wdata) != rec_pkg::ENTRY_BITS) begin
        $display("ERROR rec_blackbox: entry_t is not ENTRY_BITS wide");
    end
end
// synthesis translate_on
logic [$bits(ring_wdata)-1:0] ring [0:DEPTH-1];
logic                 ring_we    = 1'b0;
logic [ADDR_BITS-1:0] ring_waddr = {ADDR_BITS{1'b0}};
logic [ADDR_BITS-1:0] ring_raddr = {ADDR_BITS{1'b0}};
logic [ADDR_BITS-1:0] write_ptr  = {ADDR_BITS{1'b0}};    // where the next entry goes
logic                 wrapped    = 1'b0;                 // the ring has been round once

// ---- the filter
// a record's key: what makes it a different record from the one two back
typedef struct packed {
    rec_pkg::record_ext_t   ext;
    rec_pkg::record_kind_t  kind;
    rec_pkg::field_timing_t timing;
    rec_pkg::record_flags_t flags;    // without KEY held and the field
} key_t;
key_t                 key_1_back  = '0;       // the keys of the last two records
key_t                 key_2_back  = '0;
logic [1:0]           keys_seen   = 2'd0;     // 0, 1, or 2 and more
rec_pkg::record_t     last_record = '0;       // for the END entry
rec_pkg::record_ext_t last_ext    = '0;
logic [15:0]          skipped     = 16'd0;    // records left out since the last entry
logic [7:0]           pattern_run = 8'd0;     // pattern records in a row

// ---- the recorder
rec_pkg::recorder_state_t recorder_state = rec_pkg::BB_WAIT;
logic [11:0]              post_records   = 12'd0;                    // records since the trigger
logic [ADDR_BITS:0]       post_entries   = {(ADDR_BITS+1){1'b0}};    // entries since the trigger
logic                     end_pending    = 1'b0;                     // the END entry is due

// ---- playback
logic [ADDR_BITS:0] replay_count = {(ADDR_BITS+1){1'b0}};    // entries in a pass
logic [ADDR_BITS:0] replay_index = {(ADDR_BITS+1){1'b0}};    // entries played in this pass
logic [4:0]         replay_gap   = 5'd0;                     // clocks into the wait between passes
// one clock ahead of the outputs
logic            replay_valid = 1'b0;
logic            replay_first = 1'b0;
logic            valid_r      = 1'b0;
logic            first_r      = 1'b0;
rec_pkg::entry_t entry_r      = '0;

// ============================================================ the ring
always_ff @(posedge i_clk) begin : ring_memory
    if (ring_we) begin
        ring[ring_waddr] <= ring_wdata;
    end
    ring_rdata <= ring[ring_raddr];
end

// ============================================================ what happens this clock
// the record's key: the extension, the kind, the timing, and the flags that count.
// KEY held and the field alternate or come and go without the video having changed
rec_pkg::record_flags_t key_flags;
always_comb begin : flags_of_key
    key_flags          = i_record.flags;
    key_flags.key_held = 1'b0;
    key_flags.field    = 1'b0;
end
wire key_t key = {i_ext, i_record.kind, i_record.timing, key_flags};

wire record_in   = i_record_valid && (recorder_state != rec_pkg::BB_FROZEN);
wire repeats     = (keys_seen == 2'd2) && (key == key_2_back) && (skipped != SKIPPED_MAX);
wire count_only  = record_in && repeats;     // it continues the pattern
wire store_entry = record_in && !repeats;    // it goes into the ring
// the END entry goes in when no record does, and the ring's write port is free
wire store_end = !record_in && end_pending && !ring_we;
wire rearming  = i_rearm && (recorder_state == rec_pkg::BB_FROZEN);

// the limits of BB_RECORDING, counting this record
wire last_entry_after  = store_entry && (post_entries + 1'b1 >= POST_ENTRIES);
wire last_record_after = (post_records + 12'd1 >= POST_RECORDS);
wire recording_ends    = record_in && (recorder_state == rec_pkg::BB_RECORDING) &&
                         (last_entry_after || last_record_after);

// ============================================================ the filter
always_ff @(posedge i_clk) begin : filter_history
    if (record_in) begin
        last_record <= i_record;
        last_ext    <= i_ext;
        key_2_back  <= key_1_back;
        key_1_back  <= key;
        if (keys_seen != 2'd2) begin
            keys_seen <= keys_seen + 2'd1;
        end
    end
end

always_ff @(posedge i_clk) begin : skip_count
    if (count_only) begin
        skipped <= skipped + 16'd1;
    end else if (store_entry || store_end) begin
        skipped <= 16'd0;
    end
end

always_ff @(posedge i_clk) begin : pattern_run_count
    if (rearming) begin
        pattern_run <= 8'd0;
    end else if (count_only) begin
        if (pattern_run != RUN_MAX) begin
            pattern_run <= pattern_run + 8'd1;
        end
    end else if (store_entry) begin
        pattern_run <= 8'd0;
    end
end

// ============================================================ writing the ring
// the END entry's record: the last record again, as kind REC_END
rec_pkg::record_t end_record;
always_comb begin : end_record_fields
    end_record      = last_record;
    end_record.kind = rec_pkg::REC_END;
end

always_ff @(posedge i_clk) begin : ring_write
    ring_we <= store_entry || store_end;
    if (store_entry) begin
        ring_waddr         <= write_ptr;
        ring_wdata.ext     <= i_ext;
        ring_wdata.trigger <= (recorder_state == rec_pkg::BB_ARMED);
        ring_wdata.skipped <= skipped;
        ring_wdata.record  <= i_record;
    end else if (store_end) begin
        ring_waddr         <= write_ptr;
        ring_wdata.ext     <= last_ext;
        ring_wdata.trigger <= 1'b0;
        ring_wdata.skipped <= skipped;
        ring_wdata.record  <= end_record;
    end
    if (store_entry || store_end) begin
        write_ptr <= write_ptr + 1'b1;
        if (&write_ptr) begin
            wrapped <= 1'b1;
        end
    end
end

// ============================================================ the recorder
always_ff @(posedge i_clk) begin : recorder_machine
    if (rearming) begin
        recorder_state <= rec_pkg::BB_WAIT;
    end else if (count_only) begin
        if (recorder_state == rec_pkg::BB_WAIT && pattern_run + 8'd1 >= ARM_RECORDS) begin
            recorder_state <= rec_pkg::BB_ARMED;
        end
    end else if (store_entry) begin
        if (recorder_state == rec_pkg::BB_ARMED) begin
            recorder_state <= rec_pkg::BB_RECORDING;         // this entry is the trigger
        end
    end else if (store_end) begin
        recorder_state <= rec_pkg::BB_FROZEN;
    end
end

always_ff @(posedge i_clk) begin : after_trigger
    if (store_entry && recorder_state == rec_pkg::BB_ARMED) begin
        post_entries <= 1'b1;                       // the trigger entry itself
        post_records <= 12'd0;
    end else if (record_in && recorder_state == rec_pkg::BB_RECORDING) begin
        post_records <= post_records + 12'd1;
        if (store_entry) begin
            post_entries <= post_entries + 1'b1;
        end
    end

    if (rearming) begin
        end_pending <= 1'b0;
    end else if (recording_ends) begin
        end_pending <= 1'b1;
    end else if (store_end) begin
        end_pending <= 1'b0;
    end
end

// ============================================================ playback
wire replaying = (recorder_state == rec_pkg::BB_FROZEN) && !i_rearm;
wire in_gap    = replaying && (replay_gap != GAP_CLOCKS);
wire playing   = replaying && (replay_gap == GAP_CLOCKS);
wire pass_ends = playing && (replay_index + 1'b1 >= replay_count);

// entries in the ring once the END entry is in, and how many of them a pass plays
wire [ADDR_BITS:0] entries_stored = (wrapped || &write_ptr) ? DEPTH : write_ptr + 1'b1;

always_ff @(posedge i_clk) begin : replay_length
    if (store_end) begin
        replay_count <= (entries_stored > REPLAY_MAX) ? REPLAY_MAX : entries_stored;
    end
end

always_ff @(posedge i_clk) begin : replay_loop
    // the wait between passes: it starts over after a pass, and when the recorder freezes
    if (in_gap) begin
        replay_gap <= replay_gap + 5'd1;
    end else if (pass_ends || store_end) begin
        replay_gap <= 5'd0;
    end

    if (in_gap) begin
        // ready at the oldest entry of the pass
        ring_raddr   <= write_ptr - replay_count[ADDR_BITS-1:0];
        replay_index <= {(ADDR_BITS+1){1'b0}};
    end else if (playing) begin
        ring_raddr   <= ring_raddr + 1'b1;
        replay_index <= replay_index + 1'b1;
    end else if (store_end) begin
        replay_index <= {(ADDR_BITS+1){1'b0}};
    end

    replay_first <= in_gap && (replay_gap == GAP_CLOCKS - LEAD);
    replay_valid <= playing;
end

// the ring's data comes a clock after its address
always_ff @(posedge i_clk) begin : replay_output
    first_r <= replay_first;
    valid_r <= replay_valid;
    if (replay_valid) begin
        entry_r <= ring_rdata;
    end else begin
        entry_r <= '0;
    end
end

// ============================================================ outputs
assign o_state = recorder_state;
assign o_first = first_r;
assign o_valid = valid_r;
assign o_entry = entry_r;

endmodule
