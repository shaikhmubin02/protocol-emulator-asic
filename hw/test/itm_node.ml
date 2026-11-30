(* A trace receiver for SWO in UART (NRZ) mode, as a debug probe reads it, written from ARM's
   documents:
   - CoreSight Components TRM (ARM DDI 0314H) 11.11.2 and the TPIU-M TRM 2.6: NRZ is a UART,
     10-bit frames (a 0, 8 data bits, a 1), the line high when idle; the bits LSB first, as every
     byte of the ITM stream is (ARMv7-M ARM, ARM DDI 0403E.e, D4.1);
   - ARMv7-M ARM appendix D4 (Tables D4-1 to D4-4): a Synchronization packet is at least 47 zero
     bits and a one (here, byte-aligned: five or more 00 bytes and an 80); Overflow is 0x70; a
     Local timestamp is LTS2, the single byte 0TTT0000 with TTT 1 to 6, or LTS1, the header
     11TC0000 and 1 to 4 bytes of 7 bits, least significant first, bit 7 set on all but the last;
     an Instrumentation packet is the header AAAAA0SS (port A, SS 01, 10 or 11 for 1, 2 or 4
     payload bytes, least significant first). Any other header is an error here (the source sends
     none of them).
   The receiver is told the bit time in cycles, takes each bit in its middle, and also checks that
   every edge on the line is on the bit grid of its frame. For each Instrumentation packet it
   keeps the cycle at which the start bit of its last byte appeared, so a test can compare local
   timestamps with the time on the line. *)
open! Core

type packet =
  | Sync
  | Overflow
  | Timestamp of { tc : int; value : int }
  | Instrumentation of { port : int; size : int; value : int; last_byte_at : int }
[@@deriving sexp_of, equal]

type t =
  { frames : (int * int) list (* (cycle of the start bit's edge, byte) *)
  ; packets : packet list
  ; errors : string list
  }

let read ~bit line =
  let n = Array.length line in
  let errors = ref []
  and frames = ref [] in
  let err s = errors := s :: !errors in
  let c = ref 1 in
  while !c < n do
    if line.(!c - 1) = 1 && line.(!c) = 0
    then (
      let s = !c in
      if s + (10 * bit) > n
      then c := n
      else (
        let at k = line.(s + (bit / 2) + (k * bit)) in
        if at 0 <> 0 then err (sprintf "frame at cycle %d: start bit not 0 in its middle" s);
        let byte = List.foldi (List.init 8 ~f:(fun k -> at (k + 1))) ~init:0 ~f:(fun k acc v -> acc lor (v lsl k)) in
        if at 9 <> 1 then err (sprintf "frame at cycle %d: stop bit is 0" s);
        (* every edge inside the frame on its bit grid *)
        for k = s + 1 to s + (10 * bit) - 1 do
          if line.(k) <> line.(k - 1) && (k - s) mod bit <> 0
          then err (sprintf "frame at cycle %d: an edge %d cycles in, off the %d-cycle grid" s (k - s) bit)
        done;
        frames := (s, byte) :: !frames;
        (* the next start bit comes after the middle of the stop bit *)
        c := s + (9 * bit) + (bit / 2)))
    else incr c
  done;
  let frames = List.rev !frames in
  let bytes = Array.of_list frames in
  let nb = Array.length bytes in
  let packets = ref [] in
  let i = ref 0 in
  while !i < nb do
    let at0, h = bytes.(!i) in
    let take k = if !i + k < nb then Some (snd bytes.(!i + k)) else None in
    if h = 0x00
    then (
      let j = ref !i in
      while !j < nb && snd bytes.(!j) = 0 do
        incr j
      done;
      if !j - !i >= 5 && !j < nb && snd bytes.(!j) = 0x80
      then packets := Sync :: !packets
      else err (sprintf "byte at cycle %d: zero bytes not ending a Synchronization packet" at0);
      i := !j + 1)
    else if h = 0x70
    then (
      packets := Overflow :: !packets;
      incr i)
    else if h land 0x8F = 0 && (h lsr 4) land 7 <> 0 && (h lsr 4) land 7 <> 7
    then (
      (* LTS2 *)
      packets := Timestamp { tc = 0; value = (h lsr 4) land 7 } :: !packets;
      incr i)
    else if h land 0xCF = 0xC0
    then (
      (* LTS1: up to 4 bytes of 7 bits *)
      let rec go k acc =
        match take k with
        | None -> err (sprintf "timestamp at cycle %d cut short" at0); None
        | Some b ->
          let acc = acc lor ((b land 0x7F) lsl (7 * (k - 1))) in
          if b land 0x80 = 0 then Some (k, acc)
          else if k = 4 then (err (sprintf "timestamp at cycle %d longer than 4 bytes" at0); None)
          else go (k + 1) acc
      in
      match go 1 0 with
      | Some (k, v) ->
        packets := Timestamp { tc = (h lsr 4) land 3; value = v } :: !packets;
        i := !i + k + 1
      | None -> i := nb)
    else if h land 0x04 = 0 && h land 0x03 <> 0
    then (
      let size = [| 0; 1; 2; 4 |].(h land 3) in
      if !i + size >= nb
      then (
        err (sprintf "packet at cycle %d cut short" at0);
        i := nb)
      else (
        let value =
          List.foldi (List.init size ~f:(fun k -> snd bytes.(!i + 1 + k))) ~init:0 ~f:(fun k acc b -> acc lor (b lsl (8 * k)))
        in
        packets
        := Instrumentation { port = h lsr 3; size; value; last_byte_at = fst bytes.(!i + size) } :: !packets;
        i := !i + size + 1))
    else (
      err (sprintf "byte at cycle %d: header %02x is not one the source sends" at0 h);
      incr i)
  done;
  { frames; packets = List.rev !packets; errors = List.rev !errors }
;;
