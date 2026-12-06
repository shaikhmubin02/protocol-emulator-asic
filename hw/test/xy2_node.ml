(* An XY2-100 scanner driver's receiver, written from public documents (no document from the
   protocol's originator is public): Newson's rhothor X7 XY2-100 data sheet, RAYLASE's SS-III
   XY2-100-E interface document, Cambridge Technology's ScanMaster Controller manual (appendix F),
   ScannerMAX's Mach-DSP manual, HALaser's E1803D manual and OMRON's CK3M manual.

   - The clock, "2MHz nominal" (SMC), "Continuously running" (Newson); no source gives a
     tolerance, and only the Mach-DSP manual a duty cycle: "any reasonable duty cycle". This model
     reports the periods and phases it saw.
   - Edges: "When it goes high, the data bit changes. When it goes low, the data bit is sampled"
     (Newson); "Sync and data are sampled on the falling edge of the clock and must observe a 50ns
     setup and 50ns hold" (SMC); Newson's table gives "data-in setup time tDS 50 ns" and "data-in
     hold time tDH 100 ns". Checked here: 50 ns setup and 100 ns hold for SYNC and every data
     line, at every falling edge.
   - The frame: 20 bits, "a 3-bit control code, one 16-bit position word (unsigned, MSB first),
     and a parity bit (even parity)" (SMC); "001 is the only supported control code" (SMC); Newson
     and E1803D give 001 too.
   - SYNC: "The SYNC bit goes high when the first bit can be sent. It remains high for 19 bits and
     goes low when the parity can be sent" (Newson); "The last bit of a frame is shown by a '0' on
     the SYNC line" (RAYLASE). A frame here starts at the first falling edge that samples SYNC high
     after one that sampled it low, and must sample SYNC high for bits 1 to 19 and low for bit 20.
   - Parity: every source that uses it says "even", none says over which bits. With control code
     001 the two readings (all 19 bits before it, or the 16 data bits only) give opposite parity
     bits, so this model checks neither and reports how many frames each reading accepts.
   - Frames: 20 clocks, 10 us at 2 MHz, "100 kwords/s" (Newson); the diagrams show them back to
     back. Reported, not checked. *)
open! Core

type frame =
  { start : int (* the cycle of the falling edge that sampled bit 1 *)
  ; words : int array (* the 20-bit word on each data line, bit 1 first (the MSB) *)
  }

type t =
  { lines : int (* how many data lines: 2 for X and Y, 3 with Z *)
  ; mutable clk : int
  ; mutable last_rise : int option
  ; mutable last_fall : int option
  ; mutable periods : int list
  ; mutable highs : int list
  ; mutable lows : int list
  ; mutable sync_and_data : int array (* SYNC, then the data lines, as last seen *)
  ; last_change : int array (* the cycle each of them last changed *)
  ; mutable min_setup : int
  ; mutable min_hold : int
  ; mutable bits : int list array (* SYNC and each data line, this frame, newest first *)
  ; mutable count : int (* bits so far in this frame; 0 = waiting for SYNC *)
  ; mutable frame_start : int
  ; mutable prev_sync : int
  ; mutable frames : frame list
  ; mutable errors : string list
  }

let create ?(lines = 2) () =
  { lines
  ; clk = 0
  ; last_rise = None
  ; last_fall = None
  ; periods = []
  ; highs = []
  ; lows = []
  ; sync_and_data = Array.create ~len:(lines + 1) 0
  ; last_change = Array.create ~len:(lines + 1) (-1_000_000)
  ; min_setup = Int.max_value
  ; min_hold = Int.max_value
  ; bits = Array.create ~len:(lines + 1) []
  ; count = 0
  ; frame_start = 0
  ; prev_sync = 0
  ; frames = []
  ; errors = []
  }
;;

let error t cycle fmt = ksprintf (fun s -> t.errors <- sprintf "cycle %d: %s" cycle s :: t.errors) fmt
let name k = if k = 0 then "SYNC" else sprintf "data line %d" k

let falling t cycle =
  (* setup: how long each line has been steady *)
  Array.iteri t.last_change ~f:(fun k c ->
    let setup = cycle - c in
    if setup < t.min_setup then t.min_setup <- setup;
    if setup * 20 < 50 && Option.is_some t.last_rise
    then error t cycle "%s changed %d ns before the falling edge (50 ns setup)" (name k) (setup * 20));
  let s = t.sync_and_data in
  if t.count = 0
  then (
    if s.(0) = 1 && t.prev_sync = 0
    then (
      t.count <- 1;
      t.frame_start <- cycle;
      Array.iteri s ~f:(fun k v -> t.bits.(k) <- [ v ])))
  else (
    t.count <- t.count + 1;
    Array.iteri s ~f:(fun k v -> t.bits.(k) <- v :: t.bits.(k));
    if t.count < 20 && s.(0) = 0
    then (
      error t cycle "SYNC low at bit %d of a frame (high for bits 1 to 19)" t.count;
      t.count <- 0)
    else if t.count = 20
    then (
      if s.(0) = 1 then error t cycle "SYNC still high at bit 20 of a frame";
      let word bits = List.fold (List.rev bits) ~init:0 ~f:(fun w b -> (w lsl 1) lor b) in
      let words = Array.init t.lines ~f:(fun k -> word t.bits.(k + 1)) in
      Array.iteri words ~f:(fun k w ->
        if w lsr 17 <> 0b001
        then error t cycle "control code %d%d%d on %s (001)" ((w lsr 19) land 1) ((w lsr 18) land 1) ((w lsr 17) land 1) (name (k + 1)));
      t.frames <- { start = t.frame_start; words } :: t.frames;
      t.count <- 0));
  t.prev_sync <- s.(0)
;;

(* the chip's pins this cycle *)
let step t ~cycle ~clk ~sync ~data =
  let now = Array.of_list (sync :: data) in
  Array.iteri now ~f:(fun k v ->
    if v <> t.sync_and_data.(k)
    then (
      (* hold: how long after the last falling edge it changed *)
      Option.iter t.last_fall ~f:(fun f ->
        let hold = cycle - f in
        if hold < t.min_hold then t.min_hold <- hold;
        if hold * 20 < 100 then error t cycle "%s changed %d ns after the falling edge (100 ns hold)" (name k) (hold * 20));
      t.last_change.(k) <- cycle));
  t.sync_and_data <- now;
  (match t.clk, clk with
   | 0, 1 ->
     Option.iter t.last_rise ~f:(fun r -> t.periods <- (cycle - r) :: t.periods);
     Option.iter t.last_fall ~f:(fun f -> t.lows <- (cycle - f) :: t.lows);
     t.last_rise <- Some cycle
   | 1, 0 ->
     Option.iter t.last_rise ~f:(fun r -> t.highs <- (cycle - r) :: t.highs);
     falling t cycle;
     t.last_fall <- Some cycle
   | _ -> ());
  t.clk <- clk
;;

let frames t = List.rev t.frames
let errors t = List.rev t.errors

(* the 16-bit position in a 20-bit word, and the parity verdicts of the two readings *)
let position w = (w lsr 1) land 0xFFFF
let even_over_all w = Int.popcount (w land 0xFFFFF) land 1 = 0
let even_over_data w = Int.popcount (w land 0x1FFFF) land 1 = 0

let range l =
  match List.min_elt l ~compare:Int.compare, List.max_elt l ~compare:Int.compare with
  | Some a, Some b when a = b -> sprintf "%d" a
  | Some a, Some b -> sprintf "%d to %d" a b
  | _ -> "none"
;;
