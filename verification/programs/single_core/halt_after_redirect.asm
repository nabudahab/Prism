# A taken branch reaches an integer result and masked WFI while the tile fetches ahead.
# The integer result must reach WB even if the following I-cache line misses.
addi x1, x0, 1
addi x2, x0, 0
bgeu x1, x2, target
j failure
target:
addi x10, x0, 7
csrwi mie, 0
wfi
failure:
addi x11, x0, -1
csrwi mie, 0
wfi
