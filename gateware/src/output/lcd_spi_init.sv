// -----------------------------------------------------------------------------
// lcd_spi_init: initialises the NV3052C panel over 3-wire 9-bit SPI
//
// clock: i_clk is the 25 MHz oscillator; the sequencer steps at i_clk / 16
//
// the sequence: the vendor's init sequence (tools/lcd_init_rom.vh), which
// tools/osd_gen.py packs into the OSD's layout RAM,
// read here through that RAM's second port (o_rom_addr -> i_rom_data one clock later).
// osd_gen.py also inserts the VGH / VGL pump writes (0x99 = 0x54, 15 V; 0x9B = 0x5B,
// -13 V) after the page-1 0x27 write; the panel runs in DE mode with the vendor's
// 0x23 - 0x27 values (A2 0C 06 14 14)
//
// a ROM word is its kind and two bytes (rom_word_t):
//   a pair: a command (the first byte), then its data byte (the second)
//   a delay: of as many milliseconds as the first byte says
//   the end
//   a page select: of the page in the second byte, sent as three pairs FF 30, FF 52,
//     FF page (one word, not three)
//
// how it works:
//   1. reset: RES high 100 ms, low 100 ms, high 100 ms
//   2. for each ROM word: send its entries as 9-bit SPI words, MSB first, the first bit
//      0 for a command and 1 for data; CS goes low for each word
//   3. one override at run time: page 0's 0x36 MADCTL takes i_madctl. The vendor's
//      0x0A is BGR + SS (source scan right to left); 0x09, BGR + GS (gate scan bottom
//      to top), turns the picture by 180 degrees (NV3052CGRB V01 5.2.21). The page is
//      tracked from the FF writes
//   4. o_done stays high once the end is reached
// i_start (one clock) restarts from the hardware reset, so a new set of values always
// starts from a clean panel
// -----------------------------------------------------------------------------

module lcd_spi_init #(
    parameter CLK_FREQ = 31_250_000,
    parameter MS_DIV   = 1                 // simulation: divide every delay
)(
    input  wire        i_clk,
    input  wire        i_start,            // one clock
    input  wire [7:0]  i_madctl,           // page 0 register 0x36

    // the sequence in the layout RAM
    output wire [7:0]  o_rom_addr,         // word within the init region
    input  wire [17:0] i_rom_data,

    // to the panel
    output wire        o_spi_res,
    output wire        o_spi_cs,
    output wire        o_spi_clk,
    output wire        o_spi_di,
    output wire        o_done
);

localparam integer TICKS_PER_MS = (CLK_FREQ / 1000) / 16 / MS_DIV;    // ticks at i_clk / 16
localparam integer TICK_BITS    = $clog2(TICKS_PER_MS + 1);
localparam [7:0]   RESET_MS     = 8'd100;                             // each reset phase

// ---- ROM word kinds
typedef enum logic [1:0] {
    KIND_PAIR,
    KIND_DELAY,
    KIND_END,
    KIND_PAGE
} word_kind_t;
// ---- a ROM word (header)
typedef struct packed {
    word_kind_t kind;
    logic [7:0] first;     // a pair's command, a delay's milliseconds
    logic [7:0] second;    // a pair's data byte, the page to select
} rom_word_t;
// ---- entry types, what the sequencer does with one entry
typedef enum logic [1:0] {
    TYPE_DATA,
    TYPE_COMMAND,
    TYPE_DELAY,
    TYPE_END
} entry_type_t;
// ---- panel registers
localparam [7:0] CMD_PAGE   = 8'hFF;    // page select, with the keys 30h, 52h
localparam [7:0] PAGE_KEY1  = 8'h30;
localparam [7:0] PAGE_KEY2  = 8'h52;
localparam [7:0] CMD_MADCTL = 8'h36;

// ---- states
typedef enum logic [3:0] {
    INIT_RESET_HIGH,     // RES high 100 ms
    INIT_RESET_LOW,      // RES low 100 ms
    INIT_RESET_RELEASE,  // RES high 100 ms
    INIT_NEXT_ENTRY,     // the next entry: send it, wait, or finish
    INIT_SELECT,         // CS low
    INIT_BIT_LOW,        // data out, SCL low
    INIT_BIT_HIGH,       // SCL high: the panel samples
    INIT_DELAY,
    INIT_DONE,
    INIT_IDLE            // until i_start
} seq_state_t;

// ---- timing
logic [3:0]           tick_div = 4'd0;
logic [TICK_BITS-1:0] ms_ticks = {TICK_BITS{1'b0}};    // ticks within the current ms

// ---- sequencer
seq_state_t seq_state = INIT_IDLE;
logic [7:0] ms_count  = 8'd0;    // reset phases count up, delays count down
logic [7:0] word_idx  = 8'd0;    // ROM word
logic       pair_data = 1'b0;    // the second entry (the data byte) of a pair
// a page-select word sends six entries: FF 30, FF 52, FF page. The even ones are the
// command FF, the odd ones its data
localparam [2:0] PAGE_ENTRY_KEY1       = 3'd1;
localparam [2:0] PAGE_ENTRY_KEY2       = 3'd3;
localparam [2:0] PAGE_ENTRY_LAST       = 3'd5;
logic [2:0]      page_entry            = 3'd0;
wire             page_entry_is_command = !page_entry[0];
logic [8:0]      shift                 = 9'd0;
logic [3:0]      bits_left             = 4'd0;
logic [7:0]      last_cmd              = 8'h00;
logic [1:0]      page                  = 2'd0;
logic            start_pending         = 1'b0;    // i_start seen, taken at the next tick
logic            spi_res_r             = 1'b1;
logic            spi_cs_r              = 1'b1;
logic            spi_clk_r             = 1'b1;
logic            spi_di_r              = 1'b1;
logic            done_r                = 1'b0;

// ---- the entry being processed
entry_type_t entry_type;
logic [7:0]  entry_value;

rom_word_t word;
assign word = rom_word_t'(i_rom_data);
// its two bytes, by what they are in each kind of word
wire [7:0] word_command  = word.first;
wire [7:0] word_data     = word.second;
wire [7:0] word_delay_ms = word.first;
wire [7:0] word_page     = word.second;

always_comb begin : entry_decode
    case (word.kind)
        KIND_PAIR: begin
            if (pair_data) begin
                entry_type  = TYPE_DATA;
                entry_value = word_data;
            end else begin
                entry_type  = TYPE_COMMAND;
                entry_value = word_command;
            end
        end
        KIND_DELAY: begin
            entry_type  = TYPE_DELAY;
            entry_value = word_delay_ms;
        end
        KIND_PAGE: begin
            if (page_entry_is_command) begin
                entry_type  = TYPE_COMMAND;
                entry_value = CMD_PAGE;
            end else begin
                entry_type = TYPE_DATA;
                case (page_entry)
                    PAGE_ENTRY_KEY1: entry_value = PAGE_KEY1;
                    PAGE_ENTRY_KEY2: entry_value = PAGE_KEY2;
                    default:         entry_value = word_page;
                endcase
            end
        end
        KIND_END: begin
            entry_type  = TYPE_END;
            entry_value = 8'h00;
        end
    endcase
end

// the data byte as sent: MADCTL on page 0 is ours
wire [7:0] data_value = (page == 2'd0 && last_cmd == CMD_MADCTL) ? i_madctl : entry_value;
// the 9-bit word: its first bit is 0 for a command and 1 for data
wire [8:0] spi_word   = (entry_type == TYPE_COMMAND) ? {1'b0, entry_value} : {1'b1, data_value};

wire tick         = (tick_div == 4'd0);
wire ms_end       = (ms_ticks == TICKS_PER_MS - 1);
wire delay_starts = (seq_state == INIT_NEXT_ENTRY) && (entry_type == TYPE_DELAY);

always_ff @(posedge i_clk) begin : tick_divider
    tick_div <= tick_div + 4'd1;
end

// counts ticks to 1 ms; a restart or a new delay starts a fresh ms
always_ff @(posedge i_clk) begin : ms_timer
    if (tick) begin
        if (start_pending || delay_starts) begin
            ms_ticks <= {TICK_BITS{1'b0}};
        end else if (ms_end) begin
            ms_ticks <= {TICK_BITS{1'b0}};
        end else begin
            ms_ticks <= ms_ticks + 1'b1;
        end
    end
end

// i_start is remembered until the sequencer takes it at the next tick
always_ff @(posedge i_clk) begin : restart_request
    if (i_start) begin
        start_pending <= 1'b1;
    end else if (tick) begin
        start_pending <= 1'b0;
    end
end

// o_done: high from the end of the sequence until the next i_start
always_ff @(posedge i_clk) begin : done_flag
    if (i_start) begin
        done_r <= 1'b0;
    end else if (tick) begin
        if (start_pending) begin
            done_r <= 1'b0;
        end else if (seq_state == INIT_DONE) begin
            done_r <= 1'b1;
        end
    end
end

// one more millisecond of a reset phase; after RESET_MS of them, on to next_state
task automatic reset_phase(input seq_state_t next_state);
    begin
        if (ms_end) begin
            if (ms_count == RESET_MS - 8'd1) begin
                ms_count  <= 8'd0;
                seq_state <= next_state;
            end else begin
                ms_count <= ms_count + 8'd1;
            end
        end
    end
endtask

always_ff @(posedge i_clk) begin : sequencer
    if (tick) begin
        if (start_pending) begin
            seq_state     <= INIT_RESET_HIGH;
            ms_count      <= 8'd0;
            word_idx      <= 8'd0;
            pair_data     <= 1'b0;
            page_entry    <= 3'd0;
            page          <= 2'd0;
            last_cmd      <= 8'h00;
            spi_res_r     <= 1'b1;
            spi_cs_r      <= 1'b1;
            spi_clk_r     <= 1'b1;
            spi_di_r      <= 1'b1;
        end else begin
            case (seq_state)
                INIT_RESET_HIGH: begin
                    spi_res_r <= 1'b1;
                    reset_phase(INIT_RESET_LOW);
                end
                INIT_RESET_LOW: begin
                    spi_res_r <= 1'b0;
                    reset_phase(INIT_RESET_RELEASE);
                end
                INIT_RESET_RELEASE: begin
                    spi_res_r <= 1'b1;
                    reset_phase(INIT_NEXT_ENTRY);
                end

                INIT_NEXT_ENTRY: begin
                    spi_cs_r  <= 1'b1;
                    spi_clk_r <= 1'b1;
                    if (entry_type == TYPE_END) begin
                        seq_state <= INIT_DONE;
                    end else if (entry_type == TYPE_DELAY) begin
                        ms_count  <= entry_value;
                        word_idx  <= word_idx + 8'd1;
                        seq_state <= INIT_DELAY;
                    end else begin
                        if (entry_type == TYPE_COMMAND) begin
                            last_cmd <= entry_value;
                        end else if (last_cmd == CMD_PAGE && entry_value[7:2] == 6'd0) begin
                            page <= entry_value[1:0];
                        end
                        shift     <= spi_word;
                        bits_left <= 4'd9;
                        seq_state <= INIT_SELECT;
                    end
                end

                // one 9-bit word
                INIT_SELECT: begin
                    spi_cs_r  <= 1'b0;
                    seq_state <= INIT_BIT_LOW;
                end
                INIT_BIT_LOW: begin
                    spi_di_r  <= shift[8];
                    spi_clk_r <= 1'b0;
                    seq_state <= INIT_BIT_HIGH;
                end
                INIT_BIT_HIGH: begin
                    spi_clk_r <= 1'b1;
                    shift     <= {shift[7:0], 1'b0};
                    if (bits_left != 4'd1) begin
                        bits_left <= bits_left - 4'd1;
                        seq_state <= INIT_BIT_LOW;
                    end else begin
                        // the word is out: the next entry of this ROM word, or the next word
                        if (word.kind == KIND_PAGE) begin
                            if (page_entry == PAGE_ENTRY_LAST) begin
                                page_entry <= 3'd0;
                                word_idx   <= word_idx + 8'd1;
                            end else begin
                                page_entry <= page_entry + 3'd1;
                            end
                        end else if (!pair_data) begin
                            pair_data <= 1'b1;
                        end else begin
                            pair_data <= 1'b0;
                            word_idx  <= word_idx + 8'd1;
                        end
                        seq_state <= INIT_NEXT_ENTRY;
                    end
                end

                INIT_DELAY: begin
                    if (ms_count == 8'd0) begin
                        seq_state <= INIT_NEXT_ENTRY;
                    end else if (ms_end) begin
                        ms_count <= ms_count - 8'd1;
                    end
                end
                INIT_DONE: begin
                    spi_cs_r  <= 1'b1;
                    spi_clk_r <= 1'b1;
                end
                default: begin
                    // INIT_IDLE (and the values of seq_state that aren't states): wait
                    // for i_start
                end
            endcase
        end
    end
end

assign o_rom_addr = word_idx;
assign o_spi_res  = spi_res_r;
assign o_spi_cs   = spi_cs_r;
assign o_spi_clk  = spi_clk_r;
assign o_spi_di   = spi_di_r;
assign o_done     = done_r;

endmodule
