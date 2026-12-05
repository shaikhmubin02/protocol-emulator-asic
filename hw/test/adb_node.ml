(* The other end for adb.s: devices on the Apple Desktop Bus, a keyboard and a mouse, written from
   Apple's Guide to the Macintosh Family Hardware (2nd edition, 1990), chapter 8, not from the
   firmware.
   - Table 8-1: one open-collector line, pulled up; the computer and the devices pull it low.
   - p. 319, Table 8-14: a bit is a cell of 100 us (the computer's to +-3%, a device's to +-30%)
     that starts with a falling edge; a 0 is low for 65 us, a 1 for 35 us ("65% of bit-cell time
     +-5%": I take +-5% of the low time, the stricter reading). Attention is
     low for 800 us (+-3%), Sync high for 65 us (+-3%, the computer's); the first command bit
     "follows immediately after the falling edge of the Sync signal" (p. 317). The computer's stop
     bit is low for 70 us (+-3%). From a stop bit to the start bit of a data packet: 140 to 260 us.
   - p. 313: a command is Attention, Sync, one command byte, one stop bit; a data packet a start
     bit, 2 to 8 bytes and a stop bit; p. 319: a stop bit is a 0. The Guide does not give the
     start bit's value; I take it to be a 1 (Figure 8-13 draws it with a short low, but the figure
     is not to scale: it draws the stop bit, a 0, the same way). Figure 8-13 draws the command
     byte most significant bit first: the 4-bit address, the 2-bit command (Talk 11, Listen 10,
     Flush 01), the 2-bit register (Table 8-13); SendReset is 0000 in bits 3 to 0.
   - p. 316: to a Talk the addressed device answers with data, or not at all if it has none; to a
     Listen the computer sends the data packet.
   - p. 318: a device that needs service holds the line low during the stop bit of any command,
     lengthening it by 140 us or more, until a Talk to it serves it. These devices hold it 300
     us more, the nominal time of Table 8-14 (and Technote HW01); p. 325 says 140 to 260 us.
   - p. 317, 320: the line low for 3.0 ms or more is a Global Reset.
   - Register 3 (Table 8-15): bit 14 exceptional event (1 if not used), bit 13 Service Request
     enable, bits 11 to 8 the address, bits 7 to 0 the handler ID. A Listen to register 3 with a
     handler ID other than the reserved $00, $FD, $FE, $FF sets the address, the enable bit and the
     handler; with $00 only the address and the enable bit; with $FE only the address (Table 8-17
     says: if no collision was detected, and here there is none). Default addresses: keyboards 2,
     mice 3 (Technote HW01).
   - Keyboard register 0 (Table 8-7): two key transitions, bit 15 and bit 7 the key up flags (0 =
     down), bits 14 to 8 and 6 to 0 the key codes. Mouse register 0 (Table 8-4): bit 15 the button
     (0 = down), bits 14 to 8 the Y move, bit 7 always 1, bits 6 to 0 the X move.
   The devices check what the computer drives against the computer's column of Table 8-14, and
   that it lets go of the line while a device sends. Their own times: an answer 200 us after the
   stop bit, cells of 100 us, service requests 300 us long. My choices where the Guide gives
   none: Service Requests enabled at power-on; no address resolution (a Talk to register 3 gives
   the real address); a data packet from the computer is over when no cell starts within 150 us
   of the last one, longer than the 103 us a computer's cell may last. *)
open! Core

type kind =
  | Keyboard
  | Mouse
[@@deriving sexp_of]

type device =
  { kind : kind
  ; default_address : int
  ; mutable address : int
  ; mutable handler : int
  ; mutable srq_enabled : bool
  ; mutable reg0 : int list list (* packets of register 0 still to send, oldest first *)
  }

type phase =
  | Idle
  | Sync of int (* Attention ended here *)
  | Bits of int * int list (* the cell started here; bits so far, newest first *)
  | Stop of int (* the stop bit fell here *)
  | Wait_packet of int (* the stop bit ended here; the computer's data packet comes *)
  | Packet of int * int list (* the computer's data packet: cell start, bits so far *)

type t =
  { us : float (* cycles a microsecond *)
  ; devices : device list
  ; mutable phase : phase
  ; mutable host : int (* what the computer drives: 0 pulls low, 1 lets go *)
  ; mutable low_since : int
  ; mutable listener : (device * int) option (* a Listen's device and register *)
  ; mutable after : (int * int) option (* the stop bit of this command ends on the line here *)
  ; mutable out : (int * int) list (* an answer's changes to come: at, value *)
  ; mutable answer_level : int
  ; mutable device_out : int
  ; mutable srq_until : int option
  ; mutable answering : bool
  ; mutable commands : int list (* newest first *)
  ; mutable answers : (int * int list) list (* address, bytes; newest first *)
  ; mutable listened : (int * int list) list
  ; mutable srqs : int (* service requests sent *)
  ; mutable resets : int
  ; mutable errors : string list
  ; mutable cells : float list (* the computer's bit cells, us *)
  ; mutable lows0 : float list
  ; mutable lows1 : float list
  ; mutable attentions : float list
  ; mutable syncs : float list
  ; mutable stops : float list
  ; mutable tlts : float list (* the computer's stop bit to its data packet *)
  }

let keyboard ?(keys = []) () =
  { kind = Keyboard; default_address = 2; address = 2; handler = 1; srq_enabled = true; reg0 = keys }
;;

let mouse ?(moves = []) () =
  { kind = Mouse; default_address = 3; address = 3; handler = 1; srq_enabled = true; reg0 = moves }
;;

let create ~us devices =
  { us
  ; devices
  ; phase = Idle
  ; host = 1
  ; low_since = 0
  ; listener = None
  ; after = None
  ; out = []
  ; answer_level = 1
  ; device_out = 1
  ; srq_until = None
  ; answering = false
  ; commands = []
  ; answers = []
  ; listened = []
  ; srqs = 0
  ; resets = 0
  ; errors = []
  ; cells = []
  ; lows0 = []
  ; lows1 = []
  ; attentions = []
  ; syncs = []
  ; stops = []
  ; tlts = []
  }
;;

let line t = t.host land t.device_out
let err t c s = t.errors <- sprintf "cycle %d: %s" c s :: t.errors
let us_of t cycles = Float.of_int cycles /. t.us
let cyc t us = Float.iround_nearest_exn (us *. t.us)
let within v nominal pct = Float.(abs (v - nominal) <= nominal * pct / 100.)

(* a device's data packet from [at]: start bit, the bytes MSB first, stop bit *)
let send t ~at bytes =
  let bits = (1 :: List.concat_map bytes ~f:(fun b -> List.init 8 ~f:(fun k -> (b lsr (7 - k)) land 1))) @ [ 0 ] in
  t.out
  <- List.concat_mapi bits ~f:(fun k b ->
       let s = at + cyc t (100. *. Float.of_int k) in
       [ s, 0; s + cyc t (if b = 1 then 35. else 65.), 1 ]);
  t.answer_level <- 1;
  t.answering <- true
;;

let reg3 d = [ 0x40 lor (if d.srq_enabled then 0x20 else 0) lor d.address; d.handler ]

(* the command byte is complete: the stop bit fell at [c] *)
let command t c cmd =
  t.commands <- cmd :: t.commands;
  let addr = cmd lsr 4
  and code = (cmd lsr 2) land 3
  and reg = cmd land 3 in
  let target = List.find t.devices ~f:(fun d -> d.address = addr) in
  (* service requests: every device with data, but the one this Talk to register 0 serves *)
  let served = Option.filter target ~f:(fun _ -> code = 3 && reg = 0) in
  if List.exists t.devices ~f:(fun d ->
       d.srq_enabled && (not (List.is_empty d.reg0))
       && not (Option.value_map served ~default:false ~f:(fun s -> phys_equal s d)))
  then (
    t.srq_until <- Some (c + cyc t (70. +. 300.));
    t.srqs <- t.srqs + 1)
;;

(* the transaction after the stop bit, which ended (on the line) at [c] *)
let after_stop t c cmd =
    let addr = cmd lsr 4
    and code = (cmd lsr 2) land 3
    and reg = cmd land 3 in
    let target = List.find t.devices ~f:(fun d -> d.address = addr) in
    if cmd land 0x0F = 0
    then List.iter t.devices ~f:(fun d -> d.reg0 <- [])
    else (
      match code, target with
      | 3, Some d ->
        let data =
          if reg = 3
          then Some (reg3 d)
          else if reg = 0
          then (
            match d.reg0 with
            | p :: rest ->
              d.reg0 <- rest;
              Some p
            | [] -> None)
          else None
        in
        Option.iter data ~f:(fun bytes ->
          t.answers <- (addr, bytes) :: t.answers;
          send t ~at:(c + cyc t 200.) bytes)
      | 2, Some d ->
        t.listener <- Some (d, reg);
        t.phase <- Wait_packet c
      | 1, Some d -> d.reg0 <- []
      | _ -> ())
;;

let listen t c bits =
  (* a start bit (1), whole bytes, a stop bit (0) *)
  let n = List.length bits in
  if n < 2 || (n - 2) mod 8 <> 0 || List.hd_exn bits <> 1 || List.last_exn bits <> 0
  then err t c "a data packet from the computer that is not a start bit, bytes and a stop bit"
  else (
    let bytes =
      List.chunks_of (List.sub bits ~pos:1 ~len:(n - 2)) ~length:8
      |> List.map ~f:(List.fold ~init:0 ~f:(fun acc b -> (acc lsl 1) lor b))
    in
    Option.iter t.listener ~f:(fun (d, reg) ->
      t.listened <- (d.address, bytes) :: t.listened;
      match reg, bytes with
      | 3, [ hi; lo ] ->
        if lo = 0xFE
        then d.address <- hi land 0x0F
        else if lo <> 0xFD && lo <> 0xFF
        then (
          d.address <- hi land 0x0F;
          d.srq_enabled <- hi land 0x20 <> 0;
          if lo <> 0 then d.handler <- lo)
      | _ -> ()));
  t.listener <- None;
  t.phase <- Idle
;;

(* a falling edge of the computer's signal ends a cell of its bits: check it *)
let cell_end t c start =
  let cell = us_of t (c - start) in
  t.cells <- cell :: t.cells;
  if not (within cell 100. 3.) then err t c (sprintf "a bit cell of %.1f us" cell)
;;

let bit_of t c ~fell =
  let low = us_of t (c - fell) in
  if Float.(low < 50.)
  then (
    t.lows1 <- low :: t.lows1;
    if not (within low 35. 5.) then err t c (sprintf "a 1 low for %.1f us" low);
    1)
  else (
    t.lows0 <- low :: t.lows0;
    if not (within low 65. 5.) then err t c (sprintf "a 0 low for %.1f us" low);
    0)
;;

(* one cycle: what the computer drives now *)
let step t ~cycle:c ~host =
  let fell = t.host = 1 && host = 0
  and rose = t.host = 0 && host = 1 in
  t.host <- host;
  if t.answering && host = 0 then err t c "the computer pulls the line while a device sends";
  if fell then t.low_since <- c;
  (match t.phase with
   | Idle ->
     if rose
     then (
       let low = us_of t (c - t.low_since) in
       if Float.(low >= 3000.)
       then (
         t.resets <- t.resets + 1;
         List.iter t.devices ~f:(fun d ->
           d.address <- d.default_address;
           d.srq_enabled <- true))
       else if within low 800. 3.
       then (
         t.attentions <- low :: t.attentions;
         t.phase <- Sync c)
       else err t c (sprintf "a low of %.1f us: neither Attention nor a reset" low))
   | Sync since ->
     if fell
     then (
       let s = us_of t (c - since) in
       t.syncs <- s :: t.syncs;
       if not (within s 65. 3.) then err t c (sprintf "Sync high for %.1f us" s);
       t.phase <- Bits (c, []))
   | Bits (start, bits) ->
     if rose
     then t.phase <- Bits (start, bit_of t c ~fell:start :: bits)
     else if fell
     then (
       cell_end t c start;
       if List.length bits = 8
       then (
         let cmd = List.fold (List.rev bits) ~init:0 ~f:(fun acc b -> (acc lsl 1) lor b) in
         command t c cmd;
         t.phase <- Stop c;
         t.after <- Some (0, cmd))
       else t.phase <- Bits (c, bits))
   | Stop since ->
     if rose
     then (
       let s = us_of t (c - since) in
       t.stops <- s :: t.stops;
       if not (within s 70. 3.) then err t c (sprintf "a stop bit low for %.1f us" s);
       t.phase <- Idle;
       (* the stop bit ends on the line now, or when a service request lets go *)
       Option.iter t.after ~f:(fun (_, cmd) ->
         t.after <- Some (Option.value_map t.srq_until ~default:c ~f:(Int.max c), cmd)))
   | Wait_packet since ->
     if fell
     then (
       let tlt = us_of t (c - since) in
       t.tlts <- tlt :: t.tlts;
       if Float.(tlt < 140. || tlt > 260.) then err t c (sprintf "a data packet %.1f us after the stop bit" tlt);
       t.phase <- Packet (c, []))
   | Packet (start, bits) ->
     if rose
     then t.phase <- Packet (start, bit_of t c ~fell:start :: bits)
     else if fell
     then (
       cell_end t c start;
       t.phase <- Packet (c, bits))
     else if host = 1 && List.length bits >= 2 && c - start > cyc t 150.
     then (* no cell after the stop bit: the packet is over *) listen t c (List.rev bits));
  (* the transaction goes on once the stop bit is over on the line *)
  (match t.after with
   | Some (at, cmd) when at > 0 && c >= at ->
     t.after <- None;
     after_stop t at cmd
   | _ -> ());
  (* the devices' output: a service request, or an answer *)
  let srq =
    match t.srq_until with
    | Some u when c < u -> true
    | Some _ ->
      t.srq_until <- None;
      false
    | None -> false
  in
  (match t.out with
   | (at, v) :: rest when c >= at ->
     t.answer_level <- v;
     t.out <- rest;
     if List.is_empty rest then t.answering <- false
   | _ -> ());
  t.device_out <- (if srq then 0 else if t.answering then t.answer_level else 1)
;;
