; Sega Dreamcast Maple bus, host side (the chip is the console).
; SDCKA = pin 0 (uio[0]), SDCKB = pin 1 (uio[1]).  Both released (HIZ) when idle.
; r0 byte / temp   r1 deadline   r2 phase length P (cycles)   r3 checksum
; r4 counter       r5,r6 work    r7 word count / sentinel
; TMO is kept at 50000 cycles (1 ms) all the time.

start:
  ldi r2, 13
  ldi r5, 0x50
  ldih r5, 0xC3
  csrw tmo, r5
  pin p0, hiz
  pin p1, hiz
idle:
  pull r0
  j t, idle
  mov r5, r0
  shri r5, 12
  cmpi r5, 1
  j z, trans
  cmpi r5, 2
  j z, setp
  cmpi r5, 3
  j z, settmo
  jmp idle
setp:
  shli r0, 8
  shri r0, 8
  mov r2, r0
  jmp idle
settmo:
  shli r0, 4
  shri r0, 4
  shli r0, 6
  csrw tmo, r0
  jmp idle

trans:
  call quiet
  shli r0, 8
  shri r0, 8
  mov r7, r0
  pull r5
  pull r6
  ldi r3, 0
  ; start pattern: A low, B four low pulses, A high (B high), B low
  csrr r1, 0
  add r1, r2
  wait time r1
  pin p1, set
  add r1, r2
  wait time r1
  pin p0, clr
  add r1, r2
  ldi r4, 4
sy:
  wait time r1
  pin p1, clr
  add r1, r2
  wait time r1
  pin p1, set
  add r1, r2
  djnz r4, sy
  wait time r1
  pin p0, set
  add r1, r2
  wait time r1
  pin p1, clr
  ; frame word, wire order: count, sender, recipient, command
  mov r0, r7
  call sb
  mov r0, r6
  call sb
  mov r0, r5
  call sb
  mov r0, r5
  shri r0, 8
  call sb
  tst r7, r7
  j z, txend
pt:
  pull r5
  pull r6
  mov r0, r6
  call sb
  mov r0, r6
  shri r0, 8
  call sb
  mov r0, r5
  call sb
  mov r0, r5
  shri r0, 8
  call sb
  subi r7, 1
  j nz, pt
txend:
  mov r0, r3
  call sb
  ; end pattern
  csrr r1, 0
  add r1, r2
  wait time r1
  pin p0, set
  add r1, r2
  wait time r1
  pin p1, set
  add r1, r2
  wait time r1
  pin p1, clr
  add r1, r2
  wait time r1
  pin p0, clr
  add r1, r2
  wait time r1
  pin p0, set
  add r1, r2
  wait time r1
  pin p0, clr
  add r1, r2
  wait time r1
  pin p0, set
  add r1, r2
  wait time r1
  pin p1, set
  add r1, r2
  wait time r1
  pin p0, hiz
  pin p1, hiz

  ; reply
  ldi r3, 0
  ldi r7, 0xFF
  ldih r7, 0xFF
  wait pin p0, 0
  j t, noreply
  ldi r4, 4
rs:
  wait pin p1, 0
  j t, rxfail
  wait pin p1, 1
  j t, rxfail
  djnz r4, rs
  wait pin p0, 1
  j t, rxfail
  call rb
  mov r6, r0
  call rb
  shli r0, 8
  or r6, r0
  call rb
  mov r5, r0
  call rb
  shli r0, 8
  or r5, r0
  push r5
  push r6
  mov r7, r6
  shli r7, 8
  shri r7, 8
  tst r7, r7
  j z, rxck
pl:
  call rb
  mov r6, r0
  call rb
  shli r0, 8
  or r6, r0
  call rb
  mov r5, r0
  call rb
  shli r0, 8
  or r5, r0
  push r5
  push r6
  subi r7, 1
  j nz, pl
rxck:
  call rb
  ldi r6, 0
  tst r3, r3
  j z, fin
  ldi r6, 1
fin:
  call quiet
  push r6
  jmp idle

noreply:
  ldi r6, 4
  jmp hdrf
rxfail:
  mov r5, r7
  addi r5, 1
  j z, hdrfail
  ldi r5, 0
  tst r7, r7
  j z, pdone
pad:
  push r5
  push r5
  subi r7, 1
  j nz, pad
pdone:
  ldi r6, 2
  jmp fin
hdrfail:
  ldi r6, 2
hdrf:
  ldi r5, 0xFF
  ldih r5, 0xFF
  push r5
  ldi r5, 0
  push r5
  jmp fin

; send one byte (low 8 bits of r0), MSB first; resyncs the deadline
sb:
  csrr r1, 0
  add r1, r2
  xor r3, r0
  shli r0, 8
  ldi r4, 4
sp:
  wait time r1
  pin p0, set
  add r1, r2
  shli r0, 1
  wait time r1
  pin p1, c
  add r1, r2
  wait time r1
  pin p0, clr
  add r1, r2
  wait time r1
  pin p1, set
  add r1, r2
  shli r0, 1
  wait time r1
  pin p0, c
  add r1, r2
  wait time r1
  pin p1, clr
  add r1, r2
  djnz r4, sp
  ret

; receive one byte into r0, xor into r3
rb:
  ldi r0, 0
  ldi r4, 4
rp:
  wait pin p0, 1
  j t, rxfail
  wait pin p0, 0
  pin p1, sample
  rlc r0, 1
  j t, rxfail
  wait pin p1, 1
  j t, rxfail
  wait pin p1, 0
  pin p0, sample
  rlc r0, 1
  j t, rxfail
  djnz r4, rp
  xor r3, r0
  ret

; wait until the bus has been idle (both high) for a while; bounded
quiet:
  csrr r5, tmo
  ldi r7, 100
  csrw tmo, r7
  ldi r4, 100
q1:
  wait pin p0, 0
  j t, q2
  djnz r4, q1
  jmp qx
q2:
  wait pin p1, 0
  j t, q3
  djnz r4, q1
  jmp qx
q3:
  pin p0, sample
  j c, qx
  djnz r4, q1
qx:
  csrw tmo, r5
  ret
