; itm.s: an ARM ITM trace source on SWO, after the ARMv7-M Architecture Reference Manual (ARM DDI
; 0403E.e), appendix D4, and the SWO's UART (NRZ) encoding (CoreSight Components TRM, DDI 0314H,
; 11.11.2). Written after the RTL freeze: firmware only, the bit engine as in uart.s.
;
; SWO in NRZ mode is a UART: 10-bit frames, a 0 start bit, 8 data bits LSB first, a 1 stop bit;
; the line idles high. ITM packets on it (D4.2): an Instrumentation packet is a header AAAAA0SS
; (A the stimulus port, 0 to 31; SS 01, 10 or 11 for a 1-, 2- or 4-byte payload) and the payload,
; least significant byte first; a Synchronization packet is forty-seven 0 bits and a 1, sent as
; 00 00 00 00 00 80; a Local timestamp packet (LTS1) is the header 0xC0 (TC = 00: the timestamp is
; exact) and the time in 1 to 4 bytes of 7 bits, least significant first, bit 7 set on every
; byte but the last.
;
; The timestamps come from the chip's cycle counter: each counts the cycles since the one before
; (the first, since the program started). The time is read a fixed number of cycles after the
; shifter takes the packet's last byte, the moment its start bit begins, so the differences are
; exact when the host hands over a packet's words without a pause (the shifter is still busy
; with the bytes before the last); if the shifter is already idle when the last byte comes, the
; time is read up to a few cycles later. The time is counted modulo 2^32 cycles (86 s), the
; chip's counter. ARM's timestamp counter, when it overflows, counts on from zero and the ITM
; sends an Overflow packet and a Local timestamp: here, when the time to send is 2^28 cycles
; (5.4 s) or more, more than an LTS1 holds, the program sends an Overflow packet and then the
; time modulo 2^28, as such a counter would show it, but only when the timestamp is due, not
; at the moment of the wrap.
;
; Pin: p8 (uo[0]) is SWO.
; Host: the bit time in whole cycles (25 is 2 Mbaud at 50 MHz). Then per packet a word: bits 4:0
; the port, bits 6:5 the size (1, 2 or 3 for 1, 2 or 4 bytes), bit 7 set to follow it with a
; local timestamp; then the payload, one word for 1 or 2 bytes, two for 4 (bits 15:0 first).
; The word 0x0100 sends a Synchronization packet.
;
; r7 0x200, the stop bit   r6:r5 the time of the last timestamp   r4 the frame sent
; r3 a byte   r2:r1 the payload, the time   r0 the host word

      pull r0
      csrw baud, r0
      ldi  r1, 0x09
      ldih r1, 0x09        ; txcfg: 10 bits, LSB first, pin 8, idle high
      csrw txcfg, r1
      pin  p8, set
      ben  1
      ldi  r7, 0
      ldih r7, 0x02
      csrr r5, time_lo     ; (reading TIME_LO latches TIME_HI)
      csrr r6, time_hi

next: pull r0
      tstb r0, 8
      j    nz, sync
      mov  r3, r0          ; the header: port << 3 | size
      ldi  r1, 0x1f
      and  r3, r1
      shli r3, 3
      mov  r1, r0
      shri r1, 5
      ldi  r2, 3
      and  r1, r2
      j    z, next         ; size 0 is not a size: ignored
      or   r3, r1
      call send
      cmpi r1, 1
      j    z, one
      pull r1              ; 2 or 4 bytes: the low half first
      mov  r3, r1
      call send
      shri r3, 8
      call send
      tstb r0, 5
      j    z, done         ; size 2 (bits 6:5 = 10)
      pull r1              ; size 3: the high half
      mov  r3, r1
      call send
      shri r3, 8
      call send
      jmp  done
one:  pull r3
      call send
done: tstb r0, 7
      j    z, next
      wait event tx_empty  ; the last byte is in the shifter: its start bit is on the line now
      call stamp
      jmp  next

sync: ldi  r3, 0
      call send
      call send
      call send
      call send
      call send
      ldi  r3, 0x80
      call send
      jmp  next

; stamp: a local timestamp, the cycles since the last one
stamp: csrr r1, time_lo
      csrr r2, time_hi
      mov  r3, r1
      mov  r4, r2
      sub  r1, r5          ; r2:r1 = now - last
      j    nc, st1
      subi r2, 1
st1:  sub  r2, r6
      mov  r5, r3
      mov  r6, r4
      mov  r3, r2
      shri r3, 12
      j    z, st2
      ldi  r3, 0x70        ; 2^28 or more: Overflow, then the time modulo 2^28
      call send
      ldi  r3, 0xff
      ldih r3, 0x0f
      and  r2, r3
st2:  ldi  r3, 0xc0
      call send
st3:  ldi  r3, 0x7f        ; the next 7 bits
      and  r3, r1
      shri r1, 7           ; r2:r1 >>= 7
      mov  r0, r2
      shli r0, 9
      or   r1, r0
      shri r2, 7
      mov  r0, r1
      or   r0, r2
      j    z, send         ; nothing left: the last byte
      ldi  r0, 0x80        ; more to come
      or   r3, r0
      call send
      jmp  st3

; send: the low byte of r3 as one frame
send: ldi  r4, 0xff
      and  r4, r3
      shli r4, 1
      or   r4, r7
      tx   r4
      ret
