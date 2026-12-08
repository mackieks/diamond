// the user flash's timing in oscillator cycles (25 MHz, 40 ns), for flash_erase.sv and
// flash_program.sv (included inside the module). UG295, the FLASH64KZ table, which
// FLASH608K shares; with margin for the oscillator's +-5 %
localparam [22:0] T_NVS   = 23'd150;          // PROG or ERASE to NVSTR: 6 us
localparam [22:0] T_PGS   = 23'd300;          // NVSTR to the first YE: 12 us
localparam [22:0] T_PROG  = 23'd300;          // YE high for a word: 12 us
localparam [22:0] T_NVH   = 23'd150;          // PROG or ERASE off to NVSTR off: 6 us
localparam [22:0] T_RCV   = 23'd300;          // NVSTR off to the next operation: 12 us
localparam [22:0] T_ERASE = 23'd2_750_000;    // NVSTR high for a page erase: 110 ms (100 - 120)
localparam [22:0] T_SETUP = 23'd2;            // address setup and hold around a strobe
