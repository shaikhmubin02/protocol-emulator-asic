; Futaba SBUS frame sender (receiver side), 100000 baud 8E2 inverted, 50 MHz.
; Registers: r0 value to pack, r1 bits left, r2 byte accumulator, r3 bits until byte full,
;            r4 r5 temporaries, r6 frame start time, r7 first word of a frame.
; GROUP0 CSR is used as storage for the frame period (in half milliseconds).
        csrwi tmo, 0
        csrwi crcctl, 0
        csrwi baudf, 0
        csrwi group0, 28        ; default period 28 x 0.5 ms = 14 ms
        ldi r0, 0xF4
        ldih r0, 0x01
        csrw baud, r0           ; 500 cycles = 10 us per bit
        ldi r0, 0x0B
        ldih r0, 0x01
        csrw txcfg, r0          ; 12 bits, LSB first, TX pin 8, no fabric, idle level 0
        ldi r3, 8
        ben 1
main:
        wait event mailbox
        pull r7
        tstb r7, 15
        j z, frame
        ldi r5, 0xFF            ; control word 0x80nn: period = nn half milliseconds, nn >= 8
        and r7, r5
        cmpi r7, 8
        j nc, cfg_ok
        ldi r7, 8
cfg_ok:
        csrw group0, r7
        jmp main
frame:
        csrr r6, time_lo
        ldi r3, 8
        ldi r0, 0x0F
        ldi r1, 8
        call putbits            ; header
        mov r0, r7
        ldi r1, 11
        call putbits            ; channel 1
        pull r0
        ldi r1, 11
        call putbits            ; channel 2
        pull r0
        ldi r1, 11
        call putbits            ; channel 3
        pull r0
        ldi r1, 11
        call putbits            ; channel 4
        pull r0
        ldi r1, 11
        call putbits            ; channel 5
        pull r0
        ldi r1, 11
        call putbits            ; channel 6
        pull r0
        ldi r1, 11
        call putbits            ; channel 7
        pull r0
        ldi r1, 11
        call putbits            ; channel 8
        pull r0
        ldi r1, 11
        call putbits            ; channel 9
        pull r0
        ldi r1, 11
        call putbits            ; channel 10
        pull r0
        ldi r1, 11
        call putbits            ; channel 11
        pull r0
        ldi r1, 11
        call putbits            ; channel 12
        pull r0
        ldi r1, 11
        call putbits            ; channel 13
        pull r0
        ldi r1, 11
        call putbits            ; channel 14
        pull r0
        ldi r1, 11
        call putbits            ; channel 15
        pull r0
        ldi r1, 11
        call putbits            ; channel 16
        pull r0
        ldi r5, 0x0F
        and r0, r5
        ldi r1, 8
        call putbits            ; flags
        ldi r0, 0
        ldi r1, 8
        call putbits            ; footer
        ldi r5, 0xA8
        ldih r5, 0x61           ; 25000 cycles = 0.5 ms
        add r6, r5
        add r6, r5
        add r6, r5
        add r6, r5
        add r6, r5              ; 2.5 ms after the frame start, already in the past
        csrr r4, group0
        subi r4, 5
gap:
        add r6, r5
        wait time r6
        djnz r4, gap
        jmp main

putbits:
pb1:
        rrc r0, 1
        rrc r2, 1
        djnz r3, pb2
        call sendbyte
pb2:
        djnz r1, pb1
        ret

sendbyte:
        shri r2, 8
        mov r4, r2
        shri r4, 4
        xor r4, r2
        mov r5, r4
        shri r5, 2
        xor r4, r5
        mov r5, r4
        shri r5, 1
        xor r4, r5
        ldi r5, 1
        and r4, r5
        xor r4, r5
        shli r4, 9
        ldi r5, 0xFF
        xor r2, r5
        shli r2, 1
        addi r2, 1
        or r2, r4
        tx r2
        ldi r3, 8
        ret
