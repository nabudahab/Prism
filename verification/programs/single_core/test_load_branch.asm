# JAL stores its return PC in x1 and skips the load. The word at RAM offset 0xf0 receives the address of the skipped load.
.org 0x0

li x10, PRISM_RAM_BASE + 0xF0
jal x1, goHere
lw x2, 0(x10)
addi x2, x0, 0x1

# A wrong-path word store at RAM offset 0xff would raise a misaligned-store trap on Base.
li a3, PRISM_RAM_BASE + 0xFF
li a4, 0xBABEBEEF
sw a4, 0(a3)

goHere:
    sw x1, 0(x10)
    csrwi mie, 0
    wfi

.org 0xF0
.word 7337

.org 0x200
csrwi mie, 0
wfi
