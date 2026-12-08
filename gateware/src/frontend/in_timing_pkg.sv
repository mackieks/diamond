// -----------------------------------------------------------------------------
// in_timing_pkg: what in_timing's measurements mean to the modules that read them
// -----------------------------------------------------------------------------

package in_timing_pkg;

// "no line yet": a field's first active line, and its DE start, read this until the
// field has had an active line
localparam [9:0] NO_LINE = 10'h3FF;

endpackage
