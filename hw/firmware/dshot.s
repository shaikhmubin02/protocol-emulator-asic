; DShot (DShot150, DShot300 or DShot600) to an ESC on p8 (uo[0]).
;
; Host words: v = throttle << 1 | telemetry request, 0 to 4095. A throttle of 0 is disarmed,
; 1 to 47 are commands and 48 to 2047 are throttle steps. The engine adds the 4-bit checksum,
; (v ^ v >> 4 ^ v >> 8) & 15, and sends the 16 bits MSB first. Every bit starts with the line
; going high; a 1 stays high for 75% of the bit, a 0 for 37.5%. After a frame the line stays low
; for two bit times before the next one, so the ESC sees where frames start.
;
; Timing from the cycle counter at 50 MHz (20 ns a cycle). DShot600 here:
;   bit 83 cycles (1.66 us; the standard bit is 1.67 us)
;   1: high 62 (1.24 us; 75% is 1.25 us), low 21
;   0: high 31 (0.62 us; 37.5% is 0.625 us), low 52
; DShot300: T0H 63, T0L 104, T1H 125, T1L 42 (bit 167). DShot150: 125, 208, 250, 83 (bit 333).

.equ T0H 31
.equ T0L 52
.equ T1H 62
.equ T1L 21

      pin  p8, clr
      ldi  r1, T0H
      ldi  r2, T0L
      ldi  r3, T1H
      ldi  r4, T1L

frame: pull r5             ; the next value (waits for the host)
      shli r5, 4           ; keep its low 12 bits
      shri r5, 4
      mov  r0, r5          ; checksum: v ^ v >> 4 ^ v >> 8, low 4 bits
      mov  r6, r5
      shri r6, 4
      xor  r0, r6
      shri r6, 4
      xor  r0, r6
      shli r0, 12
      shri r0, 12
      shli r5, 4           ; the frame: v, then the checksum
      or   r5, r0
      csrr r7, time_lo     ; the bit clock starts afresh for each frame
      addi r7, 4
      ldi  r6, 16

bit:  wait time r7         ; start of the bit
      pin  p8, set
      shli r5, 1           ; C = bit
      j    c, one
      add  r7, r1
      wait time r7
      pin  p8, clr
      add  r7, r2
      djnz r6, bit
      jmp  gap
one:  add  r7, r3
      wait time r7
      pin  p8, clr
      add  r7, r4
      djnz r6, bit

gap:  add  r7, r1          ; two bit times low
      add  r7, r2
      add  r7, r1
      add  r7, r2
      wait time r7
      jmp  frame
