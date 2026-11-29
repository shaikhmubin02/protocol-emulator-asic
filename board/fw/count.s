; Bring-up: count in r1, one count every two cycles from the cycle the engine starts. Engines
; started by one write and stopped by one write hold the same count.

      ldi  r1, 0
loop: addi r1, 1
      jmp  loop
