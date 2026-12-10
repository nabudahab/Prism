# Pin assignments for RealDigital Urbana V2I1 are from the RealDigital master XDC and schematic. See LICENSE.
# BTN1-BTN3 (bank 35, 2.5 V) in bits 0-2; BTN0 is the reset in clock_reset.xdc. A pressed button reads high.
set_property -dict {PACKAGE_PIN J1 IOSTANDARD LVCMOS25} [get_ports {btn[0]}]
set_property -dict {PACKAGE_PIN G2 IOSTANDARD LVCMOS25} [get_ports {btn[1]}]
set_property -dict {PACKAGE_PIN H2 IOSTANDARD LVCMOS25} [get_ports {btn[2]}]
