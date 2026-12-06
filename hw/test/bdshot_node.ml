(* An ESC speaking bidirectional DShot, written from public documents (DShot has no formal
   standard): Betaflight's DShot page and source, the Bluejay project's EDT specification, AM32's
   ESC source, ArduPilot's, PX4's and NuttX's documentation.

   - The line idles high ("DShot bidir uses inverted signal levels (idle is 1)", Betaflight) with
     a pull-up; each bit starts with the line going low, and a 1 is low for the longer part of
     the bit. Read as AM32 reads it: a bit is a 1 if its pulse is longer than half a bit
     ("dpulse[i] = (pdiff > halfpulsetime)"), and a frame is taken only if its length is within
     1/16 of the frame length at the rate (AM32 accepts the mean of the frames it has seen plus or
     minus 1/16; no source gives another tolerance).
   - The frame: 16 bits, most significant first, "The first 11 bits are the actual throttle
     value. The next bit is to signal the ESC to provide a telemetry update ... and the remaining
     4 bits are a checksum"; bidirectional: "the lowest 4 bits hold the complement of the other
     nibbles xor'd together" (Betaflight).
   - The reply: "30us after receiving the dshot frame the esc responds" (Betaflight; NuttX says
     30 to 40 us; [reply_us] sets it), "sent uninverted at a bitrate of 5/4 * the dshot bitrate".
     The 16-bit value "eee mmmmmmmmm" plus "the complemented xor'd nibbles", GCR-coded nibble by
     nibble with Betaflight's table, then 21 bits "starting with a bit value of 0 and changing the
     bit value in the next bit if the current bit in the incoming value is a 1". The line follows
     the bit (the start bit is low); after the 21 bits the ESC lets go and the pull-up takes it
     high. The value comes from a period in microseconds as AM32 makes it (the first 1 of the top
     seven bits sets the shift). A stopped motor sends 0FFFh.
   - The next frame: "The esc needs to be ready after 40us + one dshot frame length to receive
     the next dshot packet" (Betaflight), counted here from the end of the controller's frame.
   - This ESC answers every frame, as Betaflight's and AM32's code do ([reply] false: an ESC that
     does not answer, "if the esc cpu is overburdened"). It flags the controller driving the line
     while the ESC drives it. *)
open! Core

let gcr = [| 0x19; 0x1b; 0x12; 0x13; 0x1d; 0x15; 0x16; 0x17; 0x1a; 0x09; 0x0a; 0x0b; 0x1e; 0x0d; 0x0e; 0x0f |]

(* the 12-bit eee mmmmmmmmm value for a period in microseconds, as AM32 makes it *)
let encode_period p =
  let p = Int.min p 65535 in
  let shift = ref 0 in
  (try
     for i = 15 downto 9 do
       if p lsr i = 1
       then (
         shift := i + 1 - 9;
         raise Exit)
     done
   with
   | Exit -> ());
  (!shift lsl 9) lor (p lsr !shift)
;;

(* the 16-bit telemetry value: the 12 bits and the complemented XOR of their nibbles *)
let with_csum v12 =
  let c = (v12 lxor (v12 lsr 4) lxor (v12 lsr 8)) land 0xF in
  (v12 lsl 4) lor (lnot c land 0xF)
;;

(* the 21 line levels of a reply, first first *)
let reply_levels v16 =
  let g = List.concat_map [ 12; 8; 4; 0 ] ~f:(fun sh -> let c = gcr.((v16 lsr sh) land 0xF) in List.init 5 ~f:(fun i -> (c lsr (4 - i)) land 1)) in
  let lvl = ref 0 in
  0 :: List.map g ~f:(fun b -> if b = 1 then lvl := 1 - !lvl; !lvl)
;;

type frame =
  { at : int (* its first falling edge *)
  ; bits : int (* the 16 bits *)
  ; length : int (* first falling edge to the end of the 16th bit, cycles *)
  }

type t =
  { bit : float (* cycles per DShot bit *)
  ; reply_delay : int
  ; reply : bool
  ; mutable period_us : int (* what the ESC reports *)
  ; mutable line : int
  ; mutable falls : int list (* this frame's falling edges, newest first *)
  ; mutable lows : (int * int) list (* (low time, bit) for each bit, newest first *)
  ; mutable last_rise : int
  ; mutable frames : frame list
  ; mutable replies : int list (* the 16-bit values sent, newest first *)
  ; mutable sending : (int * int) list (* (from cycle, level) still to come *)
  ; mutable esc_drives : bool
  ; mutable esc_until : int
  ; mutable last_end : int
  ; mutable low0 : int list
  ; mutable low1 : int list
  ; mutable gaps : int list (* from the end of a frame to the next frame's start, cycles *)
  ; mutable errors : string list
  }

let create ?(rate = 600) ?(reply_us = 30.) ?(reply = true) ~period_us () =
  { bit = 50_000. /. Float.of_int rate
  ; reply_delay = Float.iround_nearest_exn (reply_us *. 50.)
  ; reply
  ; period_us
  ; line = 1
  ; falls = []
  ; lows = []
  ; last_rise = 0
  ; frames = []
  ; replies = []
  ; sending = []
  ; esc_drives = false
  ; esc_until = -1
  ; last_end = -1_000_000
  ; low0 = []
  ; low1 = []
  ; gaps = []
  ; errors = []
  }
;;

let error t cycle fmt = ksprintf (fun s -> t.errors <- sprintf "cycle %d: %s" cycle s :: t.errors) fmt
let add l v = if List.mem l v ~equal:Int.equal then l else v :: l

let end_frame t cycle =
  let falls = List.rev t.falls in
  let lows = List.rev t.lows in
  let start = List.hd_exn falls in
  let n = List.length lows in
  let length = Float.iround_nearest_exn (Float.of_int (List.last_exn falls - start) +. t.bit) in
  t.falls <- [];
  t.lows <- [];
  if n <> 16
  then error t cycle "a frame of %d bits" n
  else (
    let nominal = 16. *. t.bit in
    if Float.(abs (of_int length -. nominal) > nominal /. 16.)
    then error t start "a frame %d cycles long (%.0f +- 1/16)" length nominal;
    let bits = List.fold lows ~init:0 ~f:(fun v (_, b) -> (v lsl 1) lor b) in
    let v12 = bits lsr 4 in
    let c = (v12 lxor (v12 lsr 4) lxor (v12 lsr 8)) land 0xF in
    if bits land 0xF <> lnot c land 0xF then error t start "frame %04x: checksum not the complemented XOR" bits;
    let gap = start - t.last_end in
    if t.last_end > 0
    then (
      t.gaps <- gap :: t.gaps;
      if Float.(of_int gap < 2000. +. nominal) then error t start "a frame %.1f us after the last one ended (40 us + one frame)" (Float.of_int gap /. 50.));
    let fin = start + length in
    t.last_end <- fin;
    t.frames <- { at = start; bits; length } :: t.frames;
    if t.reply
    then (
      let v16 = with_csum (if t.period_us >= 65535 then 0xFFF else encode_period t.period_us) in
      t.replies <- v16 :: t.replies;
      let rbit = t.bit *. 4. /. 5. in
      let t0 = fin + t.reply_delay in
      t.sending <- List.mapi (reply_levels v16) ~f:(fun i l -> t0 + Float.iround_nearest_exn (Float.of_int i *. rbit), l);
      t.esc_until <- t0 + Float.iround_nearest_exn (21. *. rbit)))
;;

(* [oe], [out]: the chip's drive of the line. Returns the line. *)
let step t ~cycle ~oe ~out =
  (* the ESC's own drive *)
  let rec next () =
    match t.sending with
    | (from, l) :: rest when cycle >= from ->
      t.esc_drives <- true;
      t.sending <- rest;
      ignore l;
      (match rest with
       | (f2, _) :: _ when cycle >= f2 -> next ()
       | _ -> Some l)
    | _ -> None
  in
  let esc_level =
    match next () with
    | Some l -> Some l
    | None ->
      if t.esc_drives && cycle < t.esc_until
      then Some t.line
      else (
        t.esc_drives <- false;
        None)
  in
  (match esc_level with
   | Some _ when oe = 1 -> error t cycle "the controller drove the line while the ESC was replying"
   | _ -> ());
  let line = match esc_level with Some l -> l | None -> if oe = 1 then out else 1 in
  (* the controller's frames: only while the ESC is not replying *)
  if Option.is_none esc_level
  then (
    (match t.line, line with
     | 1, 0 ->
       if (not (List.is_empty t.falls)) && Float.(of_int Int.(cycle - List.hd_exn t.falls) > 3. *. t.bit) then end_frame t cycle;
       t.falls <- cycle :: t.falls
     | 0, 1 ->
       (match t.falls with
        | f :: _ ->
          let low = cycle - f in
          let b = if Float.(of_int low > t.bit /. 2.) then 1 else 0 in
          if b = 1 then t.low1 <- add t.low1 low else t.low0 <- add t.low0 low;
          t.lows <- (low, b) :: t.lows;
          t.last_rise <- cycle
        | [] -> ())
     | _ -> ());
    (* a frame ends when no bit follows within three bit times *)
    if line = 1 && (not (List.is_empty t.falls)) && Float.(of_int Int.(cycle - List.hd_exn t.falls) > 3. *. t.bit)
    then end_frame t cycle);
  t.line <- line;
  line
;;

let frames t = List.rev t.frames
let replies t = List.rev t.replies
let errors t = List.rev t.errors
