# Pin assignments for RealDigital Urbana V2I1 are from the RealDigital master XDC and schematic. See LICENSE.
# 100-MHz oscillator on MRCC pin N15 (bank 14, 3.3 V); BTN0 (bank 35, 2.5 V) reads high while pressed.
set_property -dict {PACKAGE_PIN N15 IOSTANDARD LVCMOS33} [get_ports CLK_100MHZ]
create_clock -name board_clk -period 10.000 [get_ports CLK_100MHZ]
set_property -dict {PACKAGE_PIN J2 IOSTANDARD LVCMOS25} [get_ports BTN0]
