; SAE J1850 VPW, 10.4 kbit/s, node on the bus through a transceiver (50 MHz clock)
; TX = pin 8 (uo[0]), active high.  RX = pin 19 (ui[3]), active high.
; No bit engine, fabric or CRC unit is used: pulse widths are timed with WAIT time
; (transmit) and WAIT pin + TIME_LO (receive).  1 us = 50 cycles.
;
; Register use
;   receive : r0 acc, r1 bits left in byte, r2 byte count, r3 crc<<8, r4 time of last edge,
;             r5 width, r6 temp, r7 flags for the end word
;   transmit: r0 temp, r1 bits left in byte, r2 bytes done (+0x100 if CRC appended),
;             r3 crc<<8, r4 current byte (shifted left), r5 next pulse deadline, r6 temp,
;             r7 host byte count (+0x100 if CRC appended)
;   idle    : r7 = 1 when the bus is known to be idle

start:
    csrwi tmo, 0
    csrwi jpin, 19
    ldi r6, 83              ; CAPCFG: pin 19, both edges
    csrw capcfg, r6
    pin p8, clr
    jmp idle1

idle0:                      ; after a frame: bus not yet known to be idle
    ldi r7, 0
    jmp iloop
idle1:                      ; bus idle (passive for 300 us)
    csrwi tmo, 0
    ldi r7, 1
iloop:
    j jpin_hi, bus_up
    j mbx_data, i3
    jmp iloop
i3:                         ; a command is waiting
    tstb r7, 0
    j nz, txgo
    call tmoI               ; wait for 300 us of passive bus first
    wait pin p19, 1
    j nt, rxstart           ; the bus went active
    csrwi tmo, 0
    ldi r7, 1
    jmp txgo
bus_up:                     ; the bus went active
    tstb r7, 0
    j z, rxstart
    j mbx_data, txgo        ; idle bus and a command waiting: join this SOF
    jmp rxstart

; ------------------------------------------------------------------ transmit
txgo:
    pull r6                 ; command word 0x4cnn
    mov r5, r6
    shri r5, 12
    cmpi r5, 4
    j nz, iloop             ; not a command: dropped
    ldi r0, 0xFF
    ldih r0, 0x01
    mov r7, r6
    and r7, r0              ; r7 = 0x100*crc + n
    ldi r2, 0
    ldih r2, 0x01
    and r2, r7              ; r2 = the crc flag only
    cmp r2, r7
    j z, iloop              ; n = 0: dropped
    pull r4                 ; first byte
    ldi r3, 0
    ldih r3, 0xFF           ; crc start value 0xFF
    ldi r1, 8
    csrr r5, time_lo
    wait time r5            ; SOF: 200 us active
    pin p8, set
    ldi r6, 0x10
    ldih r6, 0x27           ; 10000
    add r5, r6
    wait time r5
    pin p8, tgl
    jmp classify

pulse:                      ; start of the next pulse, at r5
    wait time r5
    pin p8, tgl
    tstb r1, 0
    j z, p_end              ; the pulse before was passive
    tstb r4, 7
    j z, p_end              ; and a 0: it was long, dominant
    ldi r6, 0x60
    ldih r6, 0x09           ; 2400
    add r5, r6              ; 3200 + 2400 = 112 us after the active short 1 began
    wait time r5
    pin p19, sample
    j c, lost_b             ; bus still active: someone sent a 0
    sub r5, r6
p_end:
    shli r4, 1
    subi r1, 1
    j nz, classify
    xor r3, r4              ; byte done, r4 = byte << 8
    call crcb
    addi r2, 1
    cmp r2, r7
    j c, nb_pull
    j z, nb_last
    jmp tx_end
nb_pull:
    pull r4
    ldi r1, 8
    jmp classify
nb_last:                    ; all host bytes sent: send the CRC if asked for
    tstb r7, 8
    j z, tx_end
    mov r4, r3
    shri r4, 8
    ldi r6, 0xFF
    xor r4, r6
    ldi r1, 8
classify:                   ; a pulse has just started at r5: set r5 to its end
    mov r0, r4
    shri r0, 7
    xor r0, r1              ; bit 0 of r0: long = bit xor (r1 odd = active)
    ldi r6, 0x80
    ldih r6, 0x0C           ; 3200
    add r5, r6
    tstb r0, 0
    j z, pulse              ; short
    add r5, r6              ; long: 6400
    tstb r4, 7
    j z, pulse              ; active long 0: dominant
    ldi r6, 0x20
    ldih r6, 0x03           ; passive long 1: look at the bus 800 cycles before its end
    sub r5, r6
    wait time r5
    pin p19, sample
    j c, lost_a             ; the bus went active early: someone sent a 0
    add r5, r6
    jmp pulse

crcb:                       ; r3 (already xored with byte<<8) through 8 shifts of x^8+x^4+x^3+x^2+1
    ldi r6, 8
    ldi r0, 0
    ldih r0, 0x1D
cr1:
    shli r3, 1
    j nc, cr2
    xor r3, r0
cr2:
    djnz r6, cr1
    ret

tx_end:
    ldi r6, 1
    ldih r6, 0x40
    push r6                 ; 0x4001: frame sent
    jmp idle0

lostpush:                   ; word 0x4002 + bytes done * 0x100 + lost bit index * 0x10
    ldi r6, 8
    sub r6, r1
    shli r6, 4
    mov r5, r2
    shli r5, 8              ; (the CRC flag in bit 8 of r2 falls out)
    or r6, r5
    ldi r5, 2
    ldih r5, 0x40
    or r6, r5
    push r6
    ret

lost_a:                     ; in a passive long 1; the bus bit is 0 (passive short), an active pulse runs
    call lostpush
    mov r0, r4
    shri r0, 8
    shli r0, 1
    subi r1, 1
    jmp lost_c
lost_b:                     ; after an active short 1; the bus bit is 0 (active long), still running
    call lostpush
    mov r0, r4
    shri r0, 8
lost_c:
    csrr r4, cap            ; start of that active pulse
    jmp rx_act

; ------------------------------------------------------------------- receive
rxstart:
    csrr r4, time_lo
    ldi r0, 0
    ldi r1, 8
    ldi r2, 0
    ldi r3, 0
    ldih r3, 0xFF
    ldi r6, 0xAE
    ldih r6, 0x2E           ; 11950 = 239 us
    csrw tmo, r6
    wait pin p19, 0
    j t, rsync              ; active for 239 us or more
    call rdedge
    ldi r6, 0xD6
    ldih r6, 0x1F           ; 8150 = 163 us
    cmp r5, r6
    j c, rsync              ; not an SOF: ignored
rxl:                        ; in a passive pulse
    call tmoP
    wait pin p19, 1
    j t, rx_end             ; passive for 163 us: EOD
    call rdedge
    call wclass
    cmpi r6, 2
    j z, rx_err
    ldi r5, 1
    sub r5, r6
    mov r6, r5              ; passive long = 1
    call rx_bit
rx_act:                     ; in an active pulse
    call tmoP
    wait pin p19, 0
    j t, rx_err             ; active for 163 us or more inside a frame
    call rdedge
    call wclass
    cmpi r6, 2
    j z, rx_err
    call rx_bit             ; active short = 1
    jmp rxl

rdedge:                     ; r5 = cycles since the last edge, r4 = now
    csrr r6, time_lo
    mov r5, r6
    sub r5, r4
    mov r4, r6
    ret

wclass:                     ; r5 width -> r6: 1 short, 0 long, 2 too short
    ldi r6, 0xA4
    ldih r6, 0x06           ; 1700 = 34 us
    cmp r5, r6
    j c, wc_i
    ldi r6, 0xC0
    ldih r6, 0x12           ; 4800 = 96 us
    cmp r5, r6              ; C = 1: short
    ldi r6, 0
    rlc r6, 1
    ret
wc_i:
    ldi r6, 2
    ret

tmoP:
    ldi r6, 0xD6
    ldih r6, 0x1F           ; 8150 = 163 us
    csrw tmo, r6
    ret
tmoI:
    ldi r6, 0x98
    ldih r6, 0x3A           ; 15000 = 300 us
    csrw tmo, r6
    ret

rx_bit:                     ; r6 = the bit
    shli r0, 1
    add r0, r6
    subi r1, 1
    j nz, rb_ret
    csrwi tmo, 0
    mov r6, r0
    ldih r6, 1
    push r6                 ; 0x01bb
    shli r0, 8
    xor r3, r0
    call crcb
    addi r2, 1
    ldi r1, 8
    ldi r0, 0
rb_ret:
    ret

rx_end:
    ldi r7, 2               ; EOD inside a byte
    cmpi r1, 8
    j nz, re2
    ldi r7, 0
    ldi r6, 0
    ldih r6, 0xC4
    cmp r3, r6
    j nz, re2
    ldi r7, 1               ; CRC residue 0xC4
re2:
    call rpush
    jmp idle0
rx_err:
    ldi r7, 2
    call rpush
rsync:                      ; wait for 300 us of passive bus
    csrwi tmo, 0
    wait pin p19, 0
    call tmoI
    wait pin p19, 1
    j t, idle1
    jmp rsync
rpush:                      ; 0x8000 + bytes * 0x100 + flags
    mov r6, r2
    shli r6, 8
    or r6, r7
    ldi r5, 0
    ldih r5, 0x80
    or r6, r5
    csrwi tmo, 0
    push r6
    ret
