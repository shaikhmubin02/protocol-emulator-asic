; adb.s: the host side of the Apple Desktop Bus: commands, the devices' answers to Talk, data for
; Listen, the global reset, and service requests. Written after the RTL freeze: firmware only.
;
; From Apple's Guide to the Macintosh Family Hardware (2nd edition, 1990), chapter 8: one
; open-collector line, pulled high. Every bit is a 100 us cell that starts with a falling edge: a
; 0 is low for 65 us and high for 35, a 1 low for 35 and high for 65. A command is an Attention
; signal (low 800 us), a Sync (high 65 us), the command byte (address, command, register; most
; significant bit first, as Figure 8-13 draws it) and a stop bit (low 70 us from the host). A data
; packet, from the host after a Listen or from the device after a Talk, is a start bit, 2 to 8
; bytes and a stop bit (a 0), 140 to 260 us after the command's stop bit. The Guide does not give
; the start bit's value; the program sends and expects a 1. A device that wants
; service holds the line low past the end of a stop bit (140 us or more). A global reset is the
; line low for 3 ms or more.
;
; The program sends with the nominal times, in units of 5 us that the host gives. 10 us after the
; command's stop bit it looks for a service request; its data packet for a Listen starts 200 us
; after that, 210 us after the stop bit (after a service request: 200 us after the device lets
; go). A packet's stop bit has no falling edge after it, so a
; receiver can only tell that the packet is over when the line stays high longer than a bit cell:
; the program leaves the line free for 200 us after every transaction. It reads a bit as a 1 if
; the line was low for less than 50 us; a packet ends when no bit cell starts for 300 us, and a
; Talk that nothing answers within 310 us of the stop bit (or of the end of a service request)
; gets no answer. The global reset is
; 3.1 ms, a little over the Guide's 3.0 ms.
;
; Limits: a service request is looked for after a command's stop bit only (the Guide allows one
; on any transaction; on the stop bit of a device's Talk answer it reads as a bad packet), and
; the program waits for the device that holds the line low to let go, for as long as it takes.
; The data words of a Listen must be in the inbox as the packet goes out: one that comes late
; shortens the bit cell that follows.
;
; Pin: p0 (uio[0]) the ADB line, open drain.
; Host: first 5 us in cycles (250 at 50 MHz). Then:
;   0x01cc  send the command byte cc; for a Talk (bits 3:2 = 11) read the answer; for a Listen
;           (10) then send the data words that follow: 0x02dd, and 0x03dd for the last byte
;   0x0400  a global reset (the line low for 3 ms)
; The program answers each with the bytes read, 0x00bb each, then 0x8000 | n, n the number of
; bytes (0: no answer), | 0x2000 if the packet was not a start bit, whole bytes and a stop bit,
; | 0x4000 if a device held the stop bit low for service.
;
; Registers: r7 5 us, r6 50 us, r5 the deadline (or a time), r4 counts, r3 the host word, r2 the
; bits, r1 the answer word, r0 scratch.

      pin  p0, hiz
      pull r7
      mov  r6, r7          ; 50 us = 10 units
      shli r6, 2
      add  r6, r7
      shli r6, 1

cmd:  pull r3
      ldi  r1, 0
      ldih r1, 0x80
      mov  r0, r3
      shri r0, 8
      cmpi r0, 4
      j    z, rst
      csrr r5, time_lo     ; Attention: low 800 us
      pin  p0, clr
      ldi  r4, 160
      call more
      pin  p0, hiz         ; Sync: high 65 us, up to the first bit's falling edge
      ldi  r4, 13
      call more
      mov  r2, r3
      shli r2, 8
      ldi  r0, 8
      call sbyte           ; the command byte
      pin  p0, clr         ; the stop bit: low 70 us
      ldi  r4, 14
      call more
      pin  p0, hiz
      ldi  r4, 2
      call more            ; 10 us after letting go: is a device holding the line low?
      pin  p0, sample
      j    c, nsrq
      ldi  r0, 0
      ldih r0, 0x40        ; a service request
      or   r1, r0
      wait pin p0, 1
nsrq: mov  r0, r3
      shri r0, 2
      ldi  r2, 3
      and  r0, r2
      cmpi r0, 3
      j    z, talk
      cmpi r0, 2
      j    z, lsn
done: csrr r5, time_lo     ; the line free for 200 us, longer than any bit cell, so that every
      ldi  r4, 40          ; device knows the transaction is over
      call more
      push r1
      jmp  cmd

; Listen: 200 us after the stop bit, a start bit, the host's bytes, a stop bit
lsn:  csrr r5, time_lo
      ldi  r4, 40
      call more
      ldi  r2, 0
      ldih r2, 0x80        ; the start bit, a 1
      ldi  r0, 1
      call sbyte
l1:   pull r3
      mov  r2, r3
      shli r2, 8
      ldi  r0, 8
      call sbyte
      mov  r0, r3
      shri r0, 8
      cmpi r0, 3
      j    nz, l1
      pin  p0, clr         ; the stop bit, a 0
      ldi  r4, 13
      call more
      pin  p0, hiz
      jmp  done

; Talk: the device's data packet, if any; each wait gives up after 5 us
talk: ldi  r2, 0
      ldi  r4, 0           ; bits read
      csrw tmo, r7
t0:   ldi  r0, 60          ; a cell must start within 300 us
t1:   wait pin p0, 0
      j    nt, cell
      djnz r0, t1
      jmp  tend
cell: csrr r5, time_lo     ; the cell's falling edge
      ldi  r0, 40          ; low for 200 us at most
c1:   wait pin p0, 1
      j    nt, c2
      djnz r0, c1
      jmp  bad
c2:   csrr r0, time_lo
      sub  r0, r5          ; the low time
      cmp  r0, r6          ; C = 1 if shorter than 50 us: a 1
      rlc  r2, 1
      addi r4, 1
      cmpi r4, 1
      j    nz, c3
      tstb r2, 0           ; the first bit is the start bit, a 1
      j    z, bad
      jmp  t0
c3:   mov  r0, r4
      subi r0, 1
      ldi  r5, 7
      and  r0, r5
      j    nz, t0
      mov  r0, r2          ; 8 more bits: a byte
      ldi  r5, 0xff
      and  r0, r5
      csrwi tmo, 0         ; (a push must not give up)
      push r0
      csrw tmo, r7
      addi r1, 1
      jmp  t0
tend: csrwi tmo, 0
      tst  r4, r4
      j    z, done         ; no answer
      mov  r0, r4          ; a start bit, whole bytes and a stop bit: 8n + 2 bits...
      subi r0, 2
      ldi  r5, 7
      and  r0, r5
      j    nz, bad
      tstb r2, 0           ; ...the last a 0
      j    z, done
bad:  csrwi tmo, 0
      ldi  r0, 0
      ldih r0, 0x20
      or   r1, r0
      jmp  done

rst:  csrr r5, time_lo
      pin  p0, clr
      ldi  r4, 0x6C
      ldih r4, 0x02        ; 620 units: 3.1 ms
      call more
      pin  p0, hiz
      jmp  done

; sbyte: the top r0 bits of r2 as bit cells, most significant first, from the deadline r5. Uses r4.
sbyte: pin p0, clr         ; the cell starts
      tstb r2, 15
      j    z, s0
      ldi  r4, 7           ; a 1: low 35 us, high 65
      call more
      pin  p0, hiz
      ldi  r4, 13
      jmp  s1
s0:   ldi  r4, 13          ; a 0: low 65 us, high 35
      call more
      pin  p0, hiz
      ldi  r4, 7
s1:   call more
      shli r2, 1
      djnz r0, sbyte
      ret

; more: wait r4 units from the deadline r5
more: add  r5, r7
      wait time r5
      djnz r4, more
      ret
