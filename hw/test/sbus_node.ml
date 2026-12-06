(* A device reading SBUS, written from public documents. Futaba publishes no frame
   specification ("S.BUS Futaba Serial Protocol (Please ask us for more information.)", its LJ9DA
   servo manual), so the frame comes from open-source flight software that reads it (PX4,
   ArduPilot, Betaflight), the Bolder Flight Systems library's documentation and sigrok's
   decoder documentation, and one FrSky receiver manual.

   - The line: "inverted serial logic with a baud rate of 100000, 8 data bits, even parity, and 2
     stop bits" (Bolder Flight); "inverted (high voltage level is logic low)" (sigrok). So the line
     idles low and a start bit is high. Bits are read at the middle of each bit time, as a UART
     does; no source gives a tolerance, so this model reports how far the line's edges are from
     the 10 us grid of each byte, and flags a parity error, a missing stop bit, or a next start bit
     before the second stop bit has ended.
   - The frame: "25 bytes long": "Byte[0]: SBUS header, 0x0F", "Byte[1 -22]: 16 servo channels,
     11 bits each", byte 23 with "Bit 0: channel 17", "Bit 1: channel 18", "Bit 2: frame lost",
     "Bit 3: failsafe activated" (Bolder Flight; PX4, ArduPilot and Betaflight agree), "Upper
     nibble always 0", "Footer byte, always 0x00" (sigrok). The channels are packed least
     significant bit first, channel 1 in the low bits of byte 1 (PX4's decoder table and transmit
     code).
   - Framing: "The S.BUS protocol doesn't provide reliable framing, so we detect frame boundaries
     by the inter-frame delay" (PX4). The readers' rules differ, so this model holds a frame to all
     of them: no gap inside a frame longer than Betaflight's "~600us" (its comment: "Bytes within
     a frame arrive about one byte period apart (~120us at 100k baud)"), and more than 3 ms of idle
     line before each frame ("if an interval of more than 3ms passes between calls, the first
     byte we read will be the first byte of a frame", PX4; ArduPilot wants 2 ms).
   - The interval between frames: "The minimum frame spacing is 7ms" (PX4); the sources give 6,
     7, 9, 10, 11, 14 and 20 ms as what receivers do. Flagged below 7 ms, otherwise reported. *)
open! Core

let bit_t = 500 (* cycles in 10 us *)

type frame =
  { start : int
  ; bytes : int list
  }

type t =
  { inverted : bool
  ; mutable level : int (* the logical level last seen: 1 = idle *)
  ; mutable byte_start : int option
  ; mutable samples : int list (* this byte's bits so far, newest first *)
  ; mutable last_end : int (* the cycle the last byte's second stop bit ended *)
  ; mutable cur : int list (* this frame's bytes, newest first *)
  ; mutable cur_start : int
  ; mutable frames : frame list
  ; mutable max_edge_off : int (* the farthest an edge inside a byte was from the bit grid, cycles *)
  ; mutable gaps_inside : int list (* idle between bytes inside frames, cycles, distinct *)
  ; mutable gaps_between : int list (* idle before each frame, cycles *)
  ; mutable errors : string list
  }

let create ?(inverted = true) () =
  { inverted
  ; level = 1
  ; byte_start = None
  ; samples = []
  ; last_end = -1_000_000_000
  ; cur = []
  ; cur_start = 0
  ; frames = []
  ; max_edge_off = 0
  ; gaps_inside = []
  ; gaps_between = []
  ; errors = []
  }
;;

let error t cycle fmt = ksprintf (fun s -> t.errors <- sprintf "cycle %d: %s" cycle s :: t.errors) fmt
let us c = Float.of_int c /. 50.

let end_frame t =
  match List.rev t.cur with
  | [] -> ()
  | bytes ->
    let n = List.length bytes in
    if n <> 25 then error t t.cur_start "a frame of %d bytes (25)" n
    else (
      if List.nth_exn bytes 0 <> 0x0F then error t t.cur_start "header %02x (0F)" (List.nth_exn bytes 0);
      if List.nth_exn bytes 23 land 0xF0 <> 0 then error t t.cur_start "flags byte %02x: upper nibble not 0" (List.nth_exn bytes 23);
      if List.nth_exn bytes 24 <> 0x00 then error t t.cur_start "end byte %02x (00)" (List.nth_exn bytes 24));
    (match t.frames with
     | prev :: _ when t.cur_start - prev.start < 7 * 50_000 ->
       error t t.cur_start "frames %.0f us apart (at least 7 ms)" (us (t.cur_start - prev.start))
     | _ -> ());
    t.frames <- { start = t.cur_start; bytes } :: t.frames;
    t.cur <- []
;;

let end_byte t cycle start =
  let bits = List.rev t.samples in
  let bit k = List.nth_exn bits k in
  let v = List.foldi (List.sub bits ~pos:1 ~len:8) ~init:0 ~f:(fun i v b -> v lor (b lsl i)) in
  if bit 0 <> 0 then error t cycle "a start bit not there at its middle";
  if (Int.popcount v + bit 9) land 1 <> 0 then error t cycle "parity wrong after %02x" v;
  if bit 10 <> 1 || bit 11 <> 1 then error t cycle "a stop bit missing after %02x" v;
  (* inside a frame, or the first byte of the next one *)
  let gap = start - t.last_end in
  if List.is_empty t.cur
  then (
    if gap < 3 * 50_000 && t.last_end > 0 then error t start "only %.0f us of idle line before a frame (more than 3 ms)" (us gap);
    if t.last_end > 0 then t.gaps_between <- gap :: t.gaps_between;
    t.cur_start <- start)
  else (
    if not (List.mem t.gaps_inside gap ~equal:Int.equal) then t.gaps_inside <- gap :: t.gaps_inside;
    if gap > 30_000 then error t start "a gap of %.0f us inside a frame (600 at most)" (us gap));
  t.cur <- v :: t.cur;
  t.last_end <- start + (12 * bit_t);
  if List.length t.cur = 25 then end_frame t
;;

(* [line]: the pin as it is on the wire *)
let step t ~cycle ~line =
  let l = if t.inverted then 1 - line else line in
  (match t.byte_start with
   | None ->
     if t.level = 1 && l = 0
     then (
       if cycle < t.last_end then error t cycle "a start bit %.1f us before the second stop bit ended" (us (t.last_end - cycle));
       (* a gap of more than 3 ms ends a short frame *)
       if (not (List.is_empty t.cur)) && cycle - t.last_end > 3 * 50_000 then end_frame t;
       t.byte_start <- Some cycle;
       t.samples <- [])
   | Some s ->
     if l <> t.level
     then (
       let off = (cycle - s) mod bit_t in
       let off = Int.min off (bit_t - off) in
       if off > t.max_edge_off then t.max_edge_off <- off);
     if (cycle - s) mod bit_t = bit_t / 2 then t.samples <- l :: t.samples;
     if List.length t.samples = 12
     then (
       end_byte t cycle s;
       t.byte_start <- None));
  t.level <- l
;;

let frames t = List.rev t.frames
let errors t = List.rev t.errors

(* the 16 channels and the flags byte of a frame *)
let channels f =
  let b = Array.of_list f.bytes in
  List.init 16 ~f:(fun ch ->
    List.fold (List.init 11 ~f:Fn.id) ~init:0 ~f:(fun v i ->
      let k = (ch * 11) + i in
      v lor (((b.(1 + (k / 8)) lsr (k mod 8)) land 1) lsl i)))
;;

let flags f = List.nth_exn f.bytes 23
