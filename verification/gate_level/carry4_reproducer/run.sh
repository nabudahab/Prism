#!/bin/sh
# Simulate carry4_tb with Vivado's simulator and the CARRY4 timing model from
# simprims_ver. The commands write their snapshot and logs to a temporary
# directory. carry4_tb prints PASS or a $fatal message with the stale O value;
# the script exits 1 without PASS, because xsim exits 0 after $fatal.
set -e
here=$(cd "$(dirname "$0")" && pwd)
vivado=$(dirname "$(dirname "$(readlink -f "$(command -v xvlog)")")")
work=$(mktemp -d)
cd "$work"
xvlog -sv "$here/carry4_tb.sv" "$vivado/data/verilog/src/glbl.v"
# Slow-corner delays; interconnect and cell path pulses all pass.
xelab -debug off --timescale 1ns/1ps -L simprims_ver -L secureip \
    --maxdelay -transport_int_delays -pulse_int_r 0 -pulse_int_e 0 -pulse_r 0 -pulse_e 0 \
    -sdfmax "/carry4_tb=$here/carry4_tb.sdf" work.carry4_tb work.glbl -s carry4_tb
xsim carry4_tb -R | tee carry4_tb.log
echo "Logs: $work"
grep -q '^PASS:' carry4_tb.log
