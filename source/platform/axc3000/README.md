# Arrow AXC3000 board contracts

The platform binds the AXC3000's 25-MHz oscillator, IOPLL clock domains, Reset Release IP and board pins to a system. The FPGA is an Altera Agilex 3 `A3CY100BM16AE7S`. [FPGA steps](../../../docs/fpga.md) cover building and programming; [manifest keys](../../../docs/manifests.md#system) describe bindings. [`verification/configs/system_axc3000.toml`](../../../verification/configs/system_axc3000.toml) is a system manifest for this board.

## Clock and reset

`CLK_25M_C` (PIN_A7, 1.2-V) supplies the 25-MHz reference clock. Domains at 25 MHz use it directly; other requested rates use `altera_iopll` outputs at rates of `1200 / N` MHz for integer `N` in 3..120 (up to 7 generated domains).

`USER_BTN` (PIN_A12, 1.2-V, weak pull-up) is active-low (`reset_active = "low"`). The board adapter also instantiates `altera_s10_user_rst_clkgate` so `ninit_done` holds the IOPLL and every domain reset asserted until Agilex 3 device initialization completes.

## Pin constraints

Pin locations, I/O standards and SDM/power configuration assignments follow Arrow's [AXC3000 reference design](https://github.com/ArrowElectronics/refdes-agilex3). The build reads the `.qsf` fragments listed in [platform.toml](platform.toml).

| Resource | Width | Pins | I/O standard |
| --- | --- | --- | --- |
| Clock `CLK_25M_C` | 1 | A7 | 1.2-V |
| Reset `USER_BTN` | 1 | A12 | 1.2-V (pull-up) |
| `uart_rx`, `uart_tx` | 1 each | AG23, AG24 | 3.3-V LVCMOS |
| `leds` | 4 | AG21 (LED1), AH22/AK21/AK20 (RGB) | 3.3-V LVCMOS |
| `switches` | 2 | A14, A13 | 1.2-V (pull-up) |
| `i2c_scl`, `i2c_sda` | 1 each | AH25, AK26 | 3.3-V LVCMOS |
| `accel_int` | 2 | AK24, AJ25 | 3.3-V LVCMOS |
| `mkr_d` | 15 | Arduino MKR D0–D14 | 3.3-V LVCMOS |
| `mkr_ain` | 7 | Arduino MKR A0–A6 | 3.3-V LVCMOS |

LED1 and the RGB channels light when their pin is low, so a GPIO bit of 1 turns its LED off.
A DIP switch reads 0 in its ON position and 1 when open.

`i2c_scl` and `i2c_sda` reach the accelerometer, an LIS3DH, at 7-bit address `0x18`. Other board
devices share this bus and acknowledge addresses `0x08`–`0x0e` and `0x48`–`0x4e`. Write only to the
address of a device you have identified.
