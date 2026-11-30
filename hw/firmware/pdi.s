; pdi.s: a programmer for the PDI (Program and Debug Interface) of AVR XMEGA devices, after the
; XMEGA AU manual (Atmel-8331), chapter 32. Written after the RTL freeze: firmware only.
;
; 32.3: PDI_CLK comes from the programmer and goes to the device's RESET pin; PDI_DATA is one line
; used both ways. Both sides change PDI_DATA on the falling edge of PDI_CLK and sample it on the
; rising edge. A frame is a start bit (0), 8 data bits LSB first, an even parity bit and two stop
; bits (1); IDLE is 12 or more high bits, BREAK 12 or more low ones. To enable the PDI, PDI_DATA is
; held high for longer than the reset pulse width, then 16 PDI_CLK cycles follow with PDI_DATA
; high, the first within 100 us. A clock slower than about 10 kHz counts as inactivity and
; disables the PDI, so between host commands the program keeps clocking IDLE bits. Before the PDI
; answers it inserts a guard time of IDLE bits (128 unless set lower); after receiving, the
; programmer sends at least one IDLE bit before its next start bit.
;
; Every edge of PDI_CLK comes 2 cycles after its deadline, so the clock is high and low for exactly
; the half period, at 22 cycles or more (25 is 1 MHz at 50 MHz). After receiving, the program
; sends that IDLE bit at once, before it looks at the next command.
;
; Pins: p8 (uo[0]) PDI_CLK, p0 (uio[0]) PDI_DATA.
; Host: the half period of PDI_CLK in cycles, then commands, one a word; the first must be 0x0400.
;   0x0400   enable the PDI
;   0x00bb   send the frame of byte bb
;   0x01nn   receive nn frames; each comes back as one word: the byte, bit 8 set if the parity was
;            wrong, bit 9 if a stop bit was low; 0x8000 if no start bit came within 512 bits
;   0x02nn   send nn IDLE bits
;   0x0300   send a BREAK (12 low bits)
;
; r7 the next edge   r6 the half period   r4 the pins read at a rising edge
; r3 a count, a received frame   r2 1s sent or received   r1 the frame sent, a count   r0 the
; command, then its count

      pin  p8, set         ; PDI_CLK, the device's RESET, high: not in reset
      pin  p0, hiz
      csrwi group0, 0      ; group 0: p0 alone, for OUTG and INP
      pull r6
first: pull r0
      shri r0, 8
      cmpi r0, 4
      j    nz, first

; enable: PDI_DATA high for 1000 cycles (20 us), then 16 IDLE bits
enable: pin p0, set
      csrr r7, time_lo
      ldi  r1, 0xe8
      ldih r1, 0x03
      add  r7, r1
      ldi  r3, 16
en:   call one
      djnz r3, en

; the next command; while there is none, IDLE bits keep the PDI enabled
cmd:  j    mbx_data, got
      call one
      jmp  cmd
got:  pull r0
      mov  r1, r0
      shri r1, 8
      j    z, send
      cmpi r1, 1
      j    z, recv
      cmpi r1, 2
      j    z, idles
      cmpi r1, 3
      j    z, brk
      cmpi r1, 4
      j    z, enable
      jmp  cmd             ; anything else is ignored

; send a frame: start, 8 data bits, even parity, 2 stops
send: mov  r1, r0
      shli r1, 1           ; bit 0 the start bit, bits 1 to 8 the byte
      ldi  r3, 0
      ldih r3, 0x0c        ; bits 10 and 11 the stop bits; bit 9, the parity bit, comes later
      or   r1, r3
      ldi  r2, 0
      call tslot           ; the start bit
      shri r1, 1
      ldi  r3, 8
sd:   call tslot           ; a data bit
      tstb r1, 0
      j    z, sd1
      addi r2, 1
sd1:  shri r1, 1
      djnz r3, sd
      tstb r2, 0
      j    z, sd2
      addi r1, 1           ; even parity: 1 when the byte has an odd number of 1s
sd2:  call tslot           ; the parity bit
      shri r1, 1
      call tslot           ; the stop bits
      shri r1, 1
      call tslot
      jmp  cmd

; receive r0 frames: let go of PDI_DATA, wait for a start bit, read the rest of the frame
recv: ldi  r1, 0xff
      and  r0, r1
      j    z, cmd
      pin  p0, hiz
rf:   ldi  r1, 0
      ldih r1, 2           ; 512 bits at most
w0:   call rslot
      tstb r4, 0
      j    z, st
      djnz r1, w0
      ldi  r3, 0
      ldih r3, 0x80        ; no start bit
      jmp  put
st:   ldi  r2, 0
      ldi  r1, 8
rb:   call rslot           ; a data bit, into bit 15 of r3
      shri r4, 1
      rrc  r3, 1
      tstb r3, 15
      j    z, rb1
      addi r2, 1
rb1:  djnz r1, rb
      call rslot           ; the parity bit
      tstb r4, 0
      j    z, rp
      addi r2, 1
rp:   shri r3, 8           ; the byte
      call rslot           ; the stop bits; r1 is 0 here, and becomes 2 if one is low
      tstb r4, 0
      j    nz, rs1
      ldi  r1, 2
rs1:  call rslot
      tstb r4, 0
      j    nz, rs2
      ldi  r1, 2
rs2:  ldi  r4, 1
      and  r2, r4          ; 1 if data and parity together have an odd number of 1s
      or   r1, r2
      shli r1, 8
      or   r3, r1
put:  push r3
      djnz r0, rf
      call one             ; the IDLE bit the programmer sends before its next start bit
      jmp  cmd

; send r0 IDLE bits
idles: ldi r1, 0xff
      and  r0, r1
      j    z, cmd
i1:   call one
      djnz r0, i1
      jmp  cmd

; BREAK: 12 bits low
brk:  ldi  r3, 12
b1:   call zero
      djnz r3, b1
      jmp  cmd

; one PDI_CLK period. tslot drives PDI_DATA from bit 0 of r1 after the falling edge; rslot leaves
; it alone. At the rising edge r4 gets the pins (bit 0: PDI_DATA, as it was 2 cycles before).
one:  ldi  r1, 1
      jmp  tslot
zero: ldi  r1, 0
tslot: wait time r7
      add  r7, r6
      pin  p8, clr
      outg 0, r1
      jmp  rise
rslot: wait time r7
      add  r7, r6
      pin  p8, clr
rise: wait time r7
      add  r7, r6
      pin  p8, set
      inp  r4, 0
      ret
