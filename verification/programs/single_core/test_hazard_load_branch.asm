.org 0x0
li x5, PRISM_RAM_BASE + 0x204        // Address for test result
li x6, 0x22222222   // SUCCESS_CODE
li x7, 0xFFFFFFFF   // FAILURE_CODE

li x2, PRISM_RAM_BASE + 0x100        // Address of data
li x4, 0xDEADBEEF   // Comparison value
lw x3, 0(x2)        // Load the value into x3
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

// Data for the load word instruction
.org 0x100
.word 0xDEADBEEF

.org 0x200
csrwi mie, 0
wfi
