(* A Dreamcast controller on the Maple bus, written from public documents (Sega published no
   specification): Sega's patent US 6,324,603, the sigrok project's maple_bus decoder, and
   community documentation (three reverse-engineering pages, a dreamcast.wiki article, two
   builders' notes). Sega's own internal documents, copied by third parties, are not used.

   - The lines: SDCKA and SDCKB, "pulled HIGH through weak pullup resistors"; "Only one connected
     component on the bus may communicate at a time" (the wiki). Here a line is low if anyone
     drives it low, high if anyone drives it high, and pulled up otherwise; this model flags the
     host and the controller driving at the same time.
   - Bits: "the two wires take turn in representing data and clock"; "a negative flank on any of
     the pins will always mean a valid bit on the other pin"; "the first bit sent is the most
     signigicant one"; "Line A acts as clock and B acts as data for the first bit". Read as the
     sigrok decoder reads it: an SDCKA fall takes SDCKB's level when both have clocked the same
     number of bits of the byte, an SDCKB fall takes SDCKA's when SDCKA has clocked one more.
   - Start: "four negative edges of data line SDCKB whilst the data line SDCKA is at level L"
     (the patent); end: "two negative edges of data line SDCKA whilst the data line SDCKB is at
     level L" (the patent), read as the decoder does, then both lines high.
   - Timing the host must keep: "the minimum amount of time between an edge ... of one line and
     an edge of the other is about 125 nanoseconds. The minimum amount of time between edges on
     the same line is about 225 nanoseconds" (the wiki); checked with those numbers.
   - The frame: "the order of the four bytes is reversed, so the byte sent first is actually the
     last of the four bytes"; on the wire the header is the number of payload words, the sender,
     the recipient and the command (the wiki, the decoder); then the payload; then a checksum, "a
     bytewise XOR of all the bytes of the packet sent".
   - The controller (port A, address 20h; the host is 00h): "Most peripheral devices won't
     respond to any other command until device info is requested", so it answers nothing before
     a device info request (01h). 01h: device info (05h), 28 words: the function code word
     0x00000001 (controller), a function definition word, then strings. 09h (get condition) with
     the controller function code: data transfer (08h), the function code and two words, in the
     wiki's transmission order: left trigger, right trigger, buttons Z Y X D and the second pad,
     buttons C B A Start and the pad; then the right stick's two axes and the left stick's two.
     "All button bits are 0 when pressed". Another function code: 0FEh; another command: 0FDh.
     A frame for another address, or with a wrong checksum, gets no answer.
   - It answers [reply_us] after the host's end pattern (56 us, the faster of the two delays a
     builder measured; the other was 159 us), sending each bit in three phases of [phase_ns] (the
     wiki: peripherals "about 250 nanoseconds per phase"), with the same start and end patterns. *)
open! Core

type pad =
  { mutable buttons : int (* C3's bitfield: bit 0 C, 1 B, 2 A, 3 Start, 4-7 pad, 8 Z, 9 Y, 10 X, 11 D, 12-15 pad 2; 1 = pressed *)
  ; mutable ltrig : int
  ; mutable rtrig : int
  ; mutable lx : int
  ; mutable ly : int
  ; mutable rx : int
  ; mutable ry : int
  }

type rx_state =
  | Idle
  | Start of int (* SDCKB falls counted with SDCKA low *)
  | Data of { mutable ca : int; mutable cb : int; mutable bits : int list; mutable bytes : int list; mutable initial : bool }
  | End_wait of int list (* the frame's bytes, waiting for both lines high *)

type t =
  { reply_delay : int
  ; phase : int
  ; pad : pad
  ; mutable a : int
  ; mutable b : int
  ; mutable st : rx_state
  ; mutable ready : bool (* a device info request has been seen *)
  ; mutable sends : (int * int * int) list (* (cycle, line 0 = A or 1 = B, level) *)
  ; mutable drive_a : int option
  ; mutable drive_b : int option
  ; mutable last_edge : int array (* per line *)
  ; mutable last_any : int * int (* (cycle, line) of the last edge from the host *)
  ; mutable min_other : int
  ; mutable min_same : int
  ; mutable frames : int list list (* host frames, wire bytes, newest first *)
  ; mutable replies : int list list
  ; mutable bus : int list list (* every frame on the bus, host's and controller's, wire bytes, newest first *)
  ; mutable errors : string list
  }

let create ?(reply_us = 56.) ?(phase_ns = 250) pad =
  { reply_delay = Float.iround_nearest_exn (reply_us *. 50.)
  ; phase = Int.max 1 (phase_ns / 20)
  ; pad
  ; a = 1
  ; b = 1
  ; st = Idle
  ; ready = false
  ; sends = []
  ; drive_a = None
  ; drive_b = None
  ; last_edge = [| -1_000_000; -1_000_000 |]
  ; last_any = -1_000_000, 0
  ; min_other = Int.max_value
  ; min_same = Int.max_value
  ; frames = []
  ; replies = []
  ; bus = []
  ; errors = []
  }
;;

let error t cycle fmt = ksprintf (fun s -> t.errors <- sprintf "cycle %d: %s" cycle s :: t.errors) fmt
let xor_all l = List.fold l ~init:0 ~f:( lxor )

(* a word as the wire carries it: the four bytes reversed, so its least significant byte first *)
let wire_word w = [ w land 0xFF; (w lsr 8) land 0xFF; (w lsr 16) land 0xFF; (w lsr 24) land 0xFF ]

(* the bytes of a whole frame on the wire, checksum included *)
let frame_bytes ~cmd ~dst ~src words =
  let b = [ List.length words; src; dst; cmd ] @ List.concat_map words ~f:wire_word in
  b @ [ xor_all b ]
;;

let ascii s n =
  let s = String.pad_right (String.prefix s n) ~len:n ~char:' ' in
  List.init (n / 4) ~f:(fun k -> List.foldi (List.init 4 ~f:(fun i -> Char.to_int s.[(k * 4) + i])) ~init:0 ~f:(fun i v c -> v lor (c lsl (8 * (3 - i)))))
;;

(* the device info payload, 28 words *)
let device_info =
  let funcdef = 0x000F06FE (* A B Start, the pad, X Y, both triggers, both stick axes *) in
  (* word 4: region, direction, then the name *)
  let name = "Dreamcast Controller" in
  let rest = ascii (String.drop_prefix name 2) 28 in
  [ 0x00000001; funcdef; 0; 0; (0xFF lsl 24) lor (0 lsl 16) lor (Char.to_int name.[0] lsl 8) lor Char.to_int name.[1] ]
  @ rest @ ascii "Produced By or Under License From SEGA ENTERPRISES,LTD." 60 @ [ (0x01AE lsl 16) lor 0x01F4 ]
;;

(* the get condition reply's two words, in the order the wire sends their bytes *)
let condition p =
  let rel = lnot p.buttons land 0xFFFF in
  let w1 = [ p.ltrig; p.rtrig; (rel lsr 8) land 0xFF; rel land 0xFF ] in
  let w2 = [ p.ry; p.rx; p.ly; p.lx ] in
  let word l = List.foldi l ~init:0 ~f:(fun i v x -> v lor (x lsl (8 * i))) in
  [ word w1; word w2 ]
;;

(* the line levels of a frame from the controller, from [at], [phase] cycles a step *)
let schedule t at bytes =
  let ev = ref [] and c = ref at in
  let put line lvl = ev := (!c, line, lvl) :: !ev in
  let stepc () = c := !c + t.phase in
  (* start: A low, B low-high four times, A high, B low *)
  put 0 1; put 1 1; stepc ();
  put 0 0; stepc ();
  for _ = 1 to 4 do
    put 1 0; stepc ();
    put 1 1; stepc ()
  done;
  put 0 1; stepc ();
  put 1 0; stepc ();
  let bits = List.concat_map bytes ~f:(fun v -> List.init 8 ~f:(fun i -> (v lsr (7 - i)) land 1)) in
  List.iteri bits ~f:(fun k bit ->
    let clk = if k % 2 = 0 then 0 else 1 in
    let dat = 1 - clk in
    put clk 1; stepc ();
    put dat bit; stepc ();
    put clk 0; stepc ());
  (* end: A high, B high then low, A low-high twice, B high *)
  put 0 1; stepc ();
  put 1 1; stepc ();
  put 1 0; stepc ();
  for _ = 1 to 2 do
    put 0 0; stepc ();
    put 0 1; stepc ()
  done;
  put 1 1; stepc ();
  t.sends <- List.rev !ev @ [ !c, -1, 0 ] (* -1: let go of both lines *)
;;

let answer t cycle bytes =
  let n = List.length bytes in
  if n < 5 || n <> (4 * (List.hd_exn bytes + 1)) + 1
  then error t cycle "a frame of %d bytes" n
  else if xor_all (List.drop_last_exn bytes) <> List.last_exn bytes
  then error t cycle "a frame with a wrong checksum"
  else (
    let size = List.nth_exn bytes 0
    and src = List.nth_exn bytes 1
    and dst = List.nth_exn bytes 2
    and cmd = List.nth_exn bytes 3 in
    let payload =
      List.init size ~f:(fun k -> List.foldi (List.sub bytes ~pos:(4 + (4 * k)) ~len:4) ~init:0 ~f:(fun i v x -> v lor (x lsl (8 * i))))
    in
    let reply cmd words = Some (frame_bytes ~cmd ~dst:src ~src:0x20 words) in
    let r =
      if dst <> 0x20
      then None
      else (
        match cmd, payload with
        | 0x01, _ ->
          t.ready <- true;
          reply 0x05 device_info
        | _ when not t.ready -> None
        | 0x09, [ 0x00000001 ] -> reply 0x08 (0x00000001 :: condition t.pad)
        | 0x09, _ -> reply 0xFE []
        | _ -> reply 0xFD [])
    in
    Option.iter r ~f:(fun b ->
      t.replies <- b :: t.replies;
      t.bus <- b :: t.bus;
      schedule t (cycle + t.reply_delay) b))
;;

(* the receiver, on an edge of the host's: [line] 0 = A, 1 = B, [fall] *)
let host_edge t cycle line ~fall =
  (match t.st, line, fall with
  | Idle, 1, true when t.a = 0 -> t.st <- Start 1
  | Start n, 1, true when t.a = 0 -> t.st <- Start (n + 1)
  | Start n, 0, false ->
    (* A rises: the pattern ends *)
    if n = 4 && t.b = 1
    then t.st <- Data { ca = 0; cb = 0; bits = []; bytes = []; initial = true }
    else (
      if n = 14 then (t.ready <- false) (* a reset *) else error t cycle "a start pattern of %d SDCKB pulses" n;
      t.st <- Idle)
  | Data d, 0, true ->
    if d.ca = d.cb
    then (
      d.bits <- t.b :: d.bits;
      d.ca <- d.ca + 1)
    else if d.ca = 1 && d.cb = 0 && [%equal: int list] d.bits [ 0 ] && t.b = 0
    then t.st <- End_wait (List.rev d.bytes)
    else (
      error t cycle "an SDCKA fall out of turn";
      t.st <- Idle)
  | Data d, 1, true ->
    if d.ca = d.cb + 1
    then (
      d.bits <- t.a :: d.bits;
      d.cb <- d.cb + 1)
    else if d.ca = 0 && d.cb = 0 && t.a = 1 && d.initial
    then (* an SDCKB fall with SDCKA high before a byte's first bit: the decoder lets one pass *)
      d.initial <- false
    else (
      error t cycle "an SDCKB fall out of turn";
      t.st <- Idle)
  | _ -> ());
  (match t.st with
   | Data d when List.length d.bits = 8 ->
     d.bytes <- List.fold (List.rev d.bits) ~init:0 ~f:(fun v x -> (v lsl 1) lor x) :: d.bytes;
     d.bits <- [];
     d.ca <- 0;
     d.cb <- 0;
     d.initial <- true
   | _ -> ())
;;

(* the host's drive of each line: [None] lets go *)
let step t ~cycle ~host_a ~host_b =
  (* the controller's own drive *)
  let rec apply () =
    match t.sends with
    | (c, line, lvl) :: rest when cycle >= c ->
      t.sends <- rest;
      if line = -1
      then (
        t.drive_a <- None;
        t.drive_b <- None)
      else if line = 0
      then t.drive_a <- Some lvl
      else t.drive_b <- Some lvl;
      apply ()
    | _ -> ()
  in
  apply ();
  let both name h d =
    match h, d with
    | Some _, Some _ ->
      error t cycle "the host drove %s while the controller was driving it" name;
      Option.value_exn h land Option.value_exn d
    | Some v, None | None, Some v -> v
    | None, None -> 1
  in
  let a = both "SDCKA" host_a t.drive_a
  and b = both "SDCKB" host_b t.drive_b in
  let controller_on = Option.is_some t.drive_a || Option.is_some t.drive_b in
  List.iter [ 0, t.a, a; 1, t.b, b ] ~f:(fun (line, before, now) ->
    if before <> now && not controller_on
    then (
      (* the host's edges: spacing *)
      let same = cycle - t.last_edge.(line) in
      let lc, ll = t.last_any in
      if same < t.min_same then t.min_same <- same;
      if ll <> line && cycle - lc < t.min_other then t.min_other <- cycle - lc;
      if (match t.st with Data _ -> true | _ -> false) && same * 20 < 225
      then error t cycle "two edges on %s %d ns apart (about 225 at least)" (if line = 0 then "SDCKA" else "SDCKB") (same * 20);
      if (match t.st with Data _ -> true | _ -> false) && ll <> line && (cycle - lc) * 20 < 125
      then error t cycle "edges on the two lines %d ns apart (about 125 at least)" ((cycle - lc) * 20);
      t.last_edge.(line) <- cycle;
      t.last_any <- cycle, line));
  (* the receiver sees the new levels; take A first, then B *)
  if not controller_on
  then (
    if a <> t.a
    then (
      let old = t.a in
      t.a <- a;
      host_edge t cycle 0 ~fall:(old = 1 && a = 0));
    if b <> t.b
    then (
      let old = t.b in
      t.b <- b;
      host_edge t cycle 1 ~fall:(old = 1 && b = 0));
    match t.st with
    | End_wait bytes when t.a = 1 && t.b = 1 ->
      t.frames <- bytes :: t.frames;
      t.bus <- bytes :: t.bus;
      t.st <- Idle;
      answer t cycle bytes
    | _ -> ())
  else (
    t.a <- a;
    t.b <- b);
  a, b
;;

let frames t = List.rev t.frames
let replies t = List.rev t.replies
let errors t = List.rev t.errors
