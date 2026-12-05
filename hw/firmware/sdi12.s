; sdi12.s: an SDI-12 data recorder: breaks, commands, and the sensors' responses, for the host to
; act on. Written after the RTL freeze: firmware only.
;
; SDI-12 (version 1.4) uses one line in negative logic: marking, binary 1, is the low voltage, and
; spacing, binary 0, the high one; the line idles marking. Characters are 1200 baud, a start bit,
; 7 data bits least significant first, even parity, a stop bit. Here the pins carry the line's
; voltage (1 = spacing), so the bit engine sends each frame inverted, with its idle level low.
; - A break: spacing for 15 bit times (12.5 ms; the standard asks 12 ms or more), then marking
;   for 12 bit times (10 ms; a sensor needs 8.33 ms) before the command.
; - A command's characters go back to back. When the stop bit of its last character has gone out,
;   the program lets go of the line (the standard allows 7.5 ms) and reads the response. The bit
;   engine hands over a character in the middle of its stop bit, 9.5 bit times after its start
;   bit, so: the first character within 30 bit times, its start bit within about 20.5 (17.1 ms:
;   a sensor starts within 15 ms, and a recorder waits at least 16.67 ms); each next one within
;   20 bit times of the one before (a sensor may leave 1.66 ms between characters, so a character
;   ends at most about 12 bit times after the one before); up to the line feed;
;   then 11 more bit times (9.2 ms) before it drives the line again, as a sensor may hold it for
;   7.5 ms after its last character.
; - The host does what the standard leaves to the recorder: the retries, and the break before a
;   command after 87 ms of marking.
;
; Pins: p8 (uo[0]) to the line driver (the line's voltage), p9 (uo[1]) driver enable, p19 (ui[3])
; from the line receiver.
; Host: first the bit time (whole cycles, then the 1/256 fraction; 41666 and 171 at 50 MHz).
; Then: 0x0100 a break; 0x02cc a character of a command; 0x03cc its last character (the "!"),
; after which the response comes back; 0x0400 wait, with no time limit, for a message from a
; sensor (a service request). Each character read comes back as 0x00cc, 0x01cc if its frame or
; parity was wrong; 0x8001 if no response began in time, 0x8002 if one stopped before its line
; feed.
;
; Registers: r7 0x3FF (inverts a frame), r6 characters read, r5 bit times left, r4 counts or a
; frame, r3 the host word, r2 a parity bit, r1 a character, r0 scratch.

      pin  p9, clr         ; driver off
      pin  p8, clr
      pull r0
      csrw baud, r0
      pull r0
      csrw baudf, r0
      ldi  r0, 0x09
      ldih r0, 0x01        ; txcfg: 10 bits, LSB first, pin 8, idle low (marking)
      csrw txcfg, r0
      ldi  r0, 0x69
      ldih r0, 0x22        ; rxcfg: 10 bits, LSB first, pin 19, start on a rising edge
      csrw rxcfg, r0
      ben  1
      ldi  r7, 0xff
      ldih r7, 0x03

cmd:  pull r3
      mov  r0, r3
      shri r0, 8
      cmpi r0, 1
      j    z, brk
      cmpi r0, 4
      j    z, sreq
      pin  p9, set         ; a character: drive the line (marking until it starts)
      mov  r1, r3
      ldi  r0, 0x7f
      and  r1, r0
      call par
      shli r2, 8
      shli r1, 1
      or   r1, r2          ; start bit 0, the 7 bits, parity
      ldi  r0, 0
      ldih r0, 0x02
      or   r1, r0          ; stop bit 1
      xor  r1, r7          ; negative logic
      tx   r1
      mov  r0, r3
      shri r0, 8
      cmpi r0, 3
      j    nz, cmd
lst:  csrr r0, bstat       ; the last character: its stop bit is on the line...
      tstb r0, 1
      j    z, lst
      wait event tick      ; ...and over
      pin  p9, clr         ; let go of the line
      ldi  r5, 30
      jmp  lsn

sreq: ldi  r5, 0           ; no time limit
lsn:  ldi  r6, 0
      csrr r0, baud
      csrw tmo, r0         ; each wait gives up after a bit time
l1:   rx   r0
      j    nt, got
      tst  r5, r5
      j    z, l1
      djnz r5, l1
      csrwi tmo, 0
      ldi  r0, 1           ; no response
      tst  r6, r6
      j    z, e1
      ldi  r0, 2           ; a response that stopped
e1:   ldih r0, 0x80
      push r0
      jmp  cmd
got:  xor  r0, r7          ; back to binary
      mov  r4, r0
      mov  r1, r0
      shri r1, 1
      ldi  r0, 0x7f
      and  r1, r0          ; the character
      call par
      mov  r0, r4
      shri r0, 8           ; bit 0 parity, bit 1 stop
      xor  r0, r2          ; 0 if the parity is right
      ldi  r2, 2
      xor  r0, r2          ; and the stop bit 1
      ldi  r2, 1
      and  r2, r4
      or   r0, r2          ; and the start bit 0
      j    z, ok
      ldi  r0, 0
      ldih r0, 0x01
      or   r1, r0          ; a wrong frame or parity
ok:   push r1
      addi r6, 1
      ldi  r5, 20
      cmpi r1, 10          ; up to the line feed
      j    nz, l1
      csrwi tmo, 0
      ldi  r4, 11          ; the sensor may hold the line 7.5 ms more: wait 11 bit times
w1:   wait event tick
      djnz r4, w1
      jmp  cmd

brk:  pin  p9, set
      ldi  r0, 0x09
      ldih r0, 0x09        ; idle high: spacing from the next tick
      csrw txcfg, r0
      ldi  r4, 15
b1:   wait event tick
      djnz r4, b1
      ldi  r0, 0x09
      ldih r0, 0x01        ; marking again
      csrw txcfg, r0
      ldi  r4, 12
b2:   wait event tick
      djnz r4, b2
      jmp  cmd

; par: r2 = the even parity bit of the 7 bits in r1. Uses r0.
par:  mov  r2, r1
      mov  r0, r2
      shri r0, 4
      xor  r2, r0
      mov  r0, r2
      shri r0, 2
      xor  r2, r0
      mov  r0, r2
      shri r0, 1
      xor  r2, r0
      ldi  r0, 1
      and  r2, r0
      ret
