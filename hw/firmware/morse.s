; morse.s: a Morse code keyer with a sidetone, after Recommendation ITU-R M.1677-1 (International
; Morse code). Written after the RTL freeze: firmware only.
;
; ITU-R M.1677-1, Annex 1, Part I, section 2: a dash is three dots; the space between the signals
; of one letter is one dot, between two letters three dots, between two words seven. The
; character table below is its section 1.1 for every character that has an ASCII code: the 26
; letters, the 10 figures and 13 punctuation marks. The Recommendation sets no speed; the host
; does, in two numbers.
;
; Pins: p8 (uo[0]) the key, high while the transmitter is keyed; p9 (uo[1]) the sidetone, a square
; wave while the key is down and low otherwise. Both change together, in one OUTG right after a
; WAIT time, so every edge is on a tick and marks and spaces are whole numbers of dots, exactly.
; The next character is looked up while the key is up between two letters: ticks that pass
; meanwhile come out late, but they only write 0 to pins that are already 0.
;
; Host: the tick, half the sidetone's period, in cycles (32 to 32767; 31250 is 800 Hz at 50 MHz);
; the ticks in a dot (96 with that tick is 60 ms, 20 words a minute); then text, one ASCII
; character a word. Lower case is sent as upper case, a space makes the space between two words,
; and a character with no signal is skipped. Looking up a character takes up to about 160 cycles,
; and each character with no signal skipped before it adds as much again; that has to fit into the
; 2 dots of silence after a letter, so a dot of 400 cycles or more leaves room for a few skipped
; ones. While the inbox is empty the key stays up a dot at a time, so the host keeps it fed within
; a message.
;
; r7 the next tick   r6 the tick   r5 ticks in a dot   r4 the pins (bit 0 key, bit 1 tone)
; r3 2 while the key is down (flips the tone each tick), else 0   r2 dots   r1 the signal: its
; elements from bit 0 up, 1 a dash, then a 1 above the last; 0 a space, 1 nothing to send
; r0 the character, a count

      ldi  r0, 0x28        ; group 0: p8 and p9
      csrw group0, r0
      pull r6
      pull r5
      csrr r7, time_lo
      ldi  r2, 1           ; start with a dot of silence

; the key is up: look up the next character, then let the r2 dots of space go by
gap:  call fetch
      call space
      cmpi r1, 1
      j    z, idle
      tst  r1, r1
      j    nz, send
      ldi  r2, 4           ; a space: 3 dots after the last letter, 4 more make 7
      jmp  gap
idle: ldi  r2, 1           ; nothing to send yet: another dot of silence
      jmp  gap

; send the signal in r1: each element and the one dot of space after it
send: shri r1, 1           ; the next element into C; 0 left means the marker went
      j    z, done
      ldi  r2, 1           ; a dot
      j    nc, el
      ldi  r2, 3           ; a dash
el:   call mark
      ldi  r2, 1           ; the space inside a letter
      call space
      jmp  send
done: ldi  r2, 2           ; 1 dot of space already, 2 more make the 3 between letters
      jmp  gap

; mark: the key down for r2 dots; space: up for r2 dots. One tick: wait for it, drive both pins,
; set the next tick and the next tone level.
mark: ldi  r4, 3
      ldi  r3, 2
      jmp  run
space: ldi r4, 0
      ldi  r3, 0
run:  mov  r0, r5
tick: wait time r7
      outg 0, r4
      add  r7, r6
      xor  r4, r3
      djnz r0, tick
      djnz r2, run
      ret

; fetch: the next character's signal into r1 (0 for a space, 1 if the inbox is empty)
fetch: ldi r1, 1
      j    mbx_data, f1
      ret
f1:   pull r0
      subi r0, 32          ; ' ' is 0, '!' 1, ... 'Z' 58: small enough for CMPI
      tstb r0, 6
      j    z, upper
      subi r0, 32          ; lower case
upper: ldi r1, 0           ; a space
      cmpi r0, 0
      j    z, fret
      ldi  r1, 6   ; A .-
      cmpi r0, 33
      j    z, fret
      ldi  r1, 17  ; B -...
      cmpi r0, 34
      j    z, fret
      ldi  r1, 21  ; C -.-.
      cmpi r0, 35
      j    z, fret
      ldi  r1, 9   ; D -..
      cmpi r0, 36
      j    z, fret
      ldi  r1, 2   ; E .
      cmpi r0, 37
      j    z, fret
      ldi  r1, 20  ; F ..-.
      cmpi r0, 38
      j    z, fret
      ldi  r1, 11  ; G --.
      cmpi r0, 39
      j    z, fret
      ldi  r1, 16  ; H ....
      cmpi r0, 40
      j    z, fret
      ldi  r1, 4   ; I ..
      cmpi r0, 41
      j    z, fret
      ldi  r1, 30  ; J .---
      cmpi r0, 42
      j    z, fret
      ldi  r1, 13  ; K -.-
      cmpi r0, 43
      j    z, fret
      ldi  r1, 18  ; L .-..
      cmpi r0, 44
      j    z, fret
      ldi  r1, 7   ; M --
      cmpi r0, 45
      j    z, fret
      ldi  r1, 5   ; N -.
      cmpi r0, 46
      j    z, fret
      ldi  r1, 15  ; O ---
      cmpi r0, 47
      j    z, fret
      ldi  r1, 22  ; P .--.
      cmpi r0, 48
      j    z, fret
      ldi  r1, 27  ; Q --.-
      cmpi r0, 49
      j    z, fret
      ldi  r1, 10  ; R .-.
      cmpi r0, 50
      j    z, fret
      ldi  r1, 8   ; S ...
      cmpi r0, 51
      j    z, fret
      ldi  r1, 3   ; T -
      cmpi r0, 52
      j    z, fret
      ldi  r1, 12  ; U ..-
      cmpi r0, 53
      j    z, fret
      ldi  r1, 24  ; V ...-
      cmpi r0, 54
      j    z, fret
      ldi  r1, 14  ; W .--
      cmpi r0, 55
      j    z, fret
      ldi  r1, 25  ; X -..-
      cmpi r0, 56
      j    z, fret
      ldi  r1, 29  ; Y -.--
      cmpi r0, 57
      j    z, fret
      ldi  r1, 19  ; Z --..
      cmpi r0, 58
      j    z, fret
      ldi  r1, 63  ; 0 -----
      cmpi r0, 16
      j    z, fret
      ldi  r1, 62  ; 1 .----
      cmpi r0, 17
      j    z, fret
      ldi  r1, 60  ; 2 ..---
      cmpi r0, 18
      j    z, fret
      ldi  r1, 56  ; 3 ...--
      cmpi r0, 19
      j    z, fret
      ldi  r1, 48  ; 4 ....-
      cmpi r0, 20
      j    z, fret
      ldi  r1, 32  ; 5 .....
      cmpi r0, 21
      j    z, fret
      ldi  r1, 33  ; 6 -....
      cmpi r0, 22
      j    z, fret
      ldi  r1, 35  ; 7 --...
      cmpi r0, 23
      j    z, fret
      ldi  r1, 39  ; 8 ---..
      cmpi r0, 24
      j    z, fret
      ldi  r1, 47  ; 9 ----.
      cmpi r0, 25
      j    z, fret
      ldi  r1, 82  ; inverted commas .-..-.
      cmpi r0, 2
      j    z, fret
      ldi  r1, 94  ; apostrophe .----.
      cmpi r0, 7
      j    z, fret
      ldi  r1, 45  ; left bracket -.--.
      cmpi r0, 8
      j    z, fret
      ldi  r1, 109 ; right bracket -.--.-
      cmpi r0, 9
      j    z, fret
      ldi  r1, 42  ; cross .-.-.
      cmpi r0, 11
      j    z, fret
      ldi  r1, 115 ; comma --..--
      cmpi r0, 12
      j    z, fret
      ldi  r1, 97  ; hyphen -....-
      cmpi r0, 13
      j    z, fret
      ldi  r1, 106 ; full stop .-.-.-
      cmpi r0, 14
      j    z, fret
      ldi  r1, 41  ; fraction bar -..-.
      cmpi r0, 15
      j    z, fret
      ldi  r1, 71  ; colon ---...
      cmpi r0, 26
      j    z, fret
      ldi  r1, 49  ; double hyphen -...-
      cmpi r0, 29
      j    z, fret
      ldi  r1, 76  ; question mark ..--..
      cmpi r0, 31
      j    z, fret
      ldi  r1, 86  ; commercial at .--.-.
      cmpi r0, 32
      j    z, fret
      jmp  fetch           ; no signal for it: the next character
fret: ret
