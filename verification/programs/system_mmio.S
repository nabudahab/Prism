#include "prism_memory_map.h"
# RAM program for the boot case of testbench/soc/system_tb.sv with TEST_PERIPHERALS=1,
# entered from system_boot.S. The MMIO targets are the bench's synthetic
# register models (testbench/common/mmio_device_model.sv), not the production
# peripherals: offset 0 is the data byte (GPIO: a full word) and offset 4 reads
# as status 1, or as GPIO's fixed input 0x13579bdf. s0 = RAM base + 0x1000 holds
# system_boot.S's signature; word 2 receives 0x600dcafe (pass) or 0xbad0bad0.
.option arch, +zicsr
.section .text.start
.global _start
_start:
    li s0, PRISM_RAM_BASE + 0x1000
    lw t0, 0(s0)
    li t1, 0xb007c0de
    bne t0, t1, fail
    li s1, PRISM_GPIO_A_BASE      # GPIO model: word store, byte/half merges
    li t0, 0x11223344
    sw t0, 0(s1)
    li t0, 0xaa
    sb t0, 1(s1)
    li t0, 0xbbcc
    sh t0, 2(s1)
    lw t0, 0(s1)
    li t1, 0xbbccaa44
    bne t0, t1, fail
    lw t0, 4(s1)
    li t1, 0x13579bdf
    bne t0, t1, fail
    li s1, PRISM_UART_BASE      # UART0: write a character; repeated RX reads differ
    li t0, 0x41
    sb t0, 0(s1)
    lw t0, 4(s1)
    li t1, 1
    bne t0, t1, fail
    lbu t0, 0(s1)
    li t1, 0x51
    bne t0, t1, fail
    lbu t0, 0(s1)
    li t1, 0x52
    bne t0, t1, fail
    li s1, PRISM_SPI_BASE      # SPI0: model returns TX xor ff
    li t0, 0x3c
    sb t0, 0(s1)
    lw t0, 4(s1)
    li t1, 1
    bne t0, t1, fail
    lbu t0, 0(s1)
    li t1, 0xc3
    bne t0, t1, fail
    li s1, PRISM_I2C_BASE      # I2C0: model returns TX xor 5a
    li t0, 0x96
    sb t0, 0(s1)
    lw t0, 4(s1)
    li t1, 1
    bne t0, t1, fail
    lbu t0, 0(s1)
    li t1, 0xcc
    bne t0, t1, fail
    li t0, 0x600dcafe
    sw t0, 8(s0)
    csrwi mie, 0
    wfi
fail:
    li t0, 0xbad0bad0
    sw t0, 8(s0)
    csrwi mie, 0
    wfi
