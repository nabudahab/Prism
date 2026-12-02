#include "prism_memory_map.h"
.option norvc

#ifdef __riscv_32e
#define GPIO_INPUT a0
#define RESULT a1
#define ADDEND_REG a2
#define ENABLE_REG a3
#else
#define GPIO_INPUT t3
#define RESULT t4
#define ADDEND_REG t5
#define ENABLE_REG t6
#endif

.section .text
.global _start
_start:
    li t0, PRISM_RAM_BASE
    lw t1, 0(t0)
    li t2, PRISM_GPIO_A_BASE
    li ADDEND_REG, ADDEND
    li ENABLE_REG, ENABLE
again:
    lw GPIO_INPUT, 0(t2)
    xor RESULT, t1, GPIO_INPUT
    add RESULT, RESULT, ADDEND_REG
    sw RESULT, 4(t0)
    sw GPIO_INPUT, 8(t0)
    sw ADDEND_REG, 12(t0)
    sw RESULT, 4(t2)
    sw ENABLE_REG, 8(t2)
    sw ENABLE_REG, 16(t0)
    j again
