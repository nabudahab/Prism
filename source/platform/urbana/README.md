# RealDigital Urbana board contracts

The platform binds the Urbana's 100-MHz oscillator, static CPU clocks and board
pins to a system. The FPGA is a Spartan-7 XC7S50 in the CSGA324 package.
[FPGA steps](../../../docs/fpga.md) cover building and programming;
[manifest keys](../../../docs/manifests.md#system) describe bindings.
[`verification/configs/system_urbana.toml`](../../../verification/configs/system_urbana.toml)
is a system manifest for this board.

## Part and speed grade

`part = "xc7s50csga324-1"` follows RealDigital's
[Urbana DDR test project](https://www.realdigital.org/downloads/45eb12d2b629dc443b954667cae7b9b3.txt),
which creates its project for `xc7s50csga324-1`. The board documents name the
device without a speed grade. A faster -2 device also meets -1 timing, so
timing checked for -1 holds on either grade. The clock values follow the -1 MMCM limits in
[DS189](https://docs.amd.com/r/en-US/ds189-spartan-7-data-sheet/MMCM-Switching-Characteristics):
a VCO of 600–1200 MHz.

## Reset

The board has no dedicated reset button; the platform uses BTN0. BTN0 reads
high while pressed, so `reset_active = "high"`: hold BTN0 to reset every SoC,
and release it to start the boot service. The other buttons, BTN1–BTN3, form
the `buttons` resource.

## Pin constraints

The build reads the pin fragments listed in [platform.toml](platform.toml).
Each assignment matches RealDigital's
[Urbana master XDC](https://www.realdigital.org/downloads/1f07b1146ec59e165634a5b6c782a17d.txt)
("URBANA BOARD CONSTRAINTS V2I1", SHA-256
`cffacac8a62db03721e2c155e4be7c7d04c9775ab6eae773078cf9742c063f48`), linked from
the [Urbana product page](https://www.realdigital.org/hardware/urbana), and the
Urbana V2I1 schematic, except for JB2. The master XDC gives JB2_P and JB2_N the
pins of JA2_P and JA2_N (H13, H14). The schematic's bank 15 places JB2_P on K14
and JB2_N on J15, and `pins/jb.xdc` uses those pins. [pins/LICENSE](pins/LICENSE)
records the sources and their notices.

| Resource | Width | Pins | I/O standard |
| --- | --- | --- | --- |
| Clock `CLK_100MHZ` | 1 | N15 | LVCMOS33 |
| Reset `BTN0` | 1 | J2 | LVCMOS25 |
| `buttons` | 3 | BTN1–BTN3 | LVCMOS25 |
| `switches` | 16 | SW0–SW15 | LVCMOS25 |
| `leds` | 16 | LD0–LD15 | LVCMOS33 |
| `uart_rx`, `uart_tx` | 1 each | B16, A16 | LVCMOS33 |
| `ja`, `jb` | 8 each | Header J1 | LVCMOS33 |

Bank 35 holds the buttons and switches and runs at 2.5 V. Banks 14 and 15 hold
the clock, LEDs, USB-UART and header J1 and run at 3.3 V. Bank 0 and CFGBVS are
tied to 3.3 V, so `[configuration_properties]` sets `CFGBVS = "VCCO"` and
`CONFIG_VOLTAGE = "3.3"`.

The USB-UART is channel B of the board's FT2232H. Its TXD output (net UART_TXD)
drives `uart_rx` on B16, and `uart_tx` on A16 drives its RXD input (net
UART_RXD); the net names describe the FT2232H side.

## Header J1

Header J1 is a 2×15 connector that carries the Pmod A and Pmod B signals. Each
signal passes through a 200-Ω series resistor. Bit `n` of `ja` and `jb` is the
signal in this table; the header pin numbers come from the schematic.

| Bit | `ja` signal | J1 pin | `jb` signal | J1 pin |
| --- | --- | --- | --- | --- |
| 0 | JA1_P | 1 | JB1_P | 10 |
| 1 | JA1_N | 2 | JB1_N | 11 |
| 2 | JA2_P | 3 | JB2_P | 12 |
| 3 | JA2_N | 4 | JB2_N | 13 |
| 4 | JA3_P | 30 | JB3_P | 21 |
| 5 | JA3_N | 29 | JB3_N | 20 |
| 6 | JA4_P | 28 | JB4_P | 19 |
| 7 | JA4_N | 27 | JB4_N | 18 |

J1 pins 5, 14, 17 and 26 are ground; pins 6, 15, 16 and 25 supply 3.3 V. Use
3.3-V-compatible logic and identify pin 1 on your board before wiring.
