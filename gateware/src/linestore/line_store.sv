// -----------------------------------------------------------------------------
// line_store: a ring of 32 source lines in YCbCr 4:2:2, written from the decoder,
// read by the scaler two adjacent lines at a time
//
// clocks: the write side runs on i_vclk (the Wii's VClock), the read side on i_rclk
// (clk_lcd). Which slots hold which lines is the reader's business: out_ctrl tracks
// it from o_line_done and the field timing
//
// how it works (line_store_pkg has the sizes and the word):
//   1. each active line is stored as pairs: two pixels with the chroma they share (it
//      belongs to the first). Pair p holds pixels 2p and 2p + 1. A slot has room for
//      384 pairs (a 720-pixel line uses 360); pairs past that are dropped
//   2. the slot is the source line index mod 32. Bank A holds the even slots, bank B
//      the odd ones, so the scaler reads a line and the one after it in the same clock
//   3. a pair is written on its Cr pixel. A line that starts on a Cr pixel drops that
//      pixel (o_dropped_px counts it; the Wii starts active video on Cb)
//   4. a line that ends on an unpaired Cb pixel (an odd width, or an even width that
//      starts on Cr, like the 670-pixel widescreen mode) writes that pixel as a pair
//      of its own, with its luma twice and the last Cr. The scaler reads up to the DE
//      width, so without it the right edge would show the slot's stale pair
//   5. o_line_done pulses after the last active pixel of a line, with the line's
//      slot, index and pair count
//
// memory: a bank's 16 slots of 384 pairs are 6144 words, in three memories of 2048
// (4 BSRAM each). They're written as power-of-two arrays so synthesis maps them to
// BSRAM (one 6144-deep array came out as registers). slot_addr has the arithmetic
//
// read latency: 1 clock (the memories' output registers, then a 3:1 select)
// -----------------------------------------------------------------------------

module line_store (
    // pixels from the decoder (VClock)
    input  wire        i_vclk,
    input  wire        i_pix_ce,
    input  wire        i_pix_de,
    input  wire        i_pix_is_cb,
    input  wire [7:0]  i_pix_y,
    input  wire [7:0]  i_pix_c,
    input  wire [9:0]  i_src_line,      // in_timing: index of the current active line

    // a line was stored (VClock)
    output wire        o_line_done,
    output wire [4:0]  o_done_slot,
    output wire [9:0]  o_done_line,
    output wire [8:0]  o_done_pairs,
    output wire [7:0]  o_dropped_px,

    // read ports (clk_lcd), one per bank
    input  wire        i_rclk,
    input  wire [3:0]  i_a_slot,        // bank A: slot 2 x i_a_slot
    input  wire [8:0]  i_a_pair,
    output wire line_store_pkg::pair_t o_a_data,
    input  wire [3:0]  i_b_slot,        // bank B: slot 2 x i_b_slot + 1
    input  wire [8:0]  i_b_pair,
    output wire line_store_pkg::pair_t o_b_data
);

// ============================================================ constants
localparam [8:0] SLOT_PAIRS  = line_store_pkg::SLOT_PAIRS;
localparam [7:0] DROPPED_MAX = 8'd255;    // the dropped-pixel count stops here
// a slot is three blocks of 128 pairs; a memory holds 16 blocks, 2048 pairs
localparam integer BLOCK_BITS   = 7;
localparam integer SLOT_BLOCKS  = 3;
localparam integer MEMORY_BITS  = 11;
localparam integer MEMORY_WORDS = 1 << MEMORY_BITS;
localparam integer WORD_BITS    = 32;    // of a pair (line_store_pkg::pair_t)

// synthesis translate_off
initial begin
    if (SLOT_PAIRS != (SLOT_BLOCKS << BLOCK_BITS)) begin
        $display("ERROR line_store: a slot is not SLOT_BLOCKS blocks");
    end
    if ((line_store_pkg::STORE_LINES / 2) * SLOT_PAIRS != 3 * MEMORY_WORDS) begin
        $display("ERROR line_store: a bank does not fill its three memories");
    end
    if (line_store_pkg::STORE_LINES != 32) begin
        $display("ERROR line_store: the slot is taken as the line's low 5 bits");
    end
end
// synthesis translate_on

// ============================================================ declarations
// ---- the memories: three per bank. Their words are plain vectors that hold a pair
logic [WORD_BITS-1:0] mem_a0 [0:MEMORY_WORDS-1];
logic [WORD_BITS-1:0] mem_a1 [0:MEMORY_WORDS-1];
logic [WORD_BITS-1:0] mem_a2 [0:MEMORY_WORDS-1];
logic [WORD_BITS-1:0] mem_b0 [0:MEMORY_WORDS-1];
logic [WORD_BITS-1:0] mem_b1 [0:MEMORY_WORDS-1];
logic [WORD_BITS-1:0] mem_b2 [0:MEMORY_WORDS-1];

// ---- write side
logic                  de_q         = 1'b0;
logic                  have_cb      = 1'b0;    // holding a Cb pixel, waiting for its Cr
logic [7:0]            held_y       = 8'd0;
logic [7:0]            held_cb      = 8'd0;
logic [7:0]            last_cr      = 8'd128;
logic [8:0]            pair_count   = 9'd0;
logic [9:0]            line_index   = 10'd0;
logic                  wr_en        = 1'b0;
logic                  wr_bank      = 1'b0;    // 0 bank A, 1 bank B
logic [12:0]           wr_addr      = 13'd0;
line_store_pkg::pair_t wr_data      = '0;
logic                  line_done_r  = 1'b0;
logic [4:0]            done_slot_r  = 5'd0;
logic [9:0]            done_line_r  = 10'd0;
logic [8:0]            done_pairs_r = 9'd0;
logic [7:0]            dropped_px_r = 8'd0;

// ---- read side
logic [WORD_BITS-1:0] a_q0  = 32'd0;    // each memory's output register
logic [WORD_BITS-1:0] a_q1  = 32'd0;
logic [WORD_BITS-1:0] a_q2  = 32'd0;
logic [WORD_BITS-1:0] b_q0  = 32'd0;
logic [WORD_BITS-1:0] b_q1  = 32'd0;
logic [WORD_BITS-1:0] b_q2  = 32'd0;
logic [1:0]           a_sel = 2'd0;     // the memory the read was in
logic [1:0]           b_sel = 2'd0;
logic [WORD_BITS-1:0] a_data;
logic [WORD_BITS-1:0] b_data;

// ============================================================ addresses
// the address of a pair in a bank: slot x 384 + pair. A slot is three blocks of 128
// pairs, so that's block 3 x slot + pair / 128 of the bank, and pair mod 128 within the
// block. A read past the slot's last pair stays inside the slot (the scaler never uses
// it)
function [12:0] slot_addr(input [3:0] slot, input [8:0] pair);
    logic [1:0] pair_block;    // the pair's block in its slot, 0 .. 2
    logic [5:0] block;         // ... and in the bank, 0 .. 47
    begin
        pair_block = pair >> BLOCK_BITS;
        if (pair_block > SLOT_BLOCKS - 1) begin
            pair_block = SLOT_BLOCKS - 1;
        end
        block     = slot + slot + slot + pair_block;        // SLOT_BLOCKS x slot
        slot_addr = {block, pair[BLOCK_BITS-1:0]};
    end
endfunction

// an address is one of the bank's three memories, and a word in it
function [1:0] memory_of(input [12:0] addr);
    memory_of = addr >> MEMORY_BITS;
endfunction

function [MEMORY_BITS-1:0] word_of(input [12:0] addr);
    word_of = addr[MEMORY_BITS-1:0];
endfunction

// where a line is: its slot is the line mod 32; even slots are in bank A, odd ones in
// bank B, and a bank numbers its slots 0 .. 15
function [4:0] slot_of(input [9:0] line);
    slot_of = line[4:0];
endfunction

function in_bank_b(input [4:0] slot);
    in_bank_b = slot[0];
endfunction

function [3:0] bank_slot(input [4:0] slot);
    bank_slot = slot >> 1;
endfunction

// ============================================================ write
wire [4:0] slot_now  = slot_of(i_src_line);
wire [4:0] slot_done = slot_of(line_index);

always_ff @(posedge i_vclk) begin : write_pairs
    wr_en       <= 1'b0;
    line_done_r <= 1'b0;
    if (i_pix_ce) begin
        de_q <= i_pix_de;
        if (i_pix_de) begin
            // the first active pixel of a line
            if (!de_q) begin
                pair_count <= 9'd0;
                line_index <= i_src_line;
            end
            if (i_pix_is_cb) begin
                held_y  <= i_pix_y;
                held_cb <= i_pix_c;
                have_cb <= 1'b1;
            end else if (have_cb && de_q) begin
                // the Cr pixel completes the pair
                wr_en      <= (pair_count < SLOT_PAIRS);
                wr_bank    <= in_bank_b(slot_now);
                wr_addr    <= slot_addr(bank_slot(slot_now), pair_count);
                wr_data.y0 <= held_y;
                wr_data.y1 <= i_pix_y;
                wr_data.cb <= held_cb;
                wr_data.cr <= i_pix_c;
                last_cr    <= i_pix_c;
                pair_count <= pair_count + 9'd1;
                have_cb    <= 1'b0;
            end else begin
                // a Cr pixel without its Cb: dropped
                if (dropped_px_r != DROPPED_MAX) begin
                    dropped_px_r <= dropped_px_r + 8'd1;
                end
                have_cb <= 1'b0;
            end
        end else begin
            have_cb <= 1'b0;
            // the line ended
            if (de_q) begin
                line_done_r  <= 1'b1;
                done_slot_r  <= slot_done;
                done_line_r  <= line_index;
                // an unpaired last pixel counts as a pair, and is written as one
                done_pairs_r <= have_cb ? pair_count + 9'd1 : pair_count;
                if (have_cb) begin
                    wr_en      <= (pair_count < SLOT_PAIRS);
                    wr_bank    <= in_bank_b(slot_done);
                    wr_addr    <= slot_addr(bank_slot(slot_done), pair_count);
                    wr_data.y0 <= held_y;
                    wr_data.y1 <= held_y;
                    wr_data.cb <= held_cb;
                    wr_data.cr <= last_cr;
                end
            end
        end
    end
end

wire [1:0]             wr_memory = memory_of(wr_addr);
wire [MEMORY_BITS-1:0] wr_word   = word_of(wr_addr);

always_ff @(posedge i_vclk) begin : memory_write
    if (wr_en && !wr_bank && wr_memory == 2'd0) begin
        mem_a0[wr_word] <= wr_data;
    end
    if (wr_en && !wr_bank && wr_memory == 2'd1) begin
        mem_a1[wr_word] <= wr_data;
    end
    if (wr_en && !wr_bank && wr_memory == 2'd2) begin
        mem_a2[wr_word] <= wr_data;
    end
    if (wr_en && wr_bank && wr_memory == 2'd0) begin
        mem_b0[wr_word] <= wr_data;
    end
    if (wr_en && wr_bank && wr_memory == 2'd1) begin
        mem_b1[wr_word] <= wr_data;
    end
    if (wr_en && wr_bank && wr_memory == 2'd2) begin
        mem_b2[wr_word] <= wr_data;
    end
end

// ============================================================ read
wire [12:0] a_addr = slot_addr(i_a_slot, i_a_pair);
wire [12:0] b_addr = slot_addr(i_b_slot, i_b_pair);

always_ff @(posedge i_rclk) begin : memory_read
    a_q0  <= mem_a0[word_of(a_addr)];
    a_q1  <= mem_a1[word_of(a_addr)];
    a_q2  <= mem_a2[word_of(a_addr)];
    b_q0  <= mem_b0[word_of(b_addr)];
    b_q1  <= mem_b1[word_of(b_addr)];
    b_q2  <= mem_b2[word_of(b_addr)];
    a_sel <= memory_of(a_addr);
    b_sel <= memory_of(b_addr);
end

always_comb begin : read_select
    case (a_sel)
        2'd0:    a_data = a_q0;
        2'd1:    a_data = a_q1;
        default: a_data = a_q2;
    endcase
    case (b_sel)
        2'd0:    b_data = b_q0;
        2'd1:    b_data = b_q1;
        default: b_data = b_q2;
    endcase
end

assign o_line_done  = line_done_r;
assign o_done_slot  = done_slot_r;
assign o_done_line  = done_line_r;
assign o_done_pairs = done_pairs_r;
assign o_dropped_px = dropped_px_r;
// combinational: the read select
assign o_a_data = a_data;
assign o_b_data = b_data;

endmodule
