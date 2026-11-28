; I2S transmit (Philips I2S format): BCLK on p8 (uo[0]), WS on p9 (uo[1]), SD on p10 (uo[2]).
;
; 16-bit stereo at 48 kHz with 16-bit slots, so BCLK is 32 x 48 kHz = 1.536 MHz. At 50 MHz that is
; 32.55 cycles a bit, not a whole number, so each half bit is 16 cycles plus 71/256 of a cycle
; kept in a fractional accumulator: 16.277 cycles, BCLK 1.5359 MHz, 47.996 kHz (0.008% slow).
; SD and WS change on the falling edge of BCLK and the receiver takes them on the rising edge. WS
; is low for the left channel; it changes one bit before the MSB of the slot's sample, so the
; first bit of each slot is the LSB of the sample before it.
;
; At 48 kHz the samples come faster than the host port can bring them (two words every 1,042
; cycles), so the engine makes its own test signal: a rising ramp on the left channel and a falling
; one on the right. Host word: the ramp's step, once at the start.
;
; r0 left sample   r1 right sample   r2 step   r3 the fraction so far   r4 71/256, as 0x4700
; r5 the slot's bits   r6 bits left in the slot   r7 time of the next edge

      pin  p8, set         ; BCLK high, WS high (right), SD low before the first slot
      pin  p9, set
      pin  p10, clr
      ldi  r4, 0
      ldih r4, 71          ; the fraction of a half bit, in the top byte so that a carry means a cycle
      ldi  r3, 0
      ldi  r0, 0
      ldi  r1, 0
      pull r2              ; the step
      mov  r5, r1          ; the first left slot: the LSB of the right sample before it, then the
      shri r5, 1           ; left sample's top 15 bits
      mov  r5, r0
      rrc  r5, 1
      csrr r7, time_lo
      addi r7, 8

; the left slot: WS low
left: wait time r7         ; falling edge of the slot's first bit
      pin  p8, clr
      pin  p9, clr
      shli r5, 1
      pin  p10, c
      addi r7, 16
      add  r3, r4
      j    nc, l1
      addi r7, 1
l1:   wait time r7         ; rising edge: the receiver takes the bit
      pin  p8, set
      addi r7, 16
      add  r3, r4
      j    nc, l2
      addi r7, 1
l2:   ldi  r6, 15
      call bits
      sub  r1, r2          ; this frame's right sample
      mov  r5, r0          ; the right slot: the left sample's LSB, then the right sample's top 15
      shri r5, 1
      mov  r5, r1
      rrc  r5, 1

; the right slot: WS high
      wait time r7
      pin  p8, clr
      pin  p9, set
      shli r5, 1
      pin  p10, c
      addi r7, 16
      add  r3, r4
      j    nc, q1
      addi r7, 1
q1:  wait time r7
      pin  p8, set
      addi r7, 16
      add  r3, r4
      j    nc, q2
      addi r7, 1
q2:  ldi  r6, 15
      call bits
      add  r0, r2          ; the next frame's left sample
      mov  r5, r1
      shri r5, 1
      mov  r5, r0
      rrc  r5, 1
      jmp  left

; the slot's other 15 bits, each a falling edge (SD changes) and a rising edge
bits: wait time r7
      pin  p8, clr
      shli r5, 1
      pin  p10, c
      addi r7, 16
      add  r3, r4
      j    nc, b1
      addi r7, 1
b1:   wait time r7
      pin  p8, set
      addi r7, 16
      add  r3, r4
      j    nc, b2
      addi r7, 1
b2:   djnz r6, bits
      ret
