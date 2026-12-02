# Call two jumps with different targets that share one Base predictor entry.
start:
.org 0x0
    li a5, PRISM_RAM_BASE + 0x400
    li t0, 2

# Train the first jump twice before executing the other jump.
prime_loop:
    jal prime_jump
    addi t0, t0, -1
    bnez t0, prime_loop

    jal final_jump

    csrwi mie, 0
    wfi

# Base uses PC[5:2] with four index bits. The 128-byte spacing aliases
# the two jumps, so the second can predict the first jump's target.
.org 0x28
prime_jump:
    j prime_store

.org 0xA8
final_jump:
    j final_store

# Priming writes the first marker twice. The final call must replace it.
.org 0x100
prime_store:
    li t1, 0xBADBAD
    sw t1, 0(a5)
    jalr x0, 0(ra)

.org 0x200
    csrwi mie, 0
    wfi

# At halt, the word at RAM offset 0x400 must hold 0xf00df00d.
.org 0x300
final_store:
    li t1, 0xF00DF00D
    sw t1, 0(a5)
    jalr x0, 0(ra)

.org 0x400
