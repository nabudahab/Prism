# Test MEM Bypass
# Checks that an independent instruction following a load executes once even
# when the modeled memory stalls. Execution timing depends on the selected core.

    .org 0x0000
    ori x1, x0, 10
    ori x2, x0, 20
    ori x5, x0, 0

    # The load waits for the modeled memory response.
    # The following independent ADDI must execute once.
    # Result should be x5 = 1; x5 = 2 would indicate repeated execution.

    la x4, _start
    lw x3, 0(x4)
    addi x5, x5, 1

    csrwi mie, 0
    wfi

    .org 0x200
    csrwi mie, 0
    wfi
