; Sony SIRC (12-bit) transmitter, 40 kHz carrier, LED on pin 8 (uo[0]), active high.
; All times are multiples of T = 600 us = 30000 cycles at 50 MHz. One carrier period = 1250 cycles
; (312 on, 938 off, 25% duty). Frame = 4T start burst, 1T space, then per bit: 1T or 2T burst + 1T space,
; padded to 75T = 45 ms start to start.
; r0 code, r1 scratch, r2 frame count, r3 bits left, r4 = 938, r5 = 312, r6 units left in frame,
; r7 running deadline (time chain, never re-read between repeated frames)

        csrwi tmo, 0
        pin   p8, clr
        ldi   r4, 0xAA
        ldih  r4, 0x03          ; 938
        ldi   r5, 0x38
        ldih  r5, 0x01          ; 312
idle:   call  decode
        cmpi  r2, 0
        j     z, idle
        csrr  r7, time_lo
again:  ldi   r6, 75
        call  frame
        j     mbx_data, upd
        cmpi  r2, 15
        j     z, again
        subi  r2, 1
        j     nz, again
        jmp   idle
upd:    call  decode
        cmpi  r2, 0
        j     z, idle
        jmp   again

decode: pull  r0
        mov   r2, r0
        shri  r2, 12
        shli  r0, 4
        shri  r0, 4
        ret

frame:  call  mark_unit
        call  mark_unit
        call  mark_unit
        call  mark_unit
        call  space_unit
        mov   r3, r0            ; work on a copy; r0 keeps the code for the next frame
        ldi   r1, 0
        ldih  r1, 0x10
        or    r3, r1            ; marker bit 12: the loop ends when only the marker is left
bitlp:  tstb  r3, 0
        j     z, b0
        call  mark_unit
b0:     call  mark_unit
        call  space_unit
        shri  r3, 1
        cmpi  r3, 1
        j     nz, bitlp
rest:   cmpi  r6, 0
        j     z, fdone
        call  space_unit
        jmp   rest
fdone:  ret

; 24 carrier periods = 600 us
mark_unit:
        subi  r6, 1
        ldi   r1, 24
mu:     wait  time r7           ; start of this carrier period (r7 = its deadline)
        pin   p8, set
        add   r7, r5
        wait  time r7
        pin   p8, clr
        add   r7, r4
        djnz  r1, mu
        ret

; 600 us of silence (30000 = 0x7530)
space_unit:
        subi  r6, 1
        ldi   r1, 0x30
        ldih  r1, 0x75
        add   r7, r1            ; r7 = exact end of the space
        mov   r1, r7
        subi  r1, 48            ; wake 48 cycles early so the next burst's own wait,
        wait  time r1           ; not the call overhead, places its first rising edge
        ret
