# Pin assignments for RealDigital Urbana V2I1 are from the RealDigital master XDC and schematic. See LICENSE.
# FT2232H channel B TXD (BDBUS0, net UART_TXD) drives the FPGA receive pin.
set_property -dict {PACKAGE_PIN B16 IOSTANDARD LVCMOS33} [get_ports uart_rx]
