; qi_tx.s: the packets a Qi power receiver sends to the power transmitter, after The Qi Wireless
; Power Transfer System, Power Class 0 Specification, Parts 1 and 2: Interface Definitions,
; version 1.2.3 (Wireless Power Consortium), 5.2.2. Written after the RTL freeze: firmware, and
; S/PDIF's biphase-mark fabric configuration (bmc_tx in hw/post/fabric_post.ml) used as it is.
;
; 5.2.2.2: differential bi-phase, at f_CLK = 2 kHz: every bit starts with a transition, and a ONE
; has a second one in the middle of the bit. That is the biphase-mark rule bmc_tx computes, so the
; bit engine sends the bits through the fabric, one half bit a tick. 5.2.2.3: a byte is 11 bits,
; a ZERO start bit, the 8 data bits LSB first, an odd parity bit and a ONE stop bit. 5.2.2.4: a
; packet is a preamble of 11 to 25 ONE bits, the header, the message and a checksum, the XOR of
; the header and the message bytes. Table 25: the message size follows from the header, and the
; program works it out. After a packet the line goes back to 0 (the modulator off), and it stays
; there for at least 7 ms, the target t_silent of Table 17 (5.1.3.3; at least 6 ms), before the
; next preamble.
;
; Pin: p8 (uo[0]) to the communications modulator.
; Host: the half-bit tick in cycles (12500 for 2 kHz at 50 MHz) and the preamble's length in bits
; (11 to 25); then per packet the header and the message bytes, one a word. The program adds the
; parity bits and the checksum.
;
; r7 time   r6 preamble bits   r5 the tick   r4 parity, counts   r3 the word sent   r2 message
; bytes left   r1 the checksum   r0 a byte

      pull r5
      csrw baud, r5
      pull r6
      ldi  r0, 0x42
      ldih r0, 0x02        ; fabctl: line = element 1, hold = element 2, hold on; ext2 = 0, so
      csrw fabctl, r0      ; never the raw mode S/PDIF's preambles use

next: pull r0              ; the header
      ldi  r1, 0
; the message size, Table 25
      mov  r2, r0
      shri r2, 5
      j    nz, s1
      ldi  r2, 1           ; 0x00 to 0x1F: 1 byte
      jmp  sz
s1:   tstb r0, 7
      j    nz, s2
      mov  r2, r0
      shri r2, 4           ; 0x20 to 0x7F: 2 + (header - 32) / 16, which is header / 16
      jmp  sz
s2:   cmpi r2, 7
      j    z, s3
      mov  r2, r0
      shri r2, 3
      subi r2, 8           ; 0x80 to 0xDF: 8 + (header - 128) / 8
      jmp  sz
s3:   mov  r2, r0
      shri r2, 2
      subi r2, 36          ; 0xE0 to 0xFF: 20 + (header - 224) / 4

; the preamble: ONE bits, as 1-bit words
sz:   ldi  r3, 0
      ldih r3, 0x05        ; txcfg: 1 bit, LSB first, pin 8, through the fabric, idle 0
      csrw txcfg, r3
      ben  1               ; the fabric's start values; the first tick a half bit from now
      ldi  r3, 1
      mov  r4, r6
pre:  tx   r3
      djnz r4, pre
      wait event tx_empty  ; the last preamble bit is in the shifter: the next word is 11 bits
      ldi  r3, 0x0a
      ldih r3, 0x05
      csrw txcfg, r3
      call byte            ; the header
msg:  pull r0
      call byte
      djnz r2, msg
      mov  r0, r1          ; the checksum
      call byte

; when the shifter is empty, the next tick puts the line at its idle level, 0: the modulator off
done: csrr r3, bstat
      tstb r3, 1
      j    z, done
      wait event tick
      ben  0               ; the pin keeps that 0
      csrr r7, time_lo
      ldi  r4, 28          ; 28 half bits of silence: 7 ms
sil:  add  r7, r5
      wait time r7
      djnz r4, sil
      jmp  next

; byte: hand r0 to the shifter as start (0), the 8 data bits LSB first, odd parity and stop (1),
; and add it to the checksum
byte: xor  r1, r0
      mov  r3, r0
      ldi  r4, 1           ; 1 + the number of 1s: its bit 0 is the odd parity bit
par:  tst  r3, r3
      j    z, pdone
      shri r3, 1
      j    nc, par
      addi r4, 1
      jmp  par
pdone: mov r3, r0
      shli r3, 1           ; the start bit, then the data in bits 1 to 8
      tstb r4, 0
      j    z, even
      ldi  r4, 0
      ldih r4, 0x06        ; the parity bit and the stop bit
      jmp  put
even: ldi  r4, 0
      ldih r4, 0x04        ; the stop bit
put:  or   r3, r4
      tx   r3
      ret
