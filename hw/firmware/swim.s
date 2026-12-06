; STM8 SWIM host (programmer side), 50 MHz.
; SWIM = pin 0 (uio[0], open drain: CLR to pull low, HIZ to release)
; NRST = pin 1 (uio[1], CLR = reset asserted, SET = released)
; The bit engine, fabric and CRC are not used. All timing is counted instructions.
;
; registers: r0,r1 frame workspace   r2 speed constant (99 low speed, 39 high speed)
;            r3 N   r4 byte / counter   r5 host words to come   r6 retries   r7 temp / status
;
; commands (inbox word, top nibble = command), see HOST.md
;  0x1000 enter, 0x1100 release reset, 0x2000/0x2001 speed, 0x3000 comm reset,
;  0x4000 SRST, 0x5000+N ROTF, 0x6000+N WOTF

start:
    pin p0, hiz
    pin p1, set
    ldi r2, 99
main:
    csrwi tmo, 0
    pull r7
    mov r6, r7
    shri r6, 12
    subi r6, 1
    j z, c_entry
    subi r6, 1
    j z, c_speed
    subi r6, 1
    j z, c_creset
    subi r6, 1
    j z, c_srst
    subi r6, 1
    j z, c_rotf
    subi r6, 1
    j z, c_wotf
    ldi r7, 1
errw:
    ldih r7, 0x80
reply:
    csrwi tmo, 0
    push r7
    jmp main

; ---------------------------------------------------------------- simple commands
c_speed:
    ldi r2, 99
    tstb r7, 0
    j z, c_sp1
    ldi r2, 39
c_sp1:
    ldi r7, 0
    jmp reply

c_srst:
    ldi r4, 0
    ldih r4, 0x80
    call sendf
    jmp reply

c_release:
    pin p1, set
    ldi r4, 210
    call dlyu
    ldi r7, 0
    jmp reply

c_creset:
    pin p0, clr
    ldi r4, 2
    call dlyu
    dly 135
    pin p0, hiz
    ldi r2, 99
    call get_sync
    jmp reply

c_entry:
    tstb r7, 8
    j nz, c_release
    pin p1, clr
    ldi r4, 10
    call dlyu
    pin p0, clr
    ldi r4, 3
    call dlyu
    dly 45
    pin p0, hiz
    ldi r3, 4
    ldi r5, 100
    call train
    ldi r3, 4
    ldi r5, 50
    call train
    pin p0, hiz
    call get_sync
    jmp reply

; r3 pulses, r5 units (250 cycles) per half period: high half, then low half
train:
    pin p0, hiz
    mov r4, r5
    call dlyu
    pin p0, clr
    mov r4, r5
    call dlyu
    djnz r3, train
    ret

dlyu:
    dly 248
    djnz r4, dlyu
    ret

tmo_long:
    ldi r7, 255
    ldih r7, 255
    csrw tmo, r7
    ret

; wait for the sync frame (up to 8 x 1.3 ms). out: r7 = 0 or 0x8001
get_sync:
    call tmo_long
    wait pin p0, 1
    ldi r3, 8
gs1:
    wait pin p0, 0
    j nt, gs2
    djnz r3, gs1
gs_fail:
    ldi r7, 1
    ldih r7, 0x80
    ret
gs2:
    wait pin p0, 1
    j t, gs_fail
    ldi r7, 0
    ret

; ---------------------------------------------------------------- ROTF / WOTF
c_wotf:
    ldi r6, 255
    and r7, r6
    mov r3, r7
    mov r5, r7
    addi r5, 3
    ldi r4, 2
    call send_cmd
    jmp reply

c_rotf:
    ldi r6, 255
    and r7, r6
    mov r3, r7
    ldi r5, 3
    ldi r4, 1
    call send_cmd
    tst r7, r7
    j nz, reply
    ldi r4, 0x88
    ldih r4, 0x13
    call tmo_long
rb_loop:
    ldi r0, 10
    call rxgo
    j t, rb_tmo
    mov r0, r1
    shli r0, 7
    call parity
    tstb r0, 0
    j nz, rb_nackp
    mov r7, r1
    shli r7, 6
    shri r7, 7
    csrwi tmo, 1
    push r7
    csrwi tmo, 0
    j t, rb_nackf
    ldi r1, 0
    ldih r1, 0x80
    ldi r4, 0x88
    ldih r4, 0x13
    call tmo_long
    call send_ack
    djnz r3, rb_loop
    ldi r7, 0
    jmp reply
rb_nackp:
    subi r4, 63
    j c, rb_e5
    jmp rb_nk
rb_nackf:
    subi r4, 1
    j z, rb_e6
rb_nk:
    ldi r1, 0
    call tmo_long
    call send_ack
    jmp rb_loop
rb_e5:
    ldi r7, 5
    jmp errw
rb_e6:
    ldi r7, 6
    jmp errw
rb_tmo:
    ldi r7, 2
    jmp errw

; r4 = command frame code, r3 = N, r5 = host words still to come.
; sends the command, N, then r5 bytes pulled from the inbox. out r7 = 0 or error word.
send_cmd:
    ldih r4, 0x80
    call sendf
    tst r7, r7
    j nz, sc_fail
    mov r4, r3
    call sendf
    tst r7, r7
    j nz, sc_fail
sc_loop:
    csrwi tmo, 0
    pull r4
    ldi r7, 255
    and r4, r7
    subi r5, 1
    call sendf
    tst r7, r7
    j nz, sc_fail
    tst r5, r5
    j nz, sc_loop
    ret
sc_fail:
    csrwi tmo, 0
sc_d:
    tst r5, r5
    j z, sc_dd
    pull r4
    subi r5, 1
    jmp sc_d
sc_dd:
    ret

; ---------------------------------------------------------------- frames
; send one frame: r4 = byte, or 0x8000 + command code (3 bits).
; out r7 = 0 ok, 0x8003 NACKed 255 times, 0x8002 no answer
sendf:
    call tmo_long
    ldi r6, 255
sf_try:
    mov r1, r4
    ldi r7, 255
    and r1, r7
    mov r0, r1
    call parity
    ldi r7, 1
    and r0, r7
    shli r1, 1
    or r1, r0
    tstb r4, 15
    j z, sf_data
    shli r1, 11
    ldi r0, 5
    jmp sf_go
sf_data:
    shli r1, 6
    ldi r0, 10
sf_go:
    call txword
    wait pin p0, 1
    ldi r0, 1
    call rxgo
    j t, sf_tmo
    tstb r1, 0
    j z, sf_nack
    ldi r7, 0
    ret
sf_nack:
    djnz r6, sf_try
    ldi r7, 3
    ldih r7, 0x80
    ret
sf_tmo:
    ldi r7, 2
    ldih r7, 0x80
    ret

; r0 = xor of all 16 bits in bit 0 (other bits garbage); clobbers r7
parity:
    mov r7, r0
    shri r7, 8
    xor r0, r7
    mov r7, r0
    shri r7, 4
    xor r0, r7
    mov r7, r0
    shri r7, 2
    xor r0, r7
    mov r7, r0
    shri r7, 1
    xor r0, r7
    ret

; one ack bit from the host. r1 = 0x8000 ack, 0 nack
send_ack:
    ldi r0, 1

; send r0 bits of r1, left aligned, header first. Returns right after the line is released
; after the last bit. Bit 1: low 10 cycles, high r2+1. Bit 0: low r2+1, high 10.
; r2 = 99: 110 cycle bit (22 clocks of 100 ns). r2 = 39: 50 cycle bit.
txword:
    shli r1, 1
    j c, tx_o
    mov r7, r2
    pin p0, clr
tx_z:
    djnz r7, tx_z
    pin p0, hiz
    djnz r0, tx_zc
    ret
tx_zc:
    dly 3
    jmp txword
tx_o:
    pin p0, clr
    dly 8
    pin p0, hiz
    djnz r0, tx_oc
    ret
tx_oc:
    mov r7, r2
    subi r7, 6
tx_o1:
    djnz r7, tx_o1
    jmp txword

; receive r0 bits into r1 (first bit ends up highest). TMO must be set by the caller.
; Each bit: wait for the line low, look at the line (r2/2 + 4) cycles after the pad fell:
; high = 1, low = 0. Then wait for the line high. Out: T = 1 on a timeout.
rxgo:
    wait pin p0, 0
    j t, rx_fail
    mov r7, r2
    shri r7, 1
rx_d:
    djnz r7, rx_d
    pin p0, sample
    rlc r1, 1
    wait pin p0, 1
    djnz r0, rxgo
rx_fail:
    ret
