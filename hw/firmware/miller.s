; ISO/IEC 14443 type A reader-to-card frames (100 % ASK, modified Miller, fc/128) at 50 MHz.
; Envelope on pin 8 (uo[0]): high = carrier on, low = pause. Idle level is high.
; Bit time 472 cycles (9.44 us), pause 125 cycles (2.50 us), X pause starts 236 cycles in.
; Registers: r1 unit being sent (bit 0 first, parity in bit 8), r2 bits left in the unit,
; r3 last (1 after a sequence X), r4 CRC_A, r5 data bits not yet loaded, r6 slot deadline,
; r7 read-ahead byte, r0 scratch. CSRs used as spare memory (bit engine is never turned on):
; BAUD = start time of the frame, BAUDF = CRC to send (1 both bytes, 2 high byte left),
; RXCFG = guard between frame starts, in units of 8 cycles.

start:
    pin p8, set                  ; field on
    ldi r0, 0x9B
    ldih r0, 0x0C                ; 3227 * 8 = 25816 cycles >= 7000/fc
    csrw rxcfg, r0
    csrr r6, time_lo
    ldi r7, 13                   ; initial guard: 13 * 20000 cycles = 5.2 ms (> 5 ms)
ig:
    ldi r0, 0x20
    ldih r0, 0x4E
    add r6, r0
    wait time r6
    djnz r7, ig

main:
    pull r0                      ; command word
    mov r1, r0
    shri r1, 12
    cmpi r1, 1
    j z, doframe
    cmpi r1, 2
    j z, setguard
bad:
    ldi r0, 0xFF
    ldih r0, 0xFF
    push r0
    jmp main
setguard:
    shli r0, 4
    shri r0, 4
    csrw rxcfg, r0
    ldi r0, 2
    push r0
    jmp main

doframe:
    mov r5, r0
    shli r5, 8
    shri r5, 8                   ; N data bits
    mov r1, r0
    shri r1, 8
    shli r1, 15
    shri r1, 15                  ; CRC flag
    csrw baudf, r1
    cmpi r5, 0
    j z, bad
    pull r7                      ; first byte
    ldi r4, 0x63
    ldih r4, 0x63                ; CRC_A start value
    ldi r3, 0
    call loadunit
    csrr r6, time_lo
    addi r6, 40
    csrw baud, r6
    call seqZ                    ; start of communication
bits:
    tstb r1, 0
    j z, zero
    call seqX
    ldi r3, 1
    jmp adv
zero:
    tstb r3, 0
    j nz, zy
    call seqZ
    jmp adv
zy:
    call seqY
    ldi r3, 0
adv:
    shri r1, 1
    djnz r2, bits
    cmpi r5, 0
    j z, enddata
    call loadunit
    jmp bits
enddata:
    csrr r0, baudf
    tst r0, r0
    j z, eof
    cmpi r0, 1
    j nz, crchi
    csrwi baudf, 2
    mov r1, r4
    shli r1, 8
    shri r1, 8
    jmp crcunit
crchi:
    csrwi baudf, 0
    mov r1, r4
    shri r1, 8
crcunit:
    call addpar
    jmp bits
eof:                             ; end of communication: a logic 0, then a sequence Y
    tstb r3, 0
    j nz, eofy
    call seqZ
    jmp eof2
eofy:
    call seqY
eof2:
    call seqY
    wait time r6                 ; end of the last slot
    ldi r0, 1
    push r0                      ; frame sent
    csrr r0, time_lo
    csrr r1, baud
    sub r0, r1                   ; time since the start of the frame
    csrr r1, rxcfg
    shli r1, 3
    cmp r0, r1
    j nc, main
    sub r1, r0                   ; guard time still to wait
    csrr r0, time_lo
    add r0, r1
    wait time r0
    jmp main

; load the next unit: r7 -> r1, r2; pulls the byte after it
loadunit:
    mov r1, r7
    shli r1, 8
    shri r1, 8
    cmpi r5, 8
    j c, partial
    subi r5, 8
    j z, nopull
    pull r7
nopull:
    call crcbyte
    jmp addpar
partial:
    mov r2, r5
    ldi r5, 0
    ret

; r1 = byte: put odd parity in bit 8, r2 = 9
addpar:
    mov r0, r1
    mov r2, r0
    shri r2, 4
    xor r0, r2
    mov r2, r0
    shri r2, 2
    xor r0, r2
    mov r2, r0
    shri r2, 1
    xor r0, r2
    tstb r0, 0
    j nz, parok
    ldi r0, 0
    ldih r0, 1
    or r1, r0
parok:
    ldi r2, 9
    ret

; r1 = byte: CRC_A update of r4
crcbyte:
    mov r0, r1
    mov r2, r4
    shli r2, 8
    shri r2, 8
    xor r0, r2
    mov r2, r0
    shli r2, 12
    shri r2, 8
    xor r0, r2
    shri r4, 8
    mov r2, r0
    shli r2, 8
    xor r4, r2
    mov r2, r0
    shli r2, 3
    xor r4, r2
    mov r2, r0
    shri r2, 4
    xor r4, r2
    ret

; the three sequences; each starts at the deadline in r6 and adds one bit time to it
seqZ:
    wait time r6
    pin p8, clr
    dly 123
    pin p8, set
    jmp tail
seqX:
    wait time r6
    dly 235
    pin p8, clr
    dly 123
    pin p8, set
    jmp tail
seqY:
    wait time r6
tail:
    ldi r0, 0xD8
    ldih r0, 0x01
    add r6, r0
    ret
