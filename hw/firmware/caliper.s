; Digital caliper clock-and-data output (the chip is the caliper).
; CLK = pin 8 (uo[0]), DATA = pin 9 (uo[1]); the host gives both to this engine.
; Format A (default): two 24-bit words per burst, clock idles low, 13.02 us/bit.
; Format B: one 24-bit stream, clock idles high, 300 us/bit, longer gap after each nibble.
; Stored state: r6/r7 = word 1 (low 16 / high 8), CSR baud/baudf = word 2 (low 16 / high 8),
; CSR group0 = flags (bit0 = format B, bit1 = invert word 2), CSR group1 = idle in 2 ms units.

start:
    ldi   r6, 0
    ldi   r7, 0
    ldi   r0, 0
    csrw  baud, r0
    csrw  baudf, r0
    csrw  group0, r0
    ldi   r0, 150
    csrw  group1, r0
    pin   p8, clr
    pin   p9, clr

main:
    csrr  r4, group1
    csrr  r5, time_lo
idle_unit:
    tst   r4, r4
    j     z, idle_done
    ldi   r3, 4
idle_chunk:
    ldi   r0, 0xA8
    ldih  r0, 0x61          ; 25000 cycles = 0.5 ms
    add   r5, r0
    wait  time r5
    j     mbx_data, h_poll
idle_back:
    djnz  r3, idle_chunk
    subi  r4, 1
    jmp   idle_unit
idle_done:
    csrr  r0, group0
    tstb  r0, 0
    j     z, do_a
    call  send_b
    jmp   main
do_a:
    call  send_a
    jmp   main

; ---- host words arrive in pairs a, b; command = b[15:12], value high = b[7:0] ----
h_poll:
    pull  r0
    pull  r1
    mov   r2, r1
    shri  r2, 12
    shli  r1, 8
    shri  r1, 8
    cmpi  r2, 0
    j     z, c_w1
    cmpi  r2, 1
    j     z, c_w2
    cmpi  r2, 2
    j     z, c_cfg
    jmp   idle_back
c_w1:
    mov   r6, r0
    mov   r7, r1
    jmp   idle_back
c_w2:
    csrw  baud, r0
    csrw  baudf, r1
    jmp   idle_back
c_cfg:
    csrw  group0, r0
    tst   r1, r1
    j     nz, c_per
    ldi   r1, 150
    tstb  r0, 0
    j     z, c_per
    ldi   r1, 55
c_per:
    csrw  group1, r1
    tstb  r0, 0
    j     z, c_idle_a
    pin   p8, set
    jmp   idle_back
c_idle_a:
    pin   p8, clr
    jmp   idle_back

; ---- Format A burst ----
send_a:
    csrr  r5, time_lo
    ldi   r0, 60
    add   r5, r0
    wait  time r5
    pin   p8, set           ; start: clock rises, stays high 55 us
    mov   r1, r6
    mov   r2, r7
    ldi   r4, 0xBE
    ldih  r4, 0x0A          ; 2750 cycles = 55 us
    call  send_word
    ldi   r0, 0x46
    ldih  r0, 0x01
    add   r5, r0
    wait  time r5
    pin   p8, set           ; clock rises between the words
    csrr  r1, baud
    csrr  r2, baudf
    csrr  r0, group0
    tstb  r0, 1
    j     z, a_noinv
    ldi   r0, 0xFF
    ldih  r0, 0xFF
    xor   r1, r0
    ldi   r0, 0xFF
    xor   r2, r0
a_noinv:
    ldi   r4, 0x7C
    ldih  r4, 0x15          ; 5500 cycles = 110 us
    call  send_word
    ldi   r0, 0x46
    ldih  r0, 0x01
    add   r5, r0
    wait  time r5
    pin   p9, clr           ; end: clock stays low, data low
    ret

; clock is high, r5 = time of its rise, r1/r2 = word (low 16, high 8), r4 = high time before
; first fall. Returns with the clock low, r5 = time of the last (24th) falling edge.
send_word:
    shri  r2, 1
    rrc   r1, 1
    dly   40
    pin   p9, c
    add   r5, r4
    ldi   r3, 23
sw_loop:
    wait  time r5
    pin   p8, clr           ; falling edge: data is read here
    ldi   r0, 0x46
    ldih  r0, 0x01          ; 326 cycles low
    add   r5, r0
    wait  time r5
    pin   p8, set
    ldi   r0, 0x45
    ldih  r0, 0x01          ; 325 cycles high
    add   r5, r0
    shri  r2, 1
    rrc   r1, 1
    dly   30
    pin   p9, c             ; next bit, changed while the clock is high
    djnz  r3, sw_loop
    wait  time r5
    pin   p8, clr
    ret

; ---- Format B burst: clock idles high, data changes mid high phase ----
send_b:
    mov   r1, r6
    mov   r2, r7
    shri  r2, 1
    rrc   r1, 1
    pin   p9, c
    csrr  r5, time_lo
    ldi   r0, 0xA6
    ldih  r0, 0x0E          ; 3750 cycles = 75 us
    add   r5, r0
    ldi   r3, 23
    ldi   r4, 4
b_loop:
    wait  time r5
    pin   p8, clr           ; fall
    ldi   r0, 0x4C
    ldih  r0, 0x1D          ; 7500 cycles = 150 us low
    add   r5, r0
    wait  time r5
    pin   p8, set           ; rise
    ldi   r0, 0xA6
    ldih  r0, 0x0E
    add   r5, r0
    wait  time r5
    shri  r2, 1
    rrc   r1, 1
    pin   p9, c             ; next bit at rise + 75 us
    add   r5, r0            ; next fall at rise + 150 us
    djnz  r4, b_nogap
    ldi   r0, 0xA8
    ldih  r0, 0x61          ; plus 500 us after every 4th bit
    add   r5, r0
    ldi   r4, 4
b_nogap:
    djnz  r3, b_loop
    wait  time r5
    pin   p8, clr
    ldi   r0, 0x4C
    ldih  r0, 0x1D
    add   r5, r0
    wait  time r5
    pin   p8, set           ; clock back to idle high
    ret
