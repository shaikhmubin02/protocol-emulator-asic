; iec.s: the computer's side of the Commodore serial bus (IEC): commands under ATN, bytes to a
; listening device, and the turnaround to read bytes from a talking one. Written after the RTL
; freeze: firmware only.
;
; Three open-collector lines, ATN, CLK and DATA: true is low, and a line is true if anyone pulls
; it. For each byte, the turnaround and the release the program follows the order of line
; changes of Commodore's C64 KERNAL, which differs from it in two places: it waits 1 ms before
; every command byte, a secondary address too, where this program waits only after pulling ATN;
; and for UNTALK and UNLISTEN it changes CLK before ATN. The times are inside the limits of the
; SERIAL BUS TIMING table (Commodore 64 Programmer's Reference Guide, page 365), in whole units
; of 20 us that the host gives:
; - a command: ATN and CLK true, DATA let go, then 1 ms for every device to pull DATA true;
; - a byte, as talker: 100 us after the last one (Tbb), DATA must be true (a listener is there:
;   if not, "device not present"); CLK let go (ready to send); wait until every listener lets
;   go of DATA (ready for data); for the last byte of a message (EOI) wait for a listener to pull
;   DATA true and let it go again; CLK true; then 8 bits, least significant first, each with the
;   bit on DATA (let go for a 1) and CLK true for 60 us (Ts), then CLK let go for 60 us (Tv);
;   then CLK true, DATA let go, and the listener must pull DATA true within 1 ms (else a frame
;   error);
; - ATN let go 20 us after the last command byte (Tr), the computer still holding CLK true;
; - after TALK and a secondary address, the turnaround: DATA true, ATN let go, CLK let go 20 us
;   later (Ttk); the device must pull CLK true within 1 ms (my limit: the KERNAL waits for ever);
; - a byte, as listener: when the talker lets go of CLK, DATA let go; if CLK is not true again
;   within 260 us the talker signals EOI (the talker must take CLK within 200 us otherwise, and
;   the KERNAL waits 256 us), answered with DATA true for 80 us; the bits are read
;   while CLK is let go; then DATA true to accept the byte. After the last byte, DATA is let go
;   60 us later;
; - to end: ATN let go 20 us after the last byte, then CLK and DATA 60 us later.
;
; Pins: p0 (uio[0]) DATA, p1 (uio[1]) CLK, p2 (uio[2]) ATN, open drain.
; Host: first 20 us in cycles (1000 at 50 MHz). Then:
;   0x01cc  send cc under ATN (LISTEN 0x20 | device, TALK 0x40 | device, UNLISTEN 0x3F,
;           UNTALK 0x5F, a secondary address 0x60 | sa, CLOSE 0xE0 | sa, OPEN 0xF0 | sa)
;   0x02dd  send dd as data (letting go of ATN first if it is true); 0x03dd: the last byte (EOI)
;   0x0400  let go of all lines; the program answers 0x8000
;   0x0500  turn the bus around and read bytes up to the last: 0x00bb each, 0x01bb the last
; Errors, after which every line is let go: 0x8001 device not present, 0x8002 frame error (a
; byte not accepted within 1 ms), 0x8003 no talker after the turnaround. Where the table sets no
; limit (ready to send, ready for data, an EOI answer), and inside a byte, the program waits
; for the other side without one: a device that stops in the middle of a byte stops it too.
;
; Registers: r7 20 us, r6 1 while ATN is true, r5 the deadline, r4 counts, r3 the host word, r2
; the byte, r1 bits or the EOI flag, r0 scratch.

      pin  p0, hiz
      pin  p1, hiz
      pin  p2, hiz
      pull r7
      ldi  r6, 0

cmd:  pull r3
      mov  r0, r3
      shri r0, 8
      cmpi r0, 1
      j    z, atn
      cmpi r0, 4
      j    z, rel
      cmpi r0, 5
      j    z, recv
      tstb r6, 0           ; data: ATN let go first
      j    z, dat
      call scatn
dat:  call send
      jmp  cmd

atn:  tstb r6, 0
      j    nz, atn1        ; ATN already true: one more command byte
      pin  p2, clr         ; ATN true
      pin  p1, clr         ; CLK true
      pin  p0, hiz
      ldi  r6, 1
      ldi  r4, 50
      call units           ; 1 ms for the devices to pull DATA true
atn1: call send
      jmp  cmd

rel:  call scatn
      ldi  r4, 3
      call units
      pin  p1, hiz
      pin  p0, hiz
      ldi  r0, 0
      ldih r0, 0x80
      push r0
      jmp  cmd

; the turnaround, then bytes from the talker up to the last
recv: ldi  r4, 1
      call units           ; Tr
      pin  p0, clr         ; DATA true
      pin  p2, hiz         ; ATN let go
      ldi  r6, 0
      ldi  r4, 1
      call units           ; Ttk
      pin  p1, hiz         ; CLK let go: the device takes it
      csrw tmo, r7
      ldi  r4, 50
rt:   wait pin p1, 0
      j    nt, rb0
      djnz r4, rt
      ldi  r0, 3           ; no talker
      jmp  err
rb0:  csrwi tmo, 0
rby:  wait pin p1, 1       ; ready to send
      pin  p0, hiz         ; ready for data
      ldi  r1, 0
      csrw tmo, r7
      ldi  r4, 13
re:   wait pin p1, 0       ; CLK true within 260 us...
      j    nt, rbits
      djnz r4, re
      csrwi tmo, 0         ; ...or EOI: answer it
      pin  p0, clr
      ldi  r4, 4
      call units           ; DATA true for 80 us
      pin  p0, hiz
      ldi  r1, 1
      wait pin p1, 0
rbits: csrwi tmo, 0
      ldi  r4, 8
rbit: wait pin p1, 1       ; CLK let go: the bit is on DATA
      pin  p0, sample
      rrc  r2, 1
      wait pin p1, 0
      djnz r4, rbit
      pin  p0, clr         ; the byte is accepted
      shri r2, 8
      shli r1, 8
      or   r2, r1
      push r2
      tstb r2, 8
      j    z, rby
      ldi  r4, 3
      call units           ; after the last byte
      pin  p0, hiz
      jmp  cmd

; send: the byte in r3 as talker; with EOI if r3 is 0x03dd
send: ldi  r4, 5
      call units           ; Tbb
      pin  p0, sample
      j    c, nodev        ; DATA let go: nobody is listening
      pin  p1, hiz         ; ready to send
      wait pin p0, 1       ; ready for data
      mov  r0, r3
      shri r0, 8
      cmpi r0, 3
      j    nz, se1
      wait pin p0, 0       ; EOI: the listener answers
      wait pin p0, 1
se1:  pin  p1, clr
      csrr r5, time_lo
      mov  r2, r3
      ldi  r1, 8
sb:   rrc  r2, 1           ; the next bit into C
      j    c, s1
      pin  p0, clr
      jmp  s2
s1:   pin  p0, hiz
s2:   ldi  r4, 3
      call more            ; Ts
      pin  p1, hiz         ; the bit is valid
      ldi  r4, 3
      call more            ; Tv
      pin  p1, clr
      pin  p0, hiz
      djnz r1, sb
      csrw tmo, r7         ; the listener accepts within 1 ms
      ldi  r4, 50
sf:   wait pin p0, 0
      j    nt, sok
      djnz r4, sf
      ldi  r0, 2           ; frame error
      jmp  err
sok:  csrwi tmo, 0
      ret

; scatn: ATN let go, 20 us after the last byte
scatn: ldi r4, 1
      call units
      pin  p2, hiz
      ldi  r6, 0
      ret

; units: wait r4 units from now; more: r4 units from the deadline r5
units: csrr r5, time_lo
more: add  r5, r7
      wait time r5
      djnz r4, more
      ret

nodev: ldi r0, 1
err:  csrwi tmo, 0
      pin  p2, hiz
      pin  p1, hiz
      pin  p0, hiz
      ldi  r6, 0
      ldih r0, 0x80
      push r0
      jmp  cmd
