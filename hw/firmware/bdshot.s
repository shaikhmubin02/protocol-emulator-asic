; Bidirectional DShot, flight controller side. Engine pin p0 (uio[0]) is the signal wire.
; See HOST.md. r7 = rate index (0 DShot150, 1 DShot300, 2 DShot600 (default), 3 DShot1200).

        ldi   r1, 0xE0          ; TXCFG: pin 31 (no pad), idle 1, 1 bit/word. Keeps the bit
        ldih  r1, 0x0B          ; engine off the signal pin; it is only used for its tick.
        csrw  txcfg, r1
        ldi   r1, 0x14          ; RXCFG: pin 0, 5 bits, MSB first, re-align on every edge,
        ldih  r1, 0x08          ; free running
        csrw  rxcfg, r1
        ldi   r7, 2
        csrwi tmo, 0
        pin   p0, set           ; idle high, driven

main:
        pull  r0
        tstb  r0, 15
        j     nz, config

        ; ---- build the frame: packet = throttle<<1 | tlm, checksum inverted ----
        ldi   r5, 0xFF
        ldih  r5, 0x0F
        and   r0, r5
        mov   r2, r0
        shri  r2, 11            ; r2 = telemetry request bit
        shli  r0, 5             ; drops bit 11
        shri  r0, 4             ; throttle << 1
        or    r0, r2            ; 12-bit packet
        mov   r1, r0
        shri  r1, 4
        xor   r1, r0
        mov   r2, r0
        shri  r2, 8
        xor   r1, r2
        ldi   r2, 15
        xor   r1, r2            ; complement for bidirectional
        and   r1, r2
        shli  r0, 4
        or    r0, r1            ; r0 = 16-bit frame, MSB first

        ; ---- send it: the baud tick is 1/8 of a DShot bit ----
        call  tx_rate
        ldi   r3, 16
        ben   1
txbit:
        wait  event tick        ; tick 0: line goes low
        pin   p0, clr
        wait  event tick        ; 1
        wait  event tick        ; 2
        tstb  r0, 15
        j     z, rise3
        wait  event tick        ; 3
        wait  event tick        ; 4
        wait  event tick        ; 5
        wait  event tick        ; 6: a 1 is low for 6/8
        pin   p0, set
        wait  event tick        ; 7
        jmp   nextbit
rise3:
        wait  event tick        ; 3: a 0 is low for 3/8
        pin   p0, set
        wait  event tick        ; 4
        wait  event tick        ; 5
        wait  event tick        ; 6
        wait  event tick        ; 7
nextbit:
        shli  r0, 1
        djnz  r3, txbit
        ldi   r3, 9             ; rest of the last bit plus one hold bit, line high
hold:
        wait  event tick
        djnz  r3, hold
        pin   p0, hiz           ; let go: the ESC answers
        ben   0

        ; ---- listen ----
        call  rx_rate           ; BAUD = reply bit time, r6 = half bit minus latency
        ldi   r1, 0x88
        ldih  r1, 0x13
        csrw  tmo, r1           ; 5000 cycles = 100 us window
        wait  pin p0, 1
        j     t, noreply
        wait  pin p0, 0         ; the start edge
        j     t, noreply
        csrr  r1, time_lo
        add   r1, r6
        wait  time r1           ; half a bit after the edge
        ben   1                 ; first sample 1.5 bits after the edge: middle of level 1
        rx    r1
        j     t, noreply
        rx    r2
        j     t, noreply
        rx    r3
        j     t, noreply
        rx    r4
        j     t, noreply
        ben   0

        ; ---- decode: 4 words of 5 levels -> 4 GCR groups -> nibbles ----
        ldi   r5, 0             ; previous level << 4 (level 0, the start bit, is 0)
        mov   r0, r1
        call  dnib
        cmpi  r0, 16
        j     z, badgcr
        mov   r1, r0
        mov   r0, r2
        call  dnib
        cmpi  r0, 16
        j     z, badgcr
        mov   r2, r0
        mov   r0, r3
        call  dnib
        cmpi  r0, 16
        j     z, badgcr
        mov   r3, r0
        mov   r0, r4
        call  dnib
        cmpi  r0, 16
        j     z, badgcr
        mov   r4, r0
        shli  r1, 12
        shli  r2, 8
        shli  r3, 4
        or    r1, r2
        or    r1, r3
        or    r1, r4            ; r1 = 16-bit value
        mov   r2, r1
        shri  r2, 8
        xor   r2, r1
        mov   r3, r2
        shri  r3, 4
        xor   r2, r3
        ldi   r3, 15
        and   r2, r3
        cmpi  r2, 15
        j     nz, badcsum
        ldi   r0, 0
        shri  r1, 4             ; 12-bit value
        jmp   out
badcsum:
        ldi   r0, 3             ; r1 keeps the raw 16 bits
        jmp   out
badgcr:
        ldi   r0, 2
        ldi   r1, 0
        jmp   out
noreply:
        ben   0
        ldi   r0, 1
        ldi   r1, 0
out:
        csrwi tmo, 0
        push  r0
        push  r1
        dly   255               ; the ESC may still hold the last level for half a bit
        dly   255
        pin   p0, set
        dly   255
        dly   255
        jmp   main

config:
        mov   r7, r0
        shli  r7, 14
        shri  r7, 14
        jmp   main

; r7 -> baud tick = DShot bit / 8
tx_rate:
        cmpi  r7, 0
        j     nz, tr1
        ldi   r1, 41
        ldi   r2, 171
        jmp   trset
tr1:    cmpi  r7, 1
        j     nz, tr2
        ldi   r1, 20
        ldi   r2, 213
        jmp   trset
tr2:    cmpi  r7, 2
        j     nz, tr3
        ldi   r1, 10
        ldi   r2, 107
        jmp   trset
tr3:    ldi   r1, 5
        ldi   r2, 53
trset:  csrw  baud, r1
        csrw  baudf, r2
        ret

; r7 -> reply bit time (4/5 of the DShot bit), r6 = half of it minus 5 cycles
rx_rate:
        cmpi  r7, 0
        j     nz, rr1
        ldi   r1, 10
        ldih  r1, 1
        ldi   r2, 171
        ldi   r6, 128
        jmp   rrset
rr1:    cmpi  r7, 1
        j     nz, rr2
        ldi   r1, 133
        ldi   r2, 85
        ldi   r6, 62
        jmp   rrset
rr2:    cmpi  r7, 2
        j     nz, rr3
        ldi   r1, 66
        ldi   r2, 171
        ldi   r6, 28
        jmp   rrset
rr3:    ldi   r1, 33
        ldi   r2, 85
        ldi   r6, 12
rrset:  csrw  baud, r1
        csrw  baudf, r2
        ret

; r0 = 5 sampled levels (first one in bit 4), r5 = previous level << 4.
; returns r0 = nibble, or 16 if the GCR group is invalid; updates r5.
dnib:
        mov   r6, r0
        shri  r0, 1             ; C = last level
        or    r0, r5
        ldi   r5, 0
        rlc   r5, 1
        shli  r5, 4
        xor   r0, r6            ; the 5 data bits: level xor previous level
        cmpi  r0, 16
        j     c, glow
        subi  r0, 16            ; codes 0x10..0x1f
        cmpi  r0, 9             ; 0x19 -> 0
        j     nz, h1
        ldi   r0, 0
        ret
h1:     cmpi  r0, 11            ; 0x1b -> 1
        j     nz, h2
        ldi   r0, 1
        ret
h2:     cmpi  r0, 13            ; 0x1d -> 4
        j     nz, h3
        ldi   r0, 4
        ret
h3:     cmpi  r0, 10            ; 0x1a -> 8
        j     nz, h4
        ldi   r0, 8
        ret
h4:     cmpi  r0, 14            ; 0x1e -> 12
        j     nz, h5
        ldi   r0, 12
        ret
h5:     cmpi  r0, 2             ; 0x12 0x13 0x15 0x16 0x17 -> low 3 bits value
        j     c, ginv
        cmpi  r0, 8
        j     nc, ginv
        cmpi  r0, 4
        j     z, ginv
        ret
glow:   cmpi  r0, 9             ; 0x09 0x0a 0x0b 0x0d 0x0e 0x0f -> same value
        j     c, ginv
        cmpi  r0, 12
        j     z, ginv
        ret
ginv:   ldi   r0, 16
        ret
