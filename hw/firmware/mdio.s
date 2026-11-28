; MDIO (IEEE 802.3 clause 22) station management: MDC on p8 (uo[0]), MDIO on p0 (uio[0], released
; to the line's pull-up when the chip is not driving it).
;
; Host words: a command, op << 10 | PHY address << 5 | register, with op 1 to write (then a word
; with the data) and op 2 to read (the chip answers with the register's 16 bits). A frame is 32
; ones of preamble, start 01, the op, the two addresses, the turnaround and 16 data bits, MSB
; first. The chip changes MDIO while MDC is low and the PHY takes it on the rising edge. In a read
; the chip lets go of MDIO for the turnaround and the data, which the PHY sends after each rising
; edge, and takes each data bit on the next rising edge.
;
; MDC: 24 cycles a bit at 50 MHz (2.08 MHz; the standard allows at most 2.5 MHz), high and low
; 12 cycles each (240 ns; at least 160 ns).

.equ HALF 12

      pin  p8, clr         ; MDC low, MDIO released
      pin  p0, hiz

frame: pull r0             ; the command
      mov  r6, r0
      shli r6, 5           ; C = bit 11: a read
      j    c, go
      pull r1              ; a write: its data, before the frame starts
go:   csrr r7, time_lo
      addi r7, 4
      ldi  r2, 32          ; preamble: 32 ones
pre:  wait time r7
      pin  p0, set
      addi r7, HALF
      wait time r7
      pin  p8, set
      addi r7, HALF
      wait time r7
      pin  p8, clr
      djnz r2, pre
      ldi  r5, 0           ; start, op and the two addresses: 01, then the 12 bits of the command
      ldih r5, 0x10
      or   r5, r0
      shli r5, 2
      ldi  r2, 14
hdr:  shli r5, 1
      pin  p0, c
      addi r7, HALF
      wait time r7
      pin  p8, set
      addi r7, HALF
      wait time r7
      pin  p8, clr
      djnz r2, hdr
      mov  r6, r0
      shli r6, 5
      j    c, read

      pin  p0, set         ; write: the turnaround, 1 then 0
      addi r7, HALF
      wait time r7
      pin  p8, set
      addi r7, HALF
      wait time r7
      pin  p8, clr
      pin  p0, clr
      addi r7, HALF
      wait time r7
      pin  p8, set
      addi r7, HALF
      wait time r7
      pin  p8, clr
      mov  r5, r1          ; then the 16 data bits
      ldi  r2, 16
wdat: shli r5, 1
      pin  p0, c
      addi r7, HALF
      wait time r7
      pin  p8, set
      addi r7, HALF
      wait time r7
      pin  p8, clr
      djnz r2, wdat
      jmp  done

read: pin  p0, hiz         ; turnaround and data: the PHY drives
      ldi  r2, 2
rta:  addi r7, HALF
      wait time r7
      pin  p8, set
      addi r7, HALF
      wait time r7
      pin  p8, clr
      djnz r2, rta
      ldi  r1, 0
      ldi  r2, 16
rbit: addi r7, HALF
      wait time r7
      pin  p8, set         ; the PHY sent this bit after the last rising edge
      pin  p0, sample
      rlc  r1, 1           ; into the bottom, MSB first
      addi r7, HALF
      wait time r7
      pin  p8, clr
      djnz r2, rbit
      push r1

done: pin  p0, hiz
      jmp  frame
