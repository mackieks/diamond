// -----------------------------------------------------------------------------
// settings_boot: reads the stored settings once at power-up, and passes requests to
// save them on to settings_flash
//
// clock: i_clk is the 25 MHz oscillator. i_save_toggle comes from clk_lcd
//
// how it works:
//   1. o_flash_start is high for the first clock: settings_flash scans the flash
//   2. when the scan is done, o_boot pulses and o_booted stays high: the rest of the
//      design (the PLL, the panel's init) starts only now, so a stored panel type
//      applies from the first frame. If a record was found, o_boot_load says so in the
//      same clock, and o_load_toggle flips to make the menu take the stored settings
//   3. Save & Exit in the menu (a toggle from clk_lcd) or a panel switch from KEY
//      becomes a one-clock o_flash_save
// -----------------------------------------------------------------------------

module settings_boot (
    input  wire i_clk,

    // settings_flash
    output wire o_flash_start,       // one clock, at power-up
    input  wire i_flash_ready,       // the scan is done
    input  wire i_flash_valid,       // it found a record
    output wire o_flash_save,        // one clock: store the settings

    // to the rest of the design
    output wire o_booted,            // the scan is done (stays high)
    output wire o_boot,              // one clock, as o_booted rises
    output wire o_boot_load,         // in the clock before o_boot: a stored record applies
    output wire o_load_toggle,       // flips when the menu should take the stored settings

    // save requests
    input  wire i_save_toggle,       // Save & Exit (clk_lcd)
    input  wire i_key_save           // one clock: a KEY panel switch is to be stored
);

logic flash_start_r = 1'b1;
logic booted_r      = 1'b0;
logic boot_r        = 1'b0;
logic load_toggle_r = 1'b0;
logic flash_save_r  = 1'b0;
wire  save_pulse;

wire scan_just_done = i_flash_ready && !booted_r;

always_ff @(posedge i_clk) begin : boot_from_flash
    boot_r        <= 1'b0;
    flash_start_r <= 1'b0;
    if (scan_just_done) begin
        booted_r <= 1'b1;
        boot_r   <= 1'b1;
        if (i_flash_valid) begin
            load_toggle_r <= ~load_toggle_r;
        end
    end
end

sync_toggle u_save_sync (
    .i_clk    (i_clk),
    .i_toggle (i_save_toggle),
    .o_pulse  (save_pulse)
);

always_ff @(posedge i_clk) begin : save_request
    flash_save_r <= save_pulse || i_key_save;
end

assign o_flash_start = flash_start_r;
assign o_flash_save  = flash_save_r;
assign o_booted      = booted_r;
assign o_boot        = boot_r;
// combinational: the stored panel type is taken in the clock the scan finishes
assign o_boot_load   = scan_just_done && i_flash_valid;
assign o_load_toggle = load_toggle_r;

endmodule
