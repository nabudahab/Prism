.org 0x0
li x5, PRISM_RAM_BASE + 0x200        // Address for test result
li x6, 0x11111111   // SUCCESS_CODE
li x7, 0xFFFFFFFF   // FAILURE_CODE

li x2, 5
li x4, 6
addi x3, x2, 1      // x3 will become 6
bne x3, x4, fail    // HAZARD: This should NOT be taken


// Success path
sw x6, 0(x5)
csrwi mie, 0
wfi

fail:
// Failure path
sw x7, 0(x5)
csrwi mie, 0
wfi

.org 0x200
csrwi mie, 0
wfi
