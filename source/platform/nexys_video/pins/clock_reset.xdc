# Pin assignments for Nexys Video Rev A are from Digilent's master XDC. See LICENSE.
# Nexys Video Rev A: 100-MHz oscillator and active-low CPU reset button.
set_property -dict {PACKAGE_PIN R4 IOSTANDARD LVCMOS33} [get_ports CLK_100MHZ]
create_clock -name board_clk -period 10.000 [get_ports CLK_100MHZ]
set_property -dict {PACKAGE_PIN G4 IOSTANDARD LVCMOS15} [get_ports CPU_RESETN]
