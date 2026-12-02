# Pin locations for Nexys Video Rev A are from Digilent's master XDC. See LICENSE.
# JXADC contacts 2/8 carry VAUX0 P/N in bank 15, supplied by VADJ (default 1.2 V).
# LVCMOS12 matches the slide switches in this bank; UG480 requires a compatible
# IOSTANDARD for analog inputs without changing their analog range (docs/adc.md).
set_property -dict {PACKAGE_PIN H13 IOSTANDARD LVCMOS12} [get_ports {jxadc[0]}]
set_property -dict {PACKAGE_PIN G13 IOSTANDARD LVCMOS12} [get_ports {jxadc[1]}]
