// -----------------------------------------------------------------------------
// line_store_pkg: the line store's size and the word it holds, for the modules that
// write it, read it and keep track of what's in it
// -----------------------------------------------------------------------------

package line_store_pkg;

// source lines in the ring: a line's slot is its index mod STORE_LINES
localparam integer STORE_LINES = 32;
// pixel pairs a slot has room for (a 720-pixel line uses 360)
localparam integer SLOT_PAIRS  = 384;

// one word of the store: two pixels and the chroma they share. Pair p of a line holds
// pixels 2p and 2p + 1
typedef struct packed {
    logic [7:0] y0;    // luma of the pair's first pixel
    logic [7:0] y1;    // ... and of its second
    logic [7:0] cb;
    logic [7:0] cr;
} pair_t;

endpackage
