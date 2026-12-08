// -----------------------------------------------------------------------------
// settings_flash: keeps the OSD settings in the GW1NR-9's user flash
//
// clock: i_clk is the 25 MHz oscillator
//
// the flash: FLASH608K, 38 pages of 8 rows x 64 words of 32 bits. The last two pages
// (rows 288 - 295 and 296 - 303) hold settings records, filled alternately. A record is
// 4 words in one row, 16 records per row, 128 per page; slot = {page, row, record}.
// Its words, with the settings (settings_pkg::settings_t) taken as 43 bits:
//   word 0: MAGIC in the top half, the sequence number in the bottom half
//   word 1: the settings' low 32 bits
//   word 2: W2_CONST, then the settings' other 11 bits
//   word 3: words 0, 1 and 2 XORed together, and with CHECK_XOR
// the colour temperature and the 640x480 panel variant were constant bits of word 2 in
// older records. They're stored XORed with what those bits were (old_record_coding),
// which makes an old record read back as the middle level and the SPI panel
//
// how it works:
//   boot (i_start): read all 256 slots; the valid record with the newest sequence
//     number wins (o_settings, o_valid). The slot after it is the next write position
//     if it's still erased (first word 0 or all ones: words are programmed in order, so
//     nothing after an erased first word was written); otherwise the next save uses the
//     other page
//   save (i_save): skipped if the settings equal the stored ones. Otherwise one record
//     is programmed at the next position, erasing the other page first when the current
//     one is full. A power cut during a save or an erase leaves the previous record
//     intact, since the page holding it is never erased by that save
//
// the three things done to the flash each have a module that makes the waveform:
// flash_read (a word), flash_erase (a page), flash_program (a record). This module
// decides what to read, erase and program, and they take turns on the flash's pins
// -----------------------------------------------------------------------------

module settings_flash #(
    parameter SIM = 0,
    parameter ENABLE_WRITE = 1          // 0: never programs (the osddemo build)
)(
    input  wire        i_clk,

    // boot: read the settings
    input  wire        i_start,
    output wire        o_ready,         // the scan is done
    output wire        o_valid,         // a record was found
    output wire settings_pkg::settings_t o_settings,

    // save
    input  wire        i_save,          // one clock
    input  wire settings_pkg::settings_t i_save_settings,
    output wire        o_busy
);


// ============================================================ constants
// ---- where the records are, and their format
localparam [8:0]  FIRST_ROW = 9'd288;
localparam [15:0] MAGIC     = 16'hA55A;
localparam [20:0] W2_CONST  = 21'h0BC3FF;
localparam [31:0] CHECK_XOR = 32'h5A5A5A5A;
// the settings' bits in word 1, and the rest, in word 2
localparam integer SETTINGS_BITS = settings_pkg::SETTINGS_BITS;
localparam integer LOW_BITS      = 32;
localparam integer HIGH_BITS     = SETTINGS_BITS - LOW_BITS;
// what older records have where these two settings are now (header)
localparam [3:0] OLD_COLOUR_TEMP_BITS   = 4'hE;
localparam [1:0] OLD_PANEL_VARIANT_BITS = 2'b10;

// ---- record slots: 2 pages of 8 rows of 16 records
localparam [7:0] LAST_SLOT    = 8'd255;
localparam [6:0] LAST_IN_PAGE = 7'd127;

// ---- states
typedef enum logic [3:0] {
    FLASH_IDLE,
    // boot: read every slot's four words
    FLASH_READ_START,     // read a word
    FLASH_READ_WAIT,      // ... and take it
    FLASH_CHECK_RECORD,   // all four: is it a record, and the newest?
    FLASH_NEXT_SLOT,
    FLASH_SCAN_DONE,
    // save: erase the page if needed, then program the record
    FLASH_SAVE,
    FLASH_ERASING,
    FLASH_PROGRAM_START,
    FLASH_PROGRAMMING
} flash_state_t;

// ============================================================ declarations
// ---- sequencing
flash_state_t flash_state = FLASH_IDLE;
logic [7:0]   slot        = 8'd0;    // the record being read or written: {page, row, record}
logic [1:0]   word_idx    = 2'd0;    // word of the record being read

// ---- the record being read
logic [31:0]          rec_check    = 32'd0;    // XOR of its words
logic [31:0]          rec_w1       = 32'd0;
logic [15:0]          rec_seq      = 16'd0;
logic [HIGH_BITS-1:0] rec_high     = 11'd0;    // the settings' bits that word 2 holds
logic                 rec_magic_ok = 1'b0;
logic                 rec_erased   = 1'b0;     // its first word is 0 or all ones
logic                 rec_const_ok = 1'b0;

// ---- the newest record, the next write position, the pending save
logic                    found         = 1'b0;
logic [15:0]             best_seq      = 16'd0;
logic [7:0]              best_slot     = 8'd0;
logic [7:0]              next_slot     = 8'd0;
logic                    next_erased   = 1'b0;
logic                    checking_next = 1'b0;    // reading the slot after the newest record
settings_pkg::settings_t pending       = '0;
logic                    ready_r       = 1'b0;
logic                    valid_r       = 1'b0;
settings_pkg::settings_t settings_r    = '0;

// synthesis translate_off
initial begin
    if ($bits(settings_r) != settings_pkg::SETTINGS_BITS) begin
        $display("ERROR settings_flash: settings_t is not SETTINGS_BITS wide");
    end
end
// synthesis translate_on

// ---- the three operations, and the flash's pins
wire        read_done;
wire        erase_done;
wire        program_done;
wire [8:0]  read_xadr;
wire [8:0]  erase_xadr;
wire [8:0]  program_xadr;
wire [5:0]  read_yadr;
wire [5:0]  program_yadr;
wire        read_xe;
wire        erase_xe;
wire        program_xe;
wire        read_ye;
wire        program_ye;
wire        read_se;
wire        erase_erase;
wire        erase_nvstr;
wire        program_prog;
wire        program_nvstr;
wire [1:0]  program_word_idx;
wire [31:0] program_din;
wire [31:0] dout;

// ============================================================ functions
// the settings as a record holds them, and back (it's the same both ways): the two
// settings that older records don't have are XORed with what those records have there
function [SETTINGS_BITS-1:0] old_record_coding(input [SETTINGS_BITS-1:0] bits);
    settings_pkg::settings_t fields;
    begin
        fields               = bits;
        fields.colour_temp   = fields.colour_temp ^ OLD_COLOUR_TEMP_BITS;
        fields.panel_variant = fields.panel_variant ^ OLD_PANEL_VARIANT_BITS;
        old_record_coding    = fields;
    end
endfunction

// ============================================================ slots
// a slot is {page, row, record}: its row in the flash, and its first word in that row
wire [3:0] slot_row    = slot[7:4];                      // {page, row}: rows FIRST_ROW + 0 .. 15
wire [3:0] slot_record = slot[3:0];
wire       slot_last   = (slot[6:0] == LAST_IN_PAGE);    // the last of its page
wire       best_last   = (best_slot[6:0] == LAST_IN_PAGE);
// the first slot of the page the newest record isn't in
wire [7:0] other_page    = {~best_slot[7], 7'd0};
wire [3:0] next_page_row = {next_slot[7], 3'b000};    // the first row of next_slot's page
// in the flash: the row of `slot`, the word being read, a row of the page to erase
wire [8:0] record_row = FIRST_ROW + slot_row;
wire [5:0] read_word  = {slot_record, word_idx};
wire [8:0] erase_row  = FIRST_ROW + next_page_row;    // never the newest record's page

// ============================================================ the record read
// its settings: word 2's part, already decoded, and word 1
wire settings_pkg::settings_t rec_settings = {rec_high, rec_w1};
// usable when its magic, constant field and check word are right, and its levels are
// ones the menu can show
wire levels_ok = (rec_settings.backlight      <= settings_pkg::LEVEL_MAX) &&
                 (rec_settings.contrast       <= settings_pkg::LEVEL_MAX) &&
                 (rec_settings.saturation     <= settings_pkg::LEVEL_MAX) &&
                 (rec_settings.gamma          <= settings_pkg::LEVEL_MAX) &&
                 (rec_settings.scanline_level <= settings_pkg::LEVEL_MAX);
wire rec_ok    = rec_magic_ok && rec_const_ok && (rec_check == CHECK_XOR) && levels_ok;
// sequence numbers wrap round at 65536. A record is newer when it's ahead by less than
// half of that, which is when the difference, read as a signed number, is positive
wire rec_newer = !found || ($signed(rec_seq - best_seq) > 0);

// ============================================================ the record to program
wire save_now  = i_save && ready_r && ENABLE_WRITE && !(valid_r && i_save_settings == settings_r);

wire [SETTINGS_BITS-1:0] pending_coded = old_record_coding(pending);
wire [31:0]              new_w0        = {MAGIC, best_seq + 16'd1};
wire [31:0]              new_w1        = pending_coded[LOW_BITS-1:0];
wire [31:0]              new_w2        = {W2_CONST, pending_coded[SETTINGS_BITS-1:LOW_BITS]};
wire [31:0]              new_w3        = new_w0 ^ new_w1 ^ new_w2 ^ CHECK_XOR;
// the word flash_program asks for
logic [31:0] new_word;
always_comb begin : record_word
    case (program_word_idx)
        2'd0: new_word = new_w0;
        2'd1: new_word = new_w1;
        2'd2: new_word = new_w2;
        2'd3: new_word = new_w3;
    endcase
end

// a word read: word 2's settings bits, decoded
wire [SETTINGS_BITS-1:0] dout_decoded = old_record_coding({dout[HIGH_BITS-1:0], 32'd0});

// ============================================================ the flash and its operations
wire read_start  = (flash_state == FLASH_READ_START);
wire erase_start = (flash_state == FLASH_SAVE) && !next_erased;
// the record is programmed straight after its page's erase, or without one
wire program_start = (flash_state == FLASH_PROGRAM_START) ||
                     ((flash_state == FLASH_ERASING) && erase_done);

flash_read u_read (
    .i_clk   (i_clk),
    .i_start (read_start),
    .i_xadr  (record_row),
    .i_yadr  (read_word),
    .o_done  (read_done),
    .o_xadr  (read_xadr),
    .o_yadr  (read_yadr),
    .o_xe    (read_xe),
    .o_ye    (read_ye),
    .o_se    (read_se)
);

flash_erase u_erase (
    .i_clk   (i_clk),
    .i_start (erase_start),
    .i_xadr  (erase_row),
    .o_done  (erase_done),
    .o_xadr  (erase_xadr),
    .o_xe    (erase_xe),
    .o_erase (erase_erase),
    .o_nvstr (erase_nvstr)
);

flash_program u_program (
    .i_clk      (i_clk),
    .i_start    (program_start),
    .i_xadr     (record_row),
    .i_record   (slot_record),
    .o_word_idx (program_word_idx),
    .i_word     (new_word),
    .o_done     (program_done),
    .o_xadr     (program_xadr),
    .o_yadr     (program_yadr),
    .o_din      (program_din),
    .o_xe       (program_xe),
    .o_ye       (program_ye),
    .o_prog     (program_prog),
    .o_nvstr    (program_nvstr)
);

// one operation at a time has the pins: its XE says which. An idle one holds its
// strobes low
wire [8:0] xadr  = erase_xe ? erase_xadr : program_xe ? program_xadr : read_xadr;
wire [5:0] yadr  = program_xe ? program_yadr : read_yadr;
wire       xe    = read_xe || erase_xe || program_xe;
wire       ye    = read_ye || program_ye;
wire       nvstr = erase_nvstr || program_nvstr;

FLASH608K u_flash (
    .DOUT  (dout),
    .DIN   (program_din),
    .XADR  (xadr),
    .YADR  (yadr),
    .XE    (xe),
    .YE    (ye),
    .SE    (read_se),
    .ERASE (erase_erase),
    .PROG  (program_prog),
    .NVSTR (nvstr)
);

// ============================================================ what to read, erase, program
always_ff @(posedge i_clk) begin : settings_sequencer
    case (flash_state)
        FLASH_IDLE: begin
            if (i_start) begin
                slot          <= 8'd0;
                word_idx      <= 2'd0;
                found         <= 1'b0;
                checking_next <= 1'b0;
                flash_state   <= FLASH_READ_START;
            end else if (save_now) begin
                pending     <= i_save_settings;
                flash_state <= FLASH_SAVE;
            end
        end

        // ---- boot: the record in `slot`, a word at a time
        FLASH_READ_START: begin
            flash_state <= FLASH_READ_WAIT;
        end
        FLASH_READ_WAIT: begin
            if (read_done) begin
                rec_check <= (word_idx == 2'd0) ? dout : rec_check ^ dout;
                case (word_idx)
                    2'd0: begin
                        rec_seq      <= dout[15:0];
                        rec_magic_ok <= (dout[31:16] == MAGIC);
                        rec_erased   <= (dout == 32'd0) || (&dout);
                    end
                    2'd1: begin
                        rec_w1 <= dout;
                    end
                    2'd2: begin
                        rec_high     <= dout_decoded[SETTINGS_BITS-1:LOW_BITS];
                        rec_const_ok <= (dout[31:HIGH_BITS] == W2_CONST);
                    end
                    2'd3: begin
                        // the check word: it only goes into rec_check
                    end
                endcase
                if (word_idx == 2'd3) begin
                    flash_state <= FLASH_CHECK_RECORD;
                end else begin
                    word_idx    <= word_idx + 2'd1;
                    flash_state <= FLASH_READ_START;
                end
            end
        end
        FLASH_CHECK_RECORD: begin
            word_idx <= 2'd0;
            if (checking_next) begin
                // not erased (a save cut by a power cut, say): the next save erases and
                // uses the other page, never the one holding the newest record
                next_erased <= rec_erased;
                if (!rec_erased) begin
                    next_slot <= other_page;
                end
                flash_state <= FLASH_SCAN_DONE;
            end else begin
                if (rec_ok && rec_newer) begin
                    found     <= 1'b1;
                    best_slot <= slot;
                    best_seq  <= rec_seq;
                    settings_r <= rec_settings;
                end
                flash_state <= FLASH_NEXT_SLOT;
            end
        end
        FLASH_NEXT_SLOT: begin
            if (slot != LAST_SLOT) begin
                slot        <= slot + 8'd1;
                flash_state <= FLASH_READ_START;
            end else if (found && !best_last) begin
                // check that the slot after the newest record is still erased
                slot          <= best_slot + 8'd1;
                next_slot     <= best_slot + 8'd1;
                checking_next <= 1'b1;
                flash_state   <= FLASH_READ_START;
            end else begin
                // the other page, or the very first save: erase first
                next_slot   <= found ? other_page : 8'd0;
                next_erased <= 1'b0;
                flash_state <= FLASH_SCAN_DONE;
            end
        end
        FLASH_SCAN_DONE: begin
            ready_r     <= 1'b1;
            valid_r     <= found;
            flash_state <= FLASH_IDLE;
        end

        // ---- save: the record goes to next_slot
        FLASH_SAVE: begin
            slot <= next_slot;
            if (next_erased) begin
                flash_state <= FLASH_PROGRAM_START;
            end else begin
                flash_state <= FLASH_ERASING;
            end
        end
        FLASH_ERASING: begin
            if (erase_done) begin
                flash_state <= FLASH_PROGRAMMING;
            end
        end
        FLASH_PROGRAM_START: begin
            flash_state <= FLASH_PROGRAMMING;
        end
        FLASH_PROGRAMMING: begin
            if (program_done) begin
                // the new record is the newest; the next slot follows it in its page
                found       <= 1'b1;
                valid_r     <= 1'b1;
                settings_r       <= pending;
                best_slot   <= slot;
                best_seq    <= best_seq + 16'd1;
                next_slot   <= slot + 8'd1;
                next_erased <= !slot_last;
                flash_state <= FLASH_IDLE;
            end
        end
        default: begin
            // the six values of flash_state that aren't states
            flash_state <= FLASH_IDLE;
        end
    endcase
end

// ============================================================ outputs
assign o_ready    = ready_r;
assign o_valid    = valid_r;
assign o_settings = settings_r;
assign o_busy     = (flash_state != FLASH_IDLE);      // combinational

endmodule
