; Bring-up: every pin, driven and read by the host through one engine.
; Each word from the host: [7:0] goes to uio[7:0] and [14:8] to uo[6:0]; only the pins the host
; has given this engine change. Then the engine answers with two words: the ui pins [7:0] and the
; uio pads [7:0], as it reads them.

      ldi  r1, 0xE0
      csrw group0, r1      ; group 0: p0 to p7, uio[0..7]
      ldi  r1, 0xC8
      csrw group1, r1      ; group 1: p8 to p14, uo[0..6]
      ldi  r1, 0xF0
      csrw group2, r1      ; group 2: p16 to p23, ui[0..7]
loop: pull r0
      outg 0, r0
      mov  r2, r0
      shri r2, 8
      outg 1, r2
      dly  4               ; an input is seen 2 cycles after its pad changes
      inp  r3, 2
      push r3
      inp  r4, 0
      push r4
      jmp  loop
