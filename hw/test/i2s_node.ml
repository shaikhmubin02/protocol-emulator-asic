(* An I2S receiver (a DAC's input), written from the Philips I2S bus specification: the receiver
   takes SD and WS on the rising edge of BCLK; WS low is the left channel, high the right; data is
   MSB first and the MSB comes one BCLK period after WS changes, so the bit taken in the period in
   which WS has just changed is still the LSB of the word before. The transmitter changes SD and
   WS on the falling edge.

   It also measures what the specification constrains: the clock's period and high time, and that
   SD and WS are steady around each rising edge (they may only change while BCLK is low, away from
   the edge it is taken on). *)
open! Core

type t =
  { words : (bool * int) list (* (right, value), in order; the first, partial word is dropped *)
  ; lengths : int list (* bits in each word *)
  ; periods : int list (* cycles from one rising edge of BCLK to the next *)
  ; highs : int list (* cycles BCLK stays high *)
  ; min_setup : int (* cycles from the last change of SD or WS to the rising edge, at least *)
  ; frames : int list (* cycles from one left word's first bit to the next *)
  }

(* one value of each line a cycle *)
let read ~bclk ~ws ~sd =
  let n = Array.length bclk in
  let words = ref []
  and lengths = ref []
  and periods = ref []
  and highs = ref []
  and frames = ref [] in
  let min_setup = ref Int.max_value in
  let last_rise = ref None
  and last_change = ref 0
  and rise_at = ref 0 in
  let shift = ref 0
  and bits = ref 0
  and prev_ws = ref None
  and started = ref false
  and left_start = ref None in
  for c = 1 to n - 1 do
    if sd.(c) <> sd.(c - 1) || ws.(c) <> ws.(c - 1) then last_change := c;
    if bclk.(c) = 0 && bclk.(c - 1) = 1 then Option.iter !last_rise ~f:(fun r -> highs := (c - r) :: !highs);
    if bclk.(c) = 1 && bclk.(c - 1) = 0
    then (
      rise_at := c;
      Option.iter !last_rise ~f:(fun r -> periods := (c - r) :: !periods);
      last_rise := Some c;
      if Option.is_some !prev_ws then min_setup := Int.min !min_setup (c - !last_change);
      (* the levels the receiver takes: as they were in the cycle before the edge *)
      let w = ws.(c - 1)
      and d = sd.(c - 1) in
      (match !prev_ws with
       | Some p when p <> w ->
         (* WS just changed: this bit is the last (LSB) of the word before *)
         shift := (!shift lsl 1) lor d;
         incr bits;
         if !started
         then (
           words := (p = 1, !shift land 0xFFFF) :: !words;
           lengths := !bits :: !lengths);
         started := true;
         shift := 0;
         bits := 0;
         if w = 0
         then (
           Option.iter !left_start ~f:(fun s -> frames := (c - s) :: !frames);
           left_start := Some c)
       | _ ->
         shift := (!shift lsl 1) lor d;
         incr bits);
      prev_ws := Some w)
  done;
  { words = List.rev !words
  ; lengths = List.rev !lengths
  ; periods = !periods
  ; highs = !highs
  ; min_setup = !min_setup
  ; frames = !frames
  }
;;
