; XY2-100 controller (sends X and Y positions to a scan head), 50 MHz clock.
; Clock 2 MHz (25 cycles: 12 high, 13 low), frame = 20 clocks = 500 cycles = 10 us, back to back.
; Pins: p8 = CLK, p9 = SYNC, p10 = X, p11 = Y (group 0, bit 0 = CLK ... bit 3 = Y), STATUS in = p19.
; Registers: r0 x, r1 y, r2 mask, r3 value for group 0, r4 deadline, r5 staged X,
;            r6 status shift register, r7 temp / ones counter (x ones + 32 * y ones)
; Event flags: 0 = X staged (waiting for Y), 1 = a reply is due.

        ldi   r7, 104           ; group0: base pin 8, 4 pins (104 = 8 + 3*32)
        csrw  group0, r7
        csrwi tmo, 0
        csrwi jflag, 0
        clrf  0
        clrf  1
        ldi   r7, 0
        outg  0, r7             ; all four lines low
        ldi   r0, 0
        ldih  r0, 0x80          ; start at mid field
        mov   r1, r0
        ldi   r5, 0
        ldi   r3, 3             ; CLK=1 SYNC=1 X=0 Y=0
        csrr  r4, time_lo
        addi  r4, 40

frame:
; ---- slot 1: C2 = 0.  Mailbox in the high phase.
        wait  time r4
        outg  0, r3             ; rising edge
        addi  r4, 12
        j     mbx_data, have
        j     always mdone
have:   pull  r7
        j     jflag_set, isy
        mov   r5, r7            ; first word of a pair: X, staged
        sig   0
        j     always mdone
isy:    mov   r0, r5            ; second word: Y, commit both
        mov   r1, r7
        clrf  0
        sig   1                 ; reply due after this frame
mdone:  wait  time r4
        pin   p8, clr           ; falling edge
        addi  r4, 13

; ---- slot 2: C1 = 0
        wait  time r4
        outg  0, r3
        addi  r4, 12
        ldi   r3, 15            ; slot 3: C0 = 1 on both channels
        wait  time r4
        pin   p8, clr
        addi  r4, 13

; ---- slot 3: C0 = 1; prepare bit D15
        wait  time r4
        outg  0, r3
        addi  r4, 12
        ldi   r2, 0
        ldih  r2, 0x80
        ldi   r7, 0
        ldi   r3, 3
        tst   r0, r2
        j     z, a3
        addi  r3, 4
        addi  r7, 1
a3:     wait  time r4
        pin   p8, clr
        addi  r4, 13
        tst   r1, r2
        j     z, b3
        addi  r3, 8
        addi  r7, 32
b3:     shri  r2, 1             ; r2 = mask of the next bit

; ---- slots 4 to 18: data bits D15 to D1; each prepares the next bit and samples STATUS
loop:   wait  time r4
        outg  0, r3             ; rising edge, data changes with it
        addi  r4, 12
        ldi   r3, 3
        tst   r0, r2
        j     z, lx
        addi  r3, 4
        addi  r7, 1
lx:     wait  time r4
        pin   p8, clr
        addi  r4, 13
        tst   r1, r2
        j     z, lyz
        addi  r3, 8
        addi  r7, 32
        j     always lyd
lyz:    nop
        nop
        nop
lyd:    pin   p19, sample       ; 6 cycles after the falling edge reached the pad
        rlc   r6, 1
        shri  r2, 1
        j     nz, loop

; ---- slot 19: D0; prepare the parity slot (even number of ones in the whole frame)
        wait  time r4
        outg  0, r3
        addi  r4, 12
        ldi   r3, 1             ; CLK=1, SYNC=0
        tstb  r7, 0
        j     nz, p1
        addi  r3, 4             ; even count of data ones: parity bit 1 (C0 is one more 1)
p1:     tstb  r7, 5
        j     nz, p2
        addi  r3, 8
p2:     wait  time r4
        pin   p8, clr
        addi  r4, 13
        dly   4
        pin   p19, sample
        rlc   r6, 1

; ---- slot 20: parity, SYNC low.  Reply with the status word if one is due.
        wait  time r4
        outg  0, r3
        addi  r4, 12
        csrr  r7, flags
        tstb  r7, 1
        j     z, np
        csrwi tmo, 1            ; push without waiting: gives up at once if the outbox is full
        push  r6
        csrwi tmo, 0
        j     t, np             ; full: try again next frame
        clrf  1
np:     wait  time r4
        pin   p8, clr
        addi  r4, 13
        ldi   r3, 3
        jmp   frame
