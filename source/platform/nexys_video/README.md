# Nexys Video board contracts

The platform binds a 100-MHz reference, static CPU clocks, board pins and one
XADC producer to a system. The pin constraints select 3.3 V for the JA, JB and JC
digital Pmod connectors, 1.2 V for the buttons and switches, and 2.5 V for the LEDs.
[FPGA steps](../../../docs/fpga.md) cover building
and programming; [manifest keys](../../../docs/manifests.md#system) describe bindings.

## Pin constraints

The build reads the pin fragments listed in [platform.toml](platform.toml).
The fragments use the assignments in Digilent's
[Nexys Video master XDC](https://github.com/Digilent/digilent-xdc/blob/c8644a9fe31cc803789643124545d56b3bef4600/Nexys-Video-Master.xdc)
and carry the [Digilent MIT notice](pins/LICENSE).

## Open-drain pads

`drive_low` uses an IOBUF with I tied to zero. T releases the pad during reset and
when the drive request is low. O returns the resolved level, including an external
device holding SCL low. Fit external pull-ups to 3.3 V; the platform leaves weak
internal pulls off so bus rise time is determined by the fitted network.

## SPI and QSPI return timing

The SPI RTL samples MISO/DQ on a 100-MHz peripheral edge that raises its SCK
register. Its preceding falling SCK transition launches the peer's next bit.
DIVIDER D separates these edges by D × 10 ns. The physical rising SCK transition
occurs after the internal sample edge; the peer must provide the first bit before
that internal edge and meet CS setup/hold separately.

`board.spi."<soc>.<peripheral>"` requires a physically driven SCK and returning
MISO or DQ pins. `min_divider` is a lower bound on firmware DIVIDER throughout
every transfer; `input_delay_ns` is the maximum device clock-to-data delay plus
outbound SCK and inbound data trace delays. The minimum external delay is
conservatively zero. A larger divider in firmware adds margin. Changing this
bound or delay requires a bitstream rebuild.
SCK uses an always-driven OBUF and parks low during peripheral reset. This keeps
the forwarded clock's propagation on the data path; a reset-controlled tristate
would add a second clock path through its release control.

The constraints derive an SCK clock at the output pad from CLK_100MHZ with
divide-by 2 × min_divider. Its clock path includes FPGA SCK propagation. Input
delays reference its falling edge, following
[AMD UG903](https://docs.amd.com/r/2025.2-English/ug903-vivado-using-constraints/Use-of-set_input_delay-Command-Options).
The receiving registers use CLK_100MHZ. Setup multicycle D and hold multicycle
D−1 move capture to the minimum enabled sample edge and restore the conservative
same-launch hold edge. D=1 uses ordinary single-cycle checks and permits 50-MHz
SCK only when routed timing passes for the specified external delay.

Returned data connects directly to the SPI capture logic, preserving the
peripheral's sample edge without a level-synchronizer delay. These input paths
remain timed; unrelated asynchronous inputs retain their false paths. A passing
bitstream checks the declared external budget. Verify the attached device against
that budget. Firmware must also supply first-bit setup and bus turnaround time.

## Analog input

`board.adc` binds one installed `prism_adc_sample_v1` consumer to `jxadc` and loads
the adapter from [adc/component.toml](adc/component.toml). The adapter and consumer
share the peripheral clock and reset; sample data and tag bypass level samplers.
The XADC divider is 4, giving 25-MHz ADCCLK. The adapter scans its configured
channels continuously and gates delivery with the consumer's enable/channel.

JXADC contact 2 is VAUX0 positive (H13); contact 8 is negative (G13), as specified
by the [Digilent board manual](https://digilent.com/reference/_media/nexys-video/nexys_video_rm.pdf).
Only this pair is exposed by the resource. Dedicated VP/VN are tied to zero in
the generated top; channel 16 reads the connector. Temperature and supply channels
use the same converter. Keep unipolar differential voltage within 0–1 V and the
negative input within 0–0.5 V relative to analog ground; consult
[AMD UG480](https://docs.amd.com/r/en-US/ug480_7Series_XADC) for electrical limits.
LVCMOS12 matches bank 15's default 1.2-V VADJ supply and the slide switches.
Keep each auxiliary input at or below VADJ as well as within the analog limits.

## DDR3 through MiG

The [LiteDRAM core](litedram/README.md) is the other supplied DDR3 controller.
The [MiG adapter](mig/component.toml) connects the 512 MiB DDR3 device to the
SoC in the 80 MHz MiG user clock domain. Its native port transfers eight
16-bit words per command. Byte-offset bit 3 selects the lower or upper eight
bytes of that burst. The adapter submits write data before the command and
uses the native byte mask to preserve the other bytes. The [external RAM
contract](../../../docs/interfaces.md#external-ram-controller) defines the port
that both controllers serve.

Both adapters keep the unused 8 bytes of their last successful 16-byte DDR3
read and answer a read of those bytes from them. This completes in four
user-clock edges on MiG or two on LiteDRAM, counting the first edge with the
request. A write to the same burst discards the kept bytes before it is issued,
including when it writes only some bytes. Reset and reported errors also
discard the spare.

MiG also reads one burst ahead after demands advance across three adjacent bursts.
It can issue read-ahead during a demand read's return, reply or spare hit if
the native command port is ready. A matching demand can use either half, and
the other half becomes the spare. If the prediction is wrong, the next
unrelated read that needs a native command waits for the rest of that return.
Writes can issue while that read is outstanding. A write to its burst discards
its data whether the read is in flight or buffered. Read-ahead stops at the
last installed burst.

MiG reports unaligned and out-of-range beats as address errors. Reset and
address errors discard read-ahead data. Loss of calibration discards both
buffers. A native command or write-data strobe stays asserted until acceptance
or native reset. An accepted native read drains across a warm reset. The native
port has error correction disabled.

The [controller preset](mig/controller.prj) uses the pin map and 1.5 V I/O
standards from [Digilent's Nexys Video board preset](https://github.com/Digilent/vivado-boards/blob/d8d43ed9f3f7e367ee3de82782ed601d88305677/new/board_files/nexys_video/A.0/1.2/mig.prj).
It selects the native interface and strict command ordering. The MiG adapter's
PLL generates the 160 MHz controller input and 200 MHz IDELAY reference from
the board's 100 MHz oscillator. The 320 MHz DDR clock gives a 640 MT/s data rate.
The IP supplies its PHY timing constraints and reserves the XADC for
temperature monitoring. Attribution is in [mig/LICENSE](mig/LICENSE).
