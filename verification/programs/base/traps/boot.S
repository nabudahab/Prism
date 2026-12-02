# Minimal ROM fixture: boot the test image at the configured RAM base.
.option norvc
.option norelax
.section .text.start
.global _start
_start:
    li t0, TEST_RAM_BASE
    jr t0
