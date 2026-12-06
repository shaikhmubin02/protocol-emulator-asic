; MIPI RFFE bus controller (master), bit-banged. SCLK = pin 8 (uo[0]), SDATA = pin 0 (uio[0]).
; SCLK period 10 cycles (5 MHz at 50 MHz clock), 50 % duty. See HOST.md.
;
; registers: r0 frame/work, r1 work, r2 parity/base, r3 address/data/rx shifter,
;            r4 byte count, r5 bit counter, r6 header word, r7 = 1

start:
  ldi r7, 1
  pin p8, clr              ; SCLK low
  pin p0, clr              ; SDATA driven low (bus idle)

main:
  pull r6
  mov r1, r6
  shri r1, 12              ; command type
  cmpi r1, 8
  j nc, bad
  cmpi r1, 4
  j nc, t_ext
  cmpi r1, 0
  j z, t_reg0
  cmpi r1, 1
  j z, t_regw
  cmpi r1, 2
  j z, t_regr

bad:
  ldi r0, 0
  ldih r0, 0xC0
  push r0
  jmp main

done:
  ldi r0, 0
  ldih r0, 0x80
  push r0
  jmp main

; ---- Register 0 write: header [7] ignored, [6:0] data
t_reg0:
  mov r1, r6
  shli r1, 9
  shri r1, 9
  ldi r2, 0x80
  or r1, r2
  call mksa
  or r0, r1
  call ssc
  call sendcmd
  call parkw
  jmp done

; ---- Register write: header [4:0] address, next word = data
t_regw:
  pull r3
  ldi r2, 0x40
  call rgcmd
  call ssc
  call sendcmd
  mov r0, r3
  call senddat
  call parkw
  jmp done

; ---- Register read: header [4:0] address
t_regr:
  ldi r2, 0x60
  call rgcmd
  call ssc
  call sendcmd
  call parkr1
  call rdbyte
  push r0
  call parkr2
  jmp done

; ---- Extended (4,5) and extended long (6,7); even = write, odd = read
t_ext:
  ldi r2, 0x00
  cmpi r1, 4
  j z, ex_b
  ldi r2, 0x20
  cmpi r1, 5
  j z, ex_b
  ldi r2, 0x30
  cmpi r1, 6
  j z, ex_b
  ldi r2, 0x38
ex_b:
  pull r4                  ; byte count - 1
  mov r3, r6
  shli r3, 8
  shri r3, 8               ; short address = header low byte
  tstb r1, 1
  j z, ex_sh
  pull r3                  ; long: 16-bit address
  shli r4, 13
  shri r4, 13
  jmp ex_go
ex_sh:
  shli r4, 12
  shri r4, 12
ex_go:
  call mksa
  or r0, r2
  or r0, r4
  mov r6, r1               ; keep the type
  call ssc
  call sendcmd
  tstb r6, 1
  j z, ex_a8
  mov r0, r3
  shri r0, 8
  call senddat             ; high address byte
ex_a8:
  mov r0, r3
  call senddat             ; low address byte
  addi r4, 1
  tstb r6, 0
  j nz, ex_read
ex_wl:
  pull r0
  call senddat
  djnz r4, ex_wl
  call parkw
  jmp done
ex_read:
  call parkr1
ex_rl:
  call rdbyte
  push r0
  djnz r4, ex_rl
  call parkr2
  jmp done

; ---- helpers
mksa:                      ; r0 = SA << 8 from header
  mov r0, r6
  shri r0, 8
  shli r0, 12
  shri r0, 4
  ret

rgcmd:                     ; r0 = SA<<8 | r2 | header[4:0]
  mov r1, r6
  shli r1, 11
  shri r1, 11
  or r1, r2
  call mksa
  or r0, r1
  ret

par:                       ; r2 = odd-parity bit for r0 (16 bits); uses r1, r5
  ldi r2, 1
  mov r1, r0
  ldi r5, 16
pl:
  shri r1, 1
  j nc, pn
  xor r2, r7
pn:
  djnz r5, pl
  ret

senddat:                   ; send r0[7:0] and parity (9 bits)
  shli r0, 8
  shri r0, 8
  call par
  shli r0, 1
  or r0, r2
  shli r0, 7
  ldi r5, 9
  jmp sendbits

sendcmd:                   ; send r0[11:0] and parity (13 bits)
  call par
  shli r0, 1
  or r0, r2
  shli r0, 3
  ldi r5, 13
  jmp sendbits

sendbits:                  ; r0 left aligned, r5 bits, 10 cycles per bit
sb:
  shli r0, 1
  pin p8, set
  pin p0, c, 3
  pin p8, clr, 2
  djnz r5, sb
  ret

ssc:
  pin p0, set, 7
  dly 1
  pin p0, clr, 7
  dly 1
  ret

parkw:                     ; bus park after a write: master drives low
  pin p8, set
  pin p0, clr, 3
  pin p8, clr, 4
  ret

parkr1:                    ; turnaround to the slave: master releases SDATA
  pin p8, set
  pin p0, clr, 2
  pin p0, hiz
  pin p8, clr
  dly 3
  ret

parkr2:                    ; end of read: slave parks, master takes SDATA low
  pin p8, set
  dly 3
  pin p8, clr
  pin p0, clr, 3
  ret

rdbyte:                    ; read 9 bits; r0 = byte, bit 8 set if parity wrong
  ldi r5, 9
  ldi r3, 0
rb:
  pin p8, set
  dly 3
  pin p8, clr
  pin p0, sample
  rlc r3, 1
  nop
  djnz r5, rb
  mov r0, r3
  shri r0, 1
  call par
  mov r1, r3
  shli r1, 15
  shri r1, 15
  cmp r1, r2
  j z, rbok
  ldi r1, 1
  shli r1, 8
  or r0, r1
rbok:
  ret
