#!/bin/bash
# Simulate the RX link recovery of dcmac_reset_ctrl (xsim, Vivado on PATH).
#   sim/run_tb.sh [work dir]
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
W=${1:-$here/work}
mkdir -p "$W" && cd "$W"
xvlog -sv "$here/../hdl/dcmac_reset_ctrl.sv" "$here/tb_dcmac_reset_ctrl.sv" > xvlog.log
xvlog "$XILINX_VIVADO/data/verilog/src/glbl.v" >> xvlog.log
xelab -L xpm -debug off -timescale 1ns/1ps tb_dcmac_reset_ctrl glbl -s tb > xelab.log
xsim tb -R | tee xsim.log | grep -E 'PASS|FAIL|VIOLATION|note|RESULT|S[0-9]:|reset sequence'
grep -q '^TB PASS' xsim.log
