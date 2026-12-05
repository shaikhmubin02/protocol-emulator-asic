; SSI absolute encoder reader (master): bit-banged clock, MSB first.
; CLK = pin 8 (uo[0], host must give it to this engine), DATA = pin 19 (ui[3]).
; Registers: r0 temp/command, r1 clocks left, r2 value low, r3 value high,
;            r4 half clock period in cycles, r5 deadline, r6 previous binary bit,
;            r7 = (bits << 8) | gray flag

start:
    ldi   r4, 25            ; default half period 25 cycles = 1 MHz clock
    ldi   r7, 0
    ldih  r7, 13            ; default 13 bits, binary
    pin   p8, set           ; clock idles high

main:
    pull  r0
    tstb  r0, 15
    j     nz, setbaud
    tstb  r0, 14
    j     nz, setn
    tstb  r0, 13
    j     nz, setgray
    jmp   doread

setbaud:
    shli  r0, 2
    shri  r0, 2
    mov   r4, r0
    cmpi  r4, 16
    j     nc, main
    ldi   r4, 16
    jmp   main

setn:
    shli  r0, 8             ; low byte of the command, moved to bits 15:8
    shli  r7, 8
    shri  r7, 8             ; clear old bit count
    or    r7, r0
    jmp   main

setgray:
    shli  r0, 15
    shri  r0, 15            ; bit 0 of the command
    shri  r7, 1
    shli  r7, 1
    or    r7, r0
    jmp   main

doread:
    ldi   r0, 0x60
    ldih  r0, 0xEA          ; 60000 cycles
    csrw  tmo, r0
    wait  pin p19, 1        ; data line must be high (not inside tm)
    csrwi tmo, 0
    j     t, fail
    mov   r1, r7
    shri  r1, 8             ; number of clocks
    ldi   r6, 0
    ldi   r2, 0
    ldi   r3, 0
    csrr  r5, 0             ; TIME_LO
    pin   p8, clr           ; first falling edge latches the position

loop:
    add   r5, r4
    wait  time r5
    pin   p8, set           ; rising edge: encoder outputs next bit
    add   r5, r4
    djnz  r1, more
    wait  time r5           ; last bit: sample at end of the high phase, clock stays high
    pin   p19, sample
    ldi   r0, 0
    rlc   r0, 1
    xor   r0, r6
    mov   r6, r0
    and   r6, r7
    shri  r0, 1
    rlc   r2, 1
    rlc   r3, 1
    jmp   finish

more:
    wait  time r5
    pin   p19, sample       ; C = data bit
    pin   p8, clr           ; falling edge
    ldi   r0, 0
    rlc   r0, 1             ; r0 = bit
    xor   r0, r6            ; gray -> binary (r6 is 0 in binary mode)
    mov   r6, r0
    and   r6, r7            ; keep as previous bit only in gray mode
    shri  r0, 1             ; C = bit
    rlc   r2, 1
    rlc   r3, 1
    jmp   loop

finish:
    ldi   r0, 0x00
    ldih  r0, 0x30          ; pause 12288 cycles = 246 us (> tm)
    add   r5, r0
    wait  time r5
    ldi   r0, 0
send:
    push  r0                ; status
    push  r3                ; value bits 31:16
    push  r2                ; value bits 15:0
    jmp   main

fail:
    ldi   r0, 1
    ldi   r2, 0
    ldi   r3, 0
    jmp   send
