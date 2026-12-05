(* An SSI absolute encoder, written from the manufacturers' documents quoted in the SSI notes
   (SICK 8027422/2022-02-08; HEIDENHAIN "Interfaces of HEIDENHAIN Encoders" 12/2021, the SSI
   section; POSITAL "SSI Encoders"; Hengstler "Technical Datasheet Interface, ACURO - SSI / BiSS";
   Balluff BTL C1 SSI manual), quoted with their symbols written in ASCII. Where they differ, it takes the strictest value they share:

   - Lines: clock from the reader, data from the encoder, both HIGH when idle (HEIDENHAIN,
     POSITAL).
   - "The internally and cyclically generated position value is stored on the first falling
     clock edge" (HEIDENHAIN; SICK, POSITAL, Hengstler, Balluff alike).
   - "At the first low-high edge ... the most significant bit of the position value is
     transmitted ... At every subsequent low-high edge of the clock sequence, the next lower
     significant bit is transmitted" (SICK). Each change comes [tv] cycles after the rising edge:
     SICK "tv < T/2", HEIDENHAIN "t1 <= 0.4 us (without cable)".
   - "After the least significant bit (LSB) was shifted out, the last rising edge transition of
     the clock signal ... switches the data line to low" (POSITAL); "the data output line remains
     at LOW level until the encoder is ready for a new measured-value request (t2)" (HEIDENHAIN).
     Balluff: "n  Number of bits to be transmitted (requires n+1 clock impulses)"; SICK and
     Hengstler count one clock per bit ("Clock 1-14: Position bits", "25 Clock cycles for
     Multiturn"). Both are accepted. With n pulses the LSB stays on the line for 2 T after the
     last falling edge, then the line goes LOW (Balluff: "the current data level will be
     maintained for the time to (t_o = 2 x T_Clk timeout times) after the last negative edge").
   - The monoflop: once the clock has stayed HIGH for [tm] cycles the transfer is over, the data
     line goes HIGH and the next falling edge stores a new position ("If the data output is
     interrupted (CLOCK = HIGH for t >= t2), then a new position value will be stored on the next
     falling clock edge", HEIDENHAIN). tm: SICK 15 to 25 us (150 us for some products),
     HEIDENHAIN 17 to 20 us plus a pause of 5 us, POSITAL 20 us minimum, Hengstler 10 to 30 us.
   - Clocks after the end bit leave the data LOW (Balluff's default; repeating the word is
     optional and "not all encoder models support" it, POSITAL).

   It checks the reader against the limits every source accepts: each clock period (falling edge
   to falling edge and rising to rising, within a transfer) from 1 us to 10 us (HEIDENHAIN
   "T = 1 us to 10 us"; the others allow at least that range), each clock phase at least 125 ns
   (Hengstler tMASh, tMASl), n or n + 1 rising edges per transfer, and no falling edge while
   the data line is still LOW after a transfer (a read inside tm gets the old value again,
   HEIDENHAIN and POSITAL; "A further transfer of data cannot be started until the data line
   switches to high again", Hengstler). *)
open! Core

type t =
  { bits : int
  ; gray : bool
  ; tm : int (* cycles *)
  ; tv : int (* cycles from a rising clock edge to the data change, at least 1 *)
  ; position : int -> int (* the encoder's position at a cycle, already within [bits] *)
  ; mutable data : int (* the data line *)
  ; mutable pending : (int * int) list (* (cycle, level) changes still to come *)
  ; mutable clk : int
  ; mutable in_transfer : bool
  ; mutable word : int (* the word being sent, as coded *)
  ; mutable rising : int (* rising edges in this transfer *)
  ; mutable high_since : int
  ; mutable low_since : int
  ; mutable last_fall : int option
  ; mutable last_rise : int option
  ; mutable period_now : int (* the last falling-to-falling period of this transfer *)
  ; mutable started : bool
  ; mutable pulses : int list (* newest first: clock pulses of each finished transfer *)
  ; mutable reads : (int * int) list (* newest first: (cycle stored, position) *)
  ; mutable errors : string list (* newest first *)
  ; mutable min_period : int
  ; mutable max_period : int
  ; mutable min_phase : int
  ; mutable min_pause : int option (* data HIGH (idle) to the next transfer's first edge *)
  ; mutable idle_since : int
  }

let create ?(gray = false) ~bits ~tm ~tv ~position () =
  if tv < 1 then invalid_arg "Ssi_node.create: tv must be at least 1 cycle";
  { bits
  ; gray
  ; tm
  ; tv
  ; position
  ; data = 1
  ; pending = []
  ; clk = 1
  ; in_transfer = false
  ; word = 0
  ; rising = 0
  ; high_since = 0
  ; low_since = 0
  ; last_fall = None
  ; last_rise = None
  ; period_now = 0
  ; started = false
  ; pulses = []
  ; reads = []
  ; errors = []
  ; min_period = Int.max_value
  ; max_period = 0
  ; min_phase = Int.max_value
  ; min_pause = None
  ; idle_since = 0
  }
;;

let to_gray v = v lxor (v lsr 1)
let error t cycle fmt = ksprintf (fun s -> t.errors <- sprintf "cycle %d: %s" cycle s :: t.errors) fmt
let us cycles = Float.of_int cycles *. 0.02

let period t cycle last what =
  Option.iter last ~f:(fun l ->
    let p = cycle - l in
    t.min_period <- Int.min t.min_period p;
    t.max_period <- Int.max t.max_period p;
    if String.equal what "falling edge" then t.period_now <- p;
    if p < 50 || p > 500
    then error t cycle "clock period %.2f us (%s to %s), outside 1 to 10 us" (us p) what what)
;;

let end_transfer t cycle =
  if t.rising < t.bits || t.rising > t.bits + 1
  then
    error t cycle "transfer of %d clock pulses; %d bits need %d or %d" t.rising t.bits t.bits (t.bits + 1);
  t.pulses <- t.rising :: t.pulses;
  t.in_transfer <- false;
  t.pending <- [];
  t.data <- 1;
  t.idle_since <- cycle
;;

(* [clk] is the clock line in this cycle. Returns the data line for this cycle. *)
let step t ~cycle ~clk =
  if not t.started
  then (
    (* the line's level when the encoder starts is not an edge *)
    t.started <- true;
    t.clk <- clk;
    t.high_since <- cycle;
    t.low_since <- cycle);
  (* after the LSB with no further pulse: the level holds for 2 T after the last falling edge *)
  (match t.last_fall with
   | Some f
     when t.in_transfer && t.rising = t.bits && t.clk = 1 && cycle >= f + (2 * t.period_now) ->
     t.data <- 0
   | _ -> ());
  (* the monoflop: the clock HIGH for tm ends the transfer *)
  if t.in_transfer && t.clk = 1 && cycle - t.high_since >= t.tm then end_transfer t cycle;
  if clk <> t.clk
  then (
    let phase = cycle - if clk = 0 then t.high_since else t.low_since in
    (* only inside a transfer: before the first one the line may still be at the reader's
       power-up level *)
    if t.in_transfer && phase < 7
    then error t cycle "clock %s for only %d ns (125 ns at least)" (if clk = 0 then "HIGH" else "LOW") (phase * 20);
    if t.in_transfer then t.min_phase <- Int.min t.min_phase phase;
    if clk = 0
    then (
      t.low_since <- cycle;
      if not t.in_transfer
      then (
        if t.data = 0
        then error t cycle "a read started while the data line was still LOW (inside tm)";
        let p = t.position cycle in
        t.word <- (if t.gray then to_gray p else p);
        t.in_transfer <- true;
        t.rising <- 0;
        t.last_fall <- None;
        t.last_rise <- None;
        (* from the end of the previous transfer; the first has none *)
        if not (List.is_empty t.reads)
        then (
          let pause = cycle - t.idle_since in
          t.min_pause <- Some (Option.value_map t.min_pause ~default:pause ~f:(Int.min pause)));
        t.reads <- (cycle, p) :: t.reads)
      else period t cycle t.last_fall "falling edge";
      t.last_fall <- Some cycle)
    else (
      t.high_since <- cycle;
      if t.in_transfer
      then (
        period t cycle t.last_rise "rising edge";
        t.last_rise <- Some cycle;
        t.rising <- t.rising + 1;
        let level =
          if t.rising <= t.bits then (t.word lsr (t.bits - t.rising)) land 1 else 0
        in
        t.pending <- t.pending @ [ cycle + t.tv, level ]));
    t.clk <- clk);
  (match t.pending with
   | (c, level) :: rest when c <= cycle ->
     t.data <- level;
     t.pending <- rest
   | _ -> ());
  t.data
;;

let reads t = List.rev t.reads
let pulses t = List.rev t.pulses
let errors t = List.rev t.errors
