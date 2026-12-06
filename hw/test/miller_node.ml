(* An ISO/IEC 14443 type A card's receiver, reading the reader's frames from the envelope of the
   field (1: carrier on, 0: a pause), written from free documents: ECMA-340 (NFCIP-1, 2nd edition,
   whose 106 kbit/s layer is the type A one), TI's TRF7970A data sheet (which reproduces ISO/IEC
   14443-2's sequences), NXP's and ST's reader data sheets, and the Proxmark3 and libnfc sources.
   ISO/IEC 14443-2 and -3 themselves are not free and are not used.

   - "fc is 13,56 MHz"; a bit is "128/fc" (9.44 us, 471.98 cycles at 50 MHz); tx = 64/fc.
   - The pause: "t1" from 2,0 to 3,0 us (ECMA-340 Table 2; TI: "Pause for 2 to 3 us"). The rest of
     Table 2 is about the analog shape; this model checks t1.
   - Sequences (TI's reproduction of ISO/IEC 14443-2 Figure 10): X, the pause starting at tx; Y, no
     pause; Z, the pause at the start of the bit. No source gives how far a pause may be from its
     place; this model takes it within an eighth of a bit (Proxmark3's decoder works in eighths).
   - The coding: "logic "1": sequence X"; "logic "0": sequence Y" except "If there are two or more
     contiguous "0"s, sequence Z shall be used from the second "0" on" and "If the first bit after a
     "start of frame" is "0", sequence Z shall be used"; "start of communication: sequence Z";
     "end of communication: logic "0" followed by sequence Y" (TI; ECMA-340 9.2.1.3 says the same).
     A Z after a 1 breaks the rules and is flagged.
   - Frames (ECMA-340 11.2.1.5): a short frame is 7 data bits, lsb first, no parity; a standard
     frame is bytes lsb first, each followed by an odd parity bit. CRC_A: "G(x) = x16 + x12 + x5 +
     1", "pre-set value shall be (6363)", low byte sent first (libnfc's routine; ECMA-340's
     examples: 00 00 gives A0 1E, 12 34 gives 26 CF).
   - A frame is taken as ended once three bit times pass without a pause (the reader leaves room
     for the card's answer, at least 1172/fc, before its next frame).
   - Between frames: "The Sense Guard Time is defined as the minimum time between the start bits of
     two consecutive SENS_REQ commands. It has the value 7 000 / fc" (ECMA-340): checked between
     two short frames in a row. *)
open! Core

let tb = 50_000_000. *. 128. /. 13_560_000. (* cycles a bit *)

let crc_a bytes =
  let w =
    List.fold bytes ~init:0x6363 ~f:(fun w b ->
      let bt = (b lxor (w land 0xFF)) land 0xFF in
      let bt = (bt lxor (bt lsl 4)) land 0xFF in
      ((w lsr 8) lxor (bt lsl 8) lxor (bt lsl 3) lxor (bt lsr 4)) land 0xFFFF)
  in
  [ w land 0xFF; w lsr 8 ]
;;

type frame =
  { start : int (* the start of communication's pause *)
  ; bits : int list (* the information bits, first first *)
  ; short : bool
  ; bytes : int list (* a standard frame's bytes *)
  ; parity_ok : bool
  ; seqs : string (* the sequences seen, for the report *)
  }

type t =
  { mutable env : int
  ; mutable fall : int option
  ; mutable pauses : (int * int) list (* this frame's pauses (start, width), newest first *)
  ; mutable widths : int list (* every pause width seen, distinct *)
  ; mutable offs : int list (* how far each pause is from its place, cycles, distinct *)
  ; mutable frames : frame list
  ; mutable errors : string list
  }

let create () = { env = 1; fall = None; pauses = []; widths = []; offs = []; frames = []; errors = [] }
let error t cycle fmt = ksprintf (fun s -> t.errors <- sprintf "cycle %d: %s" cycle s :: t.errors) fmt
let add l v = if List.mem l v ~equal:Int.equal then l else v :: l

(* a frame ends when its last pause is more than two bits behind; decode it *)
let end_frame t =
  let pauses = List.rev t.pauses in
  t.pauses <- [];
  match pauses with
  | [] -> ()
  | (t0, _) :: rest ->
    (* each later pause: its bit and whether it sits at the start (Z) or the middle (X) *)
    let placed =
      List.filter_map rest ~f:(fun (s, _) ->
        let rel = Float.of_int (s - t0) /. tb in
        let k = Float.iround_down_exn rel in
        let frac = rel -. Float.of_int k in
        let near x = Float.(abs (frac -. x) <= 0.125) in
        if near 0. then (t.offs <- add t.offs (Float.iround_nearest_exn (frac *. tb)); Some (k, 'Z'))
        else if near 1. then (t.offs <- add t.offs (Float.iround_nearest_exn ((frac -. 1.) *. tb)); Some (k + 1, 'Z'))
        else if near 0.5 then (t.offs <- add t.offs (Float.iround_nearest_exn ((frac -. 0.5) *. tb)); Some (k, 'X'))
        else (
          error t s "a pause %.2f bits after the start, off the grid" rel;
          None))
    in
    let last = List.fold placed ~init:0 ~f:(fun m (k, _) -> Int.max m k) in
    (* the sequences from bit 1 to two bits past the last pause *)
    let seq k = match List.find placed ~f:(fun (j, _) -> j = k) with Some (_, c) -> c | None -> 'Y' in
    let seqs = List.init (last + 2) ~f:(fun i -> seq (i + 1)) in
    (* decode: a 1 is X; a 0 is Y after a 1, Z after a 0 or the start; Y after a 0 ends it *)
    let rec go prev acc = function
      | [] -> List.rev acc, false
      | 'X' :: rest -> go 1 (1 :: acc) rest
      | 'Z' :: rest ->
        if prev = 1 then error t t0 "a Z sequence after a 1";
        go 0 (0 :: acc) rest
      | _ :: rest -> if prev = 1 then go 0 (0 :: acc) rest else List.rev acc, true
    in
    let bits, ended = go 0 [] seqs in
    if not ended then error t t0 "no end of communication";
    (* the end of communication's own 0 is the last bit *)
    let bits = List.drop_last bits |> Option.value ~default:[] in
    let n = List.length bits in
    let short = n = 7 in
    let bytes, parity_ok =
      if short || n % 9 <> 0
      then [], true
      else (
        let chunks = List.chunks_of bits ~length:9 in
        ( List.map chunks ~f:(fun c -> List.foldi (List.take c 8) ~init:0 ~f:(fun i v b -> v lor (b lsl i)))
        , List.for_all chunks ~f:(fun c -> List.count c ~f:(fun b -> b = 1) % 2 = 1) ))
    in
    (* a frame whose bits are not whole bytes with parity is a bit-oriented anticollision frame
       (ECMA-340 11.2.1.5.3); the test checks its bits *)
    if not parity_ok then error t t0 "a parity bit wrong";
    (match t.frames with
     | prev :: _ when prev.short && short && Float.(of_int Int.(t0 - prev.start) < 7000. *. 50. /. 13.56) ->
       error t t0 "two short frames %.1f us apart, start to start (7000/fc = 516.2)" (Float.of_int (t0 - prev.start) /. 50.)
     | _ -> ());
    t.frames <- { start = t0; bits; short; bytes; parity_ok; seqs = String.of_char_list ('Z' :: seqs) } :: t.frames
;;

(* [env]: the reader's envelope, 1 for the carrier on, 0 for a pause *)
let step t ~cycle ~env =
  (match t.env, env with
   | 1, 0 -> t.fall <- Some cycle
   | 0, 1 ->
     Option.iter t.fall ~f:(fun f ->
       let w = cycle - f in
       t.widths <- add t.widths w;
       if w < 100 || w > 150 then error t f "a pause of %.2f us (2,0 to 3,0)" (Float.of_int w /. 50.);
       t.pauses <- (f, w) :: t.pauses)
   | _ -> ());
  t.env <- env;
  match t.pauses with
  | (s, _) :: _ when env = 1 && Float.(of_int Int.(cycle - s) > 3. *. tb) -> end_frame t
  | _ -> ()
;;

let frames t = List.rev t.frames
let errors t = List.rev t.errors
