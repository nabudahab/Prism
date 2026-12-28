# Upload firmware through UART

Send a built application to the [boot service](glossary.md) and confirm that it starts.

## Before you start

- [A programmed board](nexys_video_quickstart.md#2-build-and-program-the-fpga)
- [A built application](nexys_video_quickstart.md#3-build-and-upload-blink)

## 1. Upload an application

Connect J13 to your computer. Prism opens the serial device whose path you pass
in `PORT`, so your account needs read and write access to it. On Linux, list the
serial devices, then unplug and reconnect J13 to identify its entry:

```sh
ls -l /dev/serial/by-id/
```

When opening the device reports `Permission denied`, give your account access as
in [serial device permissions](https://docs.platformio.org/en/stable/core/installation/udev-rules.html).
The repository upload command runs in the `python3` that Make starts and needs
[PySerial](getting-started.md#2-install-the-tools) there. For the system Python of
Ubuntu, install the [`python3-serial`](https://launchpad.net/ubuntu/noble/+package/python3-serial) package:

```sh
sudo apt install python3-serial
```

Close other serial monitors on J13, and press and release CPU_RESETN so
[hart](https://docs.riscv.org/reference/isa/v20260120/unpriv/intro.html#risc-v-software-execution-environments-and-harts)
0 waits in the boot service. Then upload, replacing `YOUR_DEVICE`:

```sh
make upload configs/system.toml APP=local/blink/.pio/build/prism/firmware.elf PORT=/dev/serial/by-id/YOUR_DEVICE MONITOR=1
```

Expect `Uploaded and CRC-verified N bytes; application is starting.`, then the
application's UART output. Press Ctrl-C to stop monitoring; the CPU keeps running.
Without `MONITOR=1`, the command exits after the upload.
The command reads `bitstream.json` from your bitstream build, rejects a stale or
missing build, and checks the image against the
[software target](glossary.md) that build recorded.
The application's own `make -C local/blink upload` sends the same bytes without
the bitstream check ([firmware](firmware.md#1-build-and-upload-an-application));
the serial protocol cannot identify a stale bitstream.

## 2. Recover an upload

A failed transfer returns the boot service to scanning for `PRSM`, so you can
upload again without reprogramming. A running application ignores `PRSM`: press
the board's reset button, CPU_RESETN on a Nexys Video, before each upload. Look up the uploader's message:

| Message | Action |
| --- | --- |
| `Synchronization failed waiting for PBL3 after PRSM: …` | Close other serial monitors, check the UART's device, board power and programming, press the board's reset button and retry |
| `UART loader timed out; press the board's reset button to re-enter the boot service` or `UART write timed out` | Check the serial connection, press the board's reset button and retry |
| `Upload interrupted` | Press the board's reset button and retry the upload |
| `Requested host baud …; Prism boot services listen at 115200 baud …` | Set `upload_speed = 115200` in `platformio.ini`, or drop `--baud` |
| `Requested host baud … does not match the boot service baud … from …` | Drop `--baud`, or pass the rate the message names |
| `Loader rejected header: b'L'` | The image is shorter than the 36-byte [application header](#application-image-header) or longer than the RAM below the boot service's stacks, as on a board with less RAM or more harts; build for the programmed bitstream's SoC manifest, or shrink the application |
| `Upload rejected: b'L' (…)` | The bytes arrived intact, but the boot service rejected the header's magic, bounds, stack boundary or entry addresses, as on a board with another RAM size or hart count; build for the programmed bitstream's SoC manifest |
| `Loader rejected header: b'E'`, `Upload rejected: b'C' (…)` or `Upload rejected: b'E' (…)` | Bytes were corrupted or one arrived more than a second late; retry |
| `Invalid prism_ram_app_v4 application header magic; rebuild firmware with a matching SDK` | The header has another magic number, as in an application built with an older SDK; refresh its SDK with `make sdk` from your SoC manifest and rebuild |
| `Invalid prism_ram_app_v4 header, application RAM bounds or entry` | The host rejected the image before opening the port; export the SDK from your SoC manifest and rebuild |
| `Missing prism_ram_app_v4 application header; rebuild firmware with a matching SDK` | The image is shorter than the 36-byte application header; rebuild and pass the complete application |
| `ELF has no application header at RAM origin` or `Expected RISC-V executable with entry in application RAM at …` | Build with the SDK for your SoC manifest and pass the application's ELF file |
| `Expected little-endian ELF32` or `Invalid ELF program headers` | Rebuild with the matching SDK and pass the complete ELF file |
| `ELF load segment is outside application RAM or malformed` or `Image must contain 1..… bytes, preserving loader stack` | Check that the image is complete and built for your SoC manifest; if it exceeds available RAM, shrink it or [increase RAM](configuration.md#4-change-ram-or-rom-size) |
| `ELF load segments disagree on overlapping bytes` | Check the load ranges in the application linker script. Each RAM address must have one initial byte value. |
| `UART bridge timed out; command was not retried and target state may have changed` | Check the serial connection and programming, then repeat the upload |
| `UART bridge INFO does not match the selected hardware descriptor` | Build and program the bitstream for your system manifest |
| `Selected application is not valid; upload it before restarting` | Upload the application before requesting a restart |
| `No bitstream for … in …; run make bitstream … (with the same OUTPUT)` | Build and [program](fpga.md#3-program-the-fpga) the bitstream for this system manifest, with the same `OUTPUT` if you relocated it |
| `The bitstream in … is stale; changed or missing since it was built: …. Run make bitstream …` | Rebuild and [program](fpga.md#3-program-the-fpga) the bitstream |
| `Another action is using …; wait for it or set OUTPUT` | Another `make upload` on this manifest, such as a monitor session, is still running; stop it with Ctrl-C |
| `[Errno 13] could not open port …: [Errno 13] Permission denied: …` | Give your account access to the serial device, as in step 1 |
| `PySerial is required for UART upload; install it with "…" -m pip install pyserial, or use PlatformIO` | Install PySerial as in step 1 |

The boot service replies `K` only after the received bytes and application header
pass its checks. Use application output or GPIO activity to confirm execution.

## 3. Upload to several SoCs

Use [Add a second SoC](configuration.md#8-add-a-second-soc) to connect two instances
through one UART bridge. The supplied bridge runs at 100 MHz and uses 868 peripheral
cycles per UART bit (100 MHz / 115200 baud). Keep each application's UART divider
at 868 when using that bridge. A common image needs the same RAM range, hart
count and [stack size per hart](firmware.md#multi-hart-applications) in every
member. If they differ, upload each application separately with `INSTANCE`.
When both instances use `configs/duo.toml`, the `local/blink` application already
fits both.

If the second instance uses the Singlecycle comparison SoC, create a separate
application from `local/singlecycle.toml`, so that its RV32I instructions run on
both cores and `local/blink` keeps duo's SDK:

```sh
make sdk local/singlecycle.toml OUTPUT_DIR=local/blink_rv32i
make -C local/blink_rv32i
```

Send the common image through J13. When both instances use `configs/duo.toml`:

```sh
make upload configs/system.toml APP=local/blink/.pio/build/prism/firmware.elf PORT=/dev/serial/by-id/YOUR_DEVICE MONITOR=1
```

When the second instance uses `local/singlecycle.toml`:

```sh
make upload configs/system.toml APP=local/blink_rv32i/.pio/build/prism/firmware.elf PORT=/dev/serial/by-id/YOUR_DEVICE MONITOR=1
```

Expect `Uploaded N bytes once to mcu, second; all loaders accepted received-byte CRC; applications are starting.`
An application that prints, such as the [greeting program](firmware.md#2-simulate-an-application),
then shows lines prefixed `[mcu]` and `[second]`.
With one bridge and no independent UART targets, omitting `INSTANCE` selects
every member. To replace only one application, name it with `INSTANCE`. When both
instances use `configs/duo.toml`:

```sh
make upload configs/system.toml APP=local/blink/.pio/build/prism/firmware.elf PORT=/dev/serial/by-id/YOUR_DEVICE INSTANCE=second MONITOR=1
```

When the second instance uses `local/singlecycle.toml`:

```sh
make upload configs/system.toml APP=local/blink_rv32i/.pio/build/prism/firmware.elf PORT=/dev/serial/by-id/YOUR_DEVICE INSTANCE=second MONITOR=1
```

Expect only `second` to reset and receive the image. Other members keep running.
The target order in `[uart_bridges.serial].targets` assigns packet mask bits.
A SoC belongs to one bridge; its UART cannot also have a direct route.
Use the repository `make upload` for bridge packets; a raw serial monitor and an
application's own `make upload` do not speak the bridge packet protocol.

## 4. Restart a bridge application

After a successful bridge upload, each member keeps its application as a retained
application. Restart one without transferring its image:

```sh
make upload configs/system.toml PORT=/dev/serial/by-id/YOUR_DEVICE INSTANCE=second RESTART=1 MONITOR=1
```

Expect `Restarted applications: second.`, then `second` entering `main` again.
CPU_RESETN restarts every retained bridge application.
Programming the FPGA clears retained applications; a replacement upload clears the
member's retained application before writing bytes, and a failed replacement
leaves that member in its boot service.
Restart initializes the application as an upload does ([runtime requirements](firmware.md#runtime-requirements)).

## Serial settings

| Setting | Value |
| --- | --- |
| Connector | J13 USB-UART |
| Format | 115200 baud, 8 data bits, no parity, one stop bit |
| UART divider | 868 at 100 MHz; 100 MHz / 868 is about 115207 baud |
| Frame duration | Ten bits at 115200 baud, about 86.8 microseconds |
| Boot service receive deadline | One second per byte |
| Host timeout | A positive, finite number of seconds per operation, 15 by default. For the direct image write and the `K` after it, add (image bytes × 10 / baud) seconds each. |

The host and the boot service use the same baud rate throughout the transfer.
Software must drain the UART's receive holding register before the next byte arrives.

## Boot service protocol

The host sends `PRSM` and waits for `PBL3` within one host timeout, skipping up
to 60 bytes that arrive before it, such as an earlier application's last output.
It then sends a little-endian 32-bit length and IEEE reflected CRC32.
After `H`, it sends exactly that many payload bytes.
After the last byte, the boot service checks the CRC and the image header, sends `K`, synchronizes
instruction memory and starts the application. Hart 0 receives the image and
enters `main`; the other harts wait for
[MSIP workers](firmware.md#multi-hart-applications).
Keep the upload UART connected to a trusted host. The boot service runs any
application with a valid CRC and image header. CRC checks the bytes received over UART.

| Reply | Meaning |
| --- | --- |
| `H` | Length accepted; send payload |
| `L` | Invalid length or application header |
| `C` | CRC mismatch |
| `E` | Receive timeout or UART error |
| `K` | CRC and header accepted; application entry follows |

The host exits after an error rather than replaying an uncertain transfer.
The boot service invalidates the RAM image before replacement, so partial uploads
remain invalid after reset.

## Application image header

The SDK runtime places this 36-byte `prism_ram_app_v4` header at RAM origin.
All fields are little-endian 32-bit words.

| Offset | Field |
| --- | --- |
| `0x00` | Magic `0x344d5250` (`PRM4`) |
| `0x04` | End of uploaded image |
| `0x08`, `0x0c` | BSS start and end |
| `0x10` | Stack-reservation bottom |
| `0x14` | SDK startup entry address |
| `0x18` | `timer_irq_handler` address |
| `0x1c` | `software_irq_handler` address |
| `0x20` | Address of the generated external-interrupt dispatcher, which takes the claim ID |

Image/BSS bounds stay below the stacks reserved for every hart. The target and
its memory map must agree on the hart count. Image/BSS ends are word-aligned.
Code pointers are halfword-aligned and lie inside uploaded code after the header.
ELF input is a little-endian RISC-V ELF32 executable with its entry matching the header.
Load addresses locate uploaded bytes. Virtual addresses locate execution and writable data.
Both ranges stay inside application RAM. A segment with only zero-initialized data
needs space at its virtual address and contributes no bytes to the upload.
The host checks these fields before opening UART; the boot service checks them
before entering the application.
See [runtime requirements](firmware.md#runtime-requirements) for allocation and startup.

## Bridge protocol

Protocol v1 addresses 1–32 members at 115200 baud. A packet has opcode, sequence,
little-endian 32-bit mask, little-endian 16-bit payload length, up to 64 payload bytes,
and little-endian CRC16-CCITT-FALSE over header and payload (initial `0xffff`, polynomial `0x1021`).
`0x7e` delimits packets; escape `0x7e` and `0x7d` as `0x7d` followed by byte XOR `0x20`.

| Opcode | Operation |
| --- | --- |
| `0x01` INFO | Read version, capacity and retained-application mask |
| `0x02` DATA | Send buffered bytes to selected UARTs |
| `0x03` LOAD | Invalidate and reset selected targets for upload |
| `0x04` COMMIT | Retain each selected application after its boot service replies `K` |
| `0x06` RESTART | Reset selected retained applications |
| `0x80`, `0x81` | ACK/NACK with sequence, mask and status |
| `0x82` BYTES | Ordered bytes tagged by source member |
| `0x83` FAULT | Overflow or framing failure |

Allow one outstanding command. DATA ACK confirms serial transmission; boot service
replies confirm CPU receipt. Each member's byte order is preserved. Keep each
member's console output in bursts of at most 1,024 bytes and let the bridge drain
between bursts: the bridge queues 1,024 bytes per member and forwards them with
framing overhead over a link at the members' own baud rate. Framing and overflow
faults terminate the session, including an upload to another member. COMMIT is the host's confirmation of boot service success.
