; KNX TP1 node, 9600 bit/s, behind a bus transceiver with digital TX/RX pins.
; TX pin: pin 8 (uo[0]), high = active pulse.  RX pin: pin 19 (ui[3]), high = active pulse.
; All bit timing is done by deadlines on TIME_LO (50 MHz: bit 5208 cycles, pulse 1750 cycles).
; Registers: r0 data, r1 temp/counter, r2 deadline, r3 checksum xor, r4 index/remaining,
;            r5 (rx: ones count, tx: 875), r6 (rx: 5208, tx: 3458), r7 (rx: flags, tx: temp)
; CSRs used as scratch: group0/1 own address hi/lo, baud/baudf pending tx control byte / length
; (the bit engine is never turned on)

start:
    pin p8, clr
    csrwi tmo, 0
    csrwi jpin, 19
main:
    j mbx_data, cmd
    j jpin_lo, main
    call rxframe
    jmp main

cmd:
    pull r0
    mov r1, r0
    shri r1, 8
    cmpi r1, 16
    j z, c_ad
    cmpi r1, 48
    j z, c_tx
    jmp main
c_ad:
    pull r0
    csrw group0, r0
    pull r0
    csrw group1, r0
    jmp main
c_tx:
    shli r0, 8
    shri r0, 8
    csrw baudf, r0
    pull r0
    csrw baud, r0

; wait for the bus to be quiet (50 bits, 53 for normal/low priority)
gate:
    csrr r0, baud
    csrr r4, baudf
    ldi r2, 0x58
    ldih r2, 0x14
    csrw tmo, r2
    ldi r1, 53
g1:
    wait pin p19, 1
    j nt, busy
    djnz r1, g1
    csrwi tmo, 0
    cmpi r4, 0
    j z, main
    call txsetup
    ldi r3, 0xFF
    csrr r2, time_lo
    addi r2, 8
txloop:
    call txchar
    j c, lost
    subi r4, 1
    j z, txsum
    pull r0
    jmp txloop
txsum:
    mov r0, r3
    call txchar
    j c, lost
    call setbit
    ldi r1, 12
    call wb
    ldi r1, 0x60
    ldih r1, 0x51
    csrw tmo, r1
    wait pin p19, 1
    csrwi tmo, 0
    j t, rep3
    ldi r7, 0
    call rxchar
    j c, rep3
    tstb r7, 0
    j nz, rep3
    ldih r0, 0x30
    jmp pushrep
rep3:
    ldi r0, 0
    ldih r0, 0x31
    jmp pushrep
lost:
    cmpi r4, 0
    j z, lq
    subi r4, 1
    j z, lq
dr:
    pull r0
    djnz r4, dr
lq:
    ldi r0, 0
    ldih r0, 0x32
    push r0
    csrwi baudf, 0
    jmp gate
pushrep:
    push r0
    jmp main

busy:
    csrwi tmo, 0
    cmpi r1, 39
    j c, genuine
    jmp gate
genuine:
    call rxframe
    jmp gate

; ---------------------------------------------------------------- receive a frame
rxframe:
    ldi r3, 0xFF
    ldi r4, 0
    ldi r7, 0
    call setbit
rxnext:
    call rxchar
    j c, rxdone
    xor r3, r0
    push r0
    cmpi r4, 3
    j z, i3
    cmpi r4, 4
    j z, i4
    cmpi r4, 5
    j z, i5
cont:
    addi r4, 1
    ldi r1, 0xB8
    ldih r1, 0x65
    csrw tmo, r1
    wait pin p19, 1
    csrwi tmo, 0
    j nt, rxnext
rxdone:
    cmpi r4, 0
    j z, rxret
    cmpi r3, 0
    j z, ckok
    ldi r1, 1
    or r7, r1
ckok:
    ldi r1, 15
    call wb
    ldi r1, 0xED
    ldih r1, 0x10
    add r2, r1
    cmpi r4, 8
    j c, noack
    tstb r7, 1
    j nz, addr
    tstb r7, 2
    j nz, noack
addr:
    ldi r0, 0xCC
    ldi r1, 0x10
    tstb r7, 0
    j z, sa
    ldi r0, 0x0C
    ldi r1, 0x20
sa:
    or r7, r1
    mov r4, r7
    call txsetup
    call txchar
    mov r7, r4
    jmp endpush
noack:
    ldi r1, 11
    call wb
endpush:
    ldi r1, 0
    ldih r1, 2
    or r1, r7
    push r1
rxret:
    ret

i3:
    csrr r1, group0
    jmp cmpa
i4:
    csrr r1, group1
cmpa:
    xor r1, r0
    j z, cont
    ldi r1, 4
    or r7, r1
    jmp cont
i5:
    tstb r0, 7
    j z, cont
    ldi r1, 2
    or r7, r1
    jmp cont

; ---------------------------------------------------------------- one received character
; in: pin 19 just went high, r6 = 5208, r7 = flags. out: r0 = byte, C = 1 if false start
rxchar:
    csrr r2, time_lo
    ldi r1, 0x6B
    ldih r1, 3
    add r2, r1
    wait time r2
    pin p19, sample
    j nc, rfs
    ldi r0, 0
    ldi r5, 0
    ldi r1, 9
rb:
    add r2, r6
    wait time r2
    pin p19, sample
    rrc r0, 1
    tstb r0, 15
    j z, rn
    addi r5, 1
rn:
    djnz r1, rb
    add r2, r6
    wait time r2
    pin p19, sample
    j c, rfe
rs:
    shri r0, 7
    ldi r1, 0xFF
    xor r0, r1
    and r0, r1
    tstb r5, 0
    j nz, rok
    ldi r1, 1
    or r7, r1
rok:
    cmpi r1, 0
    ret
rfe:
    ldi r1, 1
    or r7, r1
    jmp rs
rfs:
    ldi r1, 0
    cmpi r1, 1
    ret

; ---------------------------------------------------------------- transmit
; r0 = byte, r2 = start of start bit, r5 = 875, r6 = 3458.
; Sends start, 8 data bits, even parity, stop and the 2 bit gap (13 bit times).
; out: C = 1 if arbitration lost
txchar:
    ldi r1, 0xFF
    and r0, r1
    xor r3, r0
    mov r1, r0
    call par8
    j z, pe
    ldi r1, 0
    ldih r1, 0x1E
    jmp pj
pe:
    ldi r1, 0
    ldih r1, 0x1C
pj:
    shli r0, 1
    or r0, r1
    ldi r1, 13
tb:
    shri r0, 1
    call txbit
    j c, tret
    djnz r1, tb
tret:
    ret

txbit:
    wait time r2
    j c, tx1
    pin p8, set
    add r2, r5
    add r2, r5
    wait time r2
    pin p8, clr
    add r2, r6
    cmpi r2, 0
    ret
tx1:
    add r2, r5
    wait time r2
    pin p19, sample
    j c, txl
    add r2, r5
    add r2, r6
    cmpi r2, 0
txl:
    ret

par8:
    mov r7, r1
    shri r7, 4
    xor r1, r7
    mov r7, r1
    shri r7, 2
    xor r1, r7
    mov r7, r1
    shri r7, 1
    xor r1, r7
    tstb r1, 0
    ret

txsetup:
    ldi r5, 0x6B
    ldih r5, 3
    ldi r6, 0x82
    ldih r6, 0x0D
    ret

setbit:
    ldi r6, 0x58
    ldih r6, 0x14
    ret

wb:
    add r2, r6
    wait time r2
    djnz r1, wb
    ret
