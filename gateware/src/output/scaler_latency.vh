// how many clk_lcd cycles the scaler takes from go to its first pixel, shared by
// scaler.sv (which has that many stages) and out_ctrl.sv (which starts each line that
// early, as LEAD). Change it only together with the scaler's stages: sim/run_top.sh
// checks that the first pixel still lands HS + HBP (180 / 56) clocks after HSync
`ifndef SCALER_LATENCY
`define SCALER_LATENCY 12
`endif
