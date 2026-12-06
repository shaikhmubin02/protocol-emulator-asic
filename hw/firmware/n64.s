; N64 / GameCube controller link ("Joybus"), console side, one open-drain line on p0 (uio[0]).
; 50 MHz clock. Default bit period 4 us = 200 cycles (0: 3 us low, 1: 1 us low), console stop
; bit 1 us low. See HOST.md.
;
; CSRs used as spare storage (the bit engine is never turned on):
;   baud = bit period P in cycles, baudf = P/4 (low time of a 1 bit), jpin = command bytes,
;   txcfg = reply bits wanted, rxcfg = reply words to push back.

start:
    csrwi tmo, 0
    pin p0, hiz
    ldi r0, 200
    csrw baud, r0
    ldi r0, 50
    csrw baudf, r0

main:
    pull r0                     ; host word A
    tstb r0, 15
    j nz, config
    tstb r0, 14
    j nz, reset

; ---- transaction: A = ntx << 8 | nrx, then ceil(ntx/2) words of command bytes ----
    mov r1, r0
    shri r1, 8
    ldi r2, 15
    and r1, r2                  ; ntx
    cmpi r1, 5
    j c, ntxok
    ldi r1, 4
ntxok:
    csrw jpin, r1
    ldi r2, 0xFF
    and r0, r2                  ; nrx bytes
    cmpi r0, 11
    j c, nrxok
    ldi r0, 10
nrxok:
    mov r2, r0
    addi r2, 1
    shri r2, 1
    csrw rxcfg, r2              ; reply words
    shli r0, 3
    csrw txcfg, r0              ; reply bits
    tst r1, r1
    j z, go
    pull r2
    cmpi r1, 3
    j c, go
    pull r3
go:
    ldi r0, 0x88
    ldih r0, 0x13
    csrw tmo, r0                ; 5000 cycles = 100 us for every wait below
    csrr r1, time_lo
    addi r1, 40                 ; r1 = deadline of the next edge

    csrr r5, jpin
    tst r5, r5
    j z, txstop
    mov r0, r2
    shri r0, 8
    call txbyte
    csrr r5, jpin
    cmpi r5, 2
    j c, txstop
    mov r0, r2
    call txbyte
    csrr r5, jpin
    cmpi r5, 3
    j c, txstop
    mov r0, r3
    shri r0, 8
    call txbyte
    csrr r5, jpin
    cmpi r5, 4
    j c, txstop
    mov r0, r3
    call txbyte
txstop:
    csrr r7, txcfg              ; reply bits still missing
    wait time r1
    pin p0, clr                 ; console stop bit: 1 us low
    addi r1, 50
    wait time r1
    pin p0, hiz
    tst r7, r7
    j z, norx
    wait pin p0, 1              ; our own low has gone from the pad
    j t, rxfail
    call rxword
    j t, rxfail
    mov r2, r0
    tst r7, r7
    j z, rxend
    call rxword
    j t, rxfail
    mov r3, r0
    tst r7, r7
    j z, rxend
    call rxword
    j t, rxfail
    mov r4, r0
    tst r7, r7
    j z, rxend
    call rxword
    j t, rxfail
    mov r5, r0
    tst r7, r7
    j z, rxend
    call rxword
    j t, rxfail
    mov r6, r0
rxend:
    ldi r1, 0
    wait pin p0, 0              ; controller stop bit
    j t, rxdone
    wait pin p0, 1
    j t, rxdone
    ldi r1, 2
    jmp rxdone
rxfail:
    ldi r1, 1
    jmp rxdone
norx:
    ldi r1, 0

rxdone:
    csrwi tmo, 0
    shli r7, 8
    or r1, r7
    push r1                     ; status
    csrr r0, rxcfg
    tst r0, r0
    j z, pdone
    push r2
    subi r0, 1
    j z, pdone
    push r3
    subi r0, 1
    j z, pdone
    push r4
    subi r0, 1
    j z, pdone
    push r5
    subi r0, 1
    j z, pdone
    push r6
pdone:
    call idle
    jmp main

; ---- config: A = 0x8000 | P ----
config:
    shli r0, 1
    shri r0, 1
    mov r1, r0
    shri r1, 10
    j z, cfhi
    ldi r0, 0xFF
    ldih r0, 0x03               ; at most 1023
cfhi:
    ldi r1, 160
    cmp r0, r1
    j nc, cfok
    mov r0, r1                  ; at least 160
cfok:
    csrw baud, r0
    shri r0, 2
    csrw baudf, r0
    jmp main

; ---- bus reset: line low for 1 ms ----
reset:
    pin p0, clr
    ldi r1, 200
rl:
    dly 248
    djnz r1, rl
    pin p0, hiz
    ldi r0, 0
    ldih r0, 0x40
    push r0
    call idle
    jmp main

; ---- 200 us of quiet line after every transaction ----
idle:
    ldi r1, 40
il:
    dly 249
    djnz r1, il
    ret

; ---- send the byte in r0[7:0], MSB first; r1 = deadline, kept exact ----
txbyte:
    ldi r4, 8
tb:
    csrr r5, baudf              ; L1 = low time of a 1
    tstb r0, 7
    j z, tb0
    mov r7, r5
    jmp tbgo
tb0:
    csrr r7, baud
    sub r7, r5                  ; low time of a 0 = P - L1
tbgo:
    csrr r6, baud
    sub r6, r7                  ; high time
    shli r0, 1
    wait time r1
    pin p0, clr
    add r1, r7
    wait time r1
    pin p0, hiz
    add r1, r6
    djnz r4, tb
    ret

; ---- receive min(16, r7) bits into r0, sampling 2 us after each falling edge ----
rxword:
    ldi r1, 16
    cmpi r7, 16
    j nc, rw
    mov r1, r7
rw:
    ldi r0, 0
rb:
    wait pin p0, 0
    j t, rbret
    dly 95
    pin p0, sample
    rlc r0, 1
    subi r7, 1
    wait pin p0, 1
    j t, rbret
    djnz r1, rb
rbret:
    ret
