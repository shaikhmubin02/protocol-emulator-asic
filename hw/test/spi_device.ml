(* A device on an SPI bus in mode 0, at the level of the pins: SCK idles low, both sides take
   data on the rising edge and change it on the falling edge, MSB first. What the device does
   with the bytes is given as functions: [select] gives the first byte it sends after CS falls,
   [byte] takes each byte that came in and gives the next one to send, [deselect] runs when CS
   rises, and [clock_deselected] sees MOSI at each rising edge of SCK while CS is high. With CS
   high the device lets go of MISO, which a pull-up holds high.

   It also measures the bus, in ns: SCK's period and its high and low times, how long MOSI is
   steady before each rising edge, and how long CS stays high between transactions. *)
open! Core

let bit v k = (v lsr k) land 1

type t =
  { select : unit -> int
  ; byte : int -> int
  ; deselect : unit -> unit
  ; clock_deselected : int -> unit
  ; mutable sck : int
  ; mutable mosi : int
  ; mutable cs : int
  ; mutable rx : int
  ; mutable bits : int
  ; mutable tx : int
  ; mutable miso : int
  ; mutable last_rise : float option
  ; mutable last_fall : float option
  ; mutable last_mosi : float
  ; mutable cs_rose : float option
  ; mutable periods : (float * float) list (* (time of a rising edge, time since the one before) *)
  ; mutable min_high : float
  ; mutable min_low : float
  ; mutable min_setup : float
  ; mutable min_cs_high : float
  ; mutable errors : string list
  }

let create ?(clock_deselected = fun (_ : int) -> ()) ~select ~byte ~deselect () =
  { select; byte; deselect; clock_deselected; sck = 0; mosi = 0; cs = 1; rx = 0; bits = 0
  ; tx = 0xFF; miso = 1; last_rise = None; last_fall = None; last_mosi = 0.; cs_rose = None
  ; periods = []; min_high = Float.infinity; min_low = Float.infinity
  ; min_setup = Float.infinity; min_cs_high = Float.infinity; errors = [] }
;;

let error t s = t.errors <- s :: t.errors

(* the levels on the wires at time [now] (ns) *)
let step t ~now ~sck ~mosi ~cs =
  if mosi <> t.mosi then t.last_mosi <- now;
  if cs <> t.cs && (sck = 1 || t.sck = 1) then error t "CS changed with SCK high";
  if cs = 0 && t.cs = 1
  then (
    Option.iter t.cs_rose ~f:(fun r -> t.min_cs_high <- Float.min t.min_cs_high (now -. r));
    t.bits <- 0;
    t.rx <- 0;
    t.tx <- t.select () land 0xFF;
    t.miso <- bit t.tx 7);
  if cs = 1 && t.cs = 0
  then (
    if t.bits <> 0 then error t "CS rose in the middle of a byte";
    t.cs_rose <- Some now;
    t.deselect ());
  if sck = 1 && t.sck = 0
  then (
    Option.iter t.last_rise ~f:(fun r -> t.periods <- (now, now -. r) :: t.periods);
    Option.iter t.last_fall ~f:(fun f -> t.min_low <- Float.min t.min_low (now -. f));
    t.last_rise <- Some now;
    if cs = 1
    then t.clock_deselected mosi
    else (
      t.min_setup <- Float.min t.min_setup (now -. t.last_mosi);
      t.rx <- ((t.rx lsl 1) lor mosi) land 0xFF;
      t.bits <- t.bits + 1;
      if t.bits = 8
      then (
        t.bits <- 0;
        t.tx <- t.byte t.rx land 0xFF)));
  if sck = 0 && t.sck = 1
  then (
    Option.iter t.last_rise ~f:(fun r -> t.min_high <- Float.min t.min_high (now -. r));
    t.last_fall <- Some now;
    (* the next bit out: bit 7 of the next byte once a byte is complete *)
    if cs = 0 then t.miso <- bit t.tx (7 - t.bits));
  if cs = 1 then t.miso <- 1;
  t.sck <- sck;
  t.mosi <- mosi;
  t.cs <- cs
;;

(* the shortest SCK period among the rising edges in [from, until) *)
let min_period ?(from = Float.neg_infinity) ?(until = Float.infinity) t =
  List.filter_map t.periods ~f:(fun (at, p) -> if Float.(at >= from && at < until) then Some p else None)
  |> List.reduce ~f:Float.min
;;

let timing_line t =
  let p = Option.value_exn (min_period t) in
  sprintf "SCK %.2f MHz at most, high %.0f ns and low %.0f ns at least; MOSI steady %.0f ns before each rising edge; CS high %.0f ns between transactions"
    (1000. /. p) t.min_high t.min_low t.min_setup t.min_cs_high
;;
