# Pin assignments for RealDigital Urbana V2I1 are from the RealDigital master XDC and schematic. See LICENSE.
# The FPGA transmit pin drives FT2232H channel B RXD (BDBUS1, net UART_RXD).
set_property -dict {PACKAGE_PIN A16 IOSTANDARD LVCMOS33} [get_ports uart_tx]
