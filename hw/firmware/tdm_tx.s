; tdm_tx.s: a TDM audio transmitter, 4 slots of 16 bits a frame, in the format of the TDM mode of
; TI's TLV320ADC3140 (data sheet SBAS993B, 8.3.1.2.1) with a slot offset of one bit clock.
; Written after the RTL freeze: firmware only.
;
; BCLK on p8 (uo[0]), FSYNC on p9 (uo[1]), SDOUT on p10 (uo[2]), driven together as one pin group,
; so that FSYNC and SDOUT change in the same cycle as BCLK rises (the data sheet's delays from the
; BCLK edge are 18 ns at most, less than one cycle). FSYNC is a pulse one BCLK wide; the most
; significant bit of slot 0 comes in the BCLK after it (TX_OFFSET = 1), then slots 1, 2 and 3,
; each 16 bits, most significant bit first. A frame is 64 BCLKs, so the last bit of slot 3 shares
; its BCLK with the next frame's FSYNC. A receiver takes each bit on the falling edge.
;
; With a 49.152 MHz clock (1024 x 48 kHz, a usual audio master clock) a BCLK is exactly 16 cycles,
; 3.072 MHz, and frames come at 48 kHz. Between two edges there is room for 7 instructions; the
; next slot's sample is kept ready in r1 so that a slot boundary fits too. (At 50 MHz a BCLK would
; be 16.28 cycles, and the fraction needs registers and instructions this loop does not have.)
;
; The samples come from the engine: each slot carries the previous slot's value plus the host's
; step, so the four slots of a frame and the frames all differ. Host words: the first sample, then
; the step.
;
; r7 the next edge   r6 bits left in a slot   r5 the slot's bits   r3 slots, 4 to 1
; r2 the step   r1 the next slot's sample   r0 the pins for the next rising edge

      ldi  r0, 0x48
      csrw group0, r0      ; group 0: p8, p9, p10
      ldi  r0, 0
      outg 0, r0
      pull r1
      pull r2
      ldi  r3, 4
      csrr r7, time_lo
      addi r7, 16
      ldi  r0, 3           ; the first FSYNC, with no data before it
      wait time r7
      outg 0, r0
      addi r7, 8
      mov  r5, r1          ; slot 0: its first bit ready
      shli r5, 1
      ldi  r0, 1
      j    nc, f0
      ldi  r0, 5
f0:   add  r1, r2
      wait time r7
      pin  p8, clr
      addi r7, 8

slot: ldi  r6, 15
bit:  wait time r7         ; rising edge: bits 1 to 15 of the slot
      outg 0, r0
      addi r7, 8
      shli r5, 1           ; the next bit
      ldi  r0, 1
      j    nc, b0
      ldi  r0, 5
b0:   wait time r7         ; falling edge
      pin  p8, clr
      addi r7, 8
      djnz r6, bit
      cmpi r3, 1           ; the last bit of slot 3 comes with the next FSYNC
      j    nz, b16
      addi r0, 2
      ldi  r3, 5
b16:  wait time r7         ; rising edge: bit 16
      outg 0, r0
      addi r7, 8
      mov  r5, r1          ; the next slot's first bit
      shli r5, 1
      ldi  r0, 1
      j    nc, b1
      ldi  r0, 5
b1:   wait time r7         ; falling edge
      pin  p8, clr
      addi r7, 8
      add  r1, r2          ; the sample after it
      djnz r3, slot
