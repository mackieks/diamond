// black boxes of the Gowin primitives the compared modules instance, for sim/equiv.sh
module FLASH608K (
    output [31:0] DOUT,
    input  [31:0] DIN,
    input  [8:0]  XADR,
    input  [5:0]  YADR,
    input         XE,
    input         YE,
    input         SE,
    input         ERASE,
    input         PROG,
    input         NVSTR
);
endmodule

module OSC (
    output OSCOUT
);
    parameter FREQ_DIV = 100;
    parameter DEVICE = "GW1N-4";
endmodule

module ODDR (
    output Q0,
    output Q1,
    input  D0,
    input  D1,
    input  TX,
    input  CLK
);
    parameter INIT = 1'b0;
    parameter TXCLK_POL = 1'b0;
endmodule

// a module that sim/equiv.sh treats as a box (see sim/equiv_boxes.py): all its inputs in,
// all its outputs out. ID names the module
module box_bits (
    input  [NI-1:0] i,
    output [NO-1:0] o
);
    parameter NI = 1;
    parameter NO = 1;
    parameter ID = "";
endmodule
