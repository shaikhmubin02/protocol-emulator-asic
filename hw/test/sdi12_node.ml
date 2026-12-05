(* The other end for sdi12.s: an SDI-12 sensor, written from "SDI-12: A Serial-Digital Interface
   Standard for Microprocessor-Based Sensors", version 1.4 (SDI-12 Support Group, February 2023),
   not from the firmware.
   - 3.1: one data line, negative logic: marking (binary 1) is the low voltage, spacing (binary 0)
     the high one. Here the line is its voltage: 0 is marking, 1 spacing. 3.1.2: each sensor has
     a resistance to ground on the line, so a line nobody drives is marking.
   - 4.1: 1200 baud; 1 start bit, 7 data bits least significant first, even parity, 1 stop bit.
   - 4.0, 7.0: a break is spacing for at least 12 ms; a sensor does not take spacing shorter than
     6.5 ms for a break and always takes one longer than 12 ms; after a break it must see 8.33 ms
     of marking before it looks for an address.
   - 7.0: at most 1.66 ms of marking between the characters of a command or a response (no
     tolerance); after a command's last character the data recorder lets go of the line within
     7.5 ms of the end of its stop bit (+0.40 ms); the addressed sensor holds the line marking for
     8.33 ms (-0.40 ms) and starts its response within 15 ms of that stop bit (+0.40 ms).
   - 7.0, 7.1: a sensor goes back to standby after 100 ms of marking, and only a break wakes it; a
     recorder sends a break before a command after 87 ms of marking (a D0 within 87 ms of a
     service request needs none).
   - 4.4: a! -> a<CR><LF>; ?! -> a<CR><LF> whatever the address; aI! -> allccccccccmmmmmmvvv<CR><LF>
     (ll the version, 14; an 8-character vendor, a 6-character model, a 3-character version);
     aM! -> atttn<CR><LF> (ttt seconds until the data are ready, n values), then, as ttt is not
     000, a service request a<CR><LF> when they are; aD0! -> a<values><CR><LF>, each value a sign
     and digits; aMC! as aM!, and the D0 response then carries a CRC (4.4.12): start at 0, for each
     character from the address up to the <CR> XOR it in and 8 times shift right, XOR-ing 0xA001
     after a 1 falls out; sent as 0x40 | CRC >> 12, 0x40 | (CRC >> 6) & 0x3F, 0x40 | CRC & 0x3F.
   This sensor checks the recorder's side: a break of at least 12 ms; 8.33 ms of marking after it
   (less the 0.40 ms tolerance) before the command; each character's frame and parity, read in the
   middle of each 1200-baud bit; at most 1.66 ms between characters; the line let go within 7.5 ms
   (+0.40 ms) of the command's end; no command after 87 ms of marking without a break (but a D0
   within 87 ms of a service request). Its own times: it drives marking 2 ms after the command and
   starts its response 10.4 ms after it; one bit time of marking between its characters; after an
   M response, [ready_after] ms later it drives marking, and 8.4 ms after that it starts the
   service request. *)
open! Core

let crc chars =
  List.fold chars ~init:0 ~f:(fun c ch ->
    Fn.apply_n_times ~n:8 (fun c -> if c land 1 = 1 then (c lsr 1) lxor 0xA001 else c lsr 1) (c lxor ch))
;;

let crc_chars chars =
  let c = crc chars in
  [ 0x40 lor (c lsr 12); 0x40 lor ((c lsr 6) land 0x3F); 0x40 lor (c land 0x3F) ]
;;

let even_parity b = Int.popcount (b land 0x7F) land 1
let of_string s = List.map (String.to_list s) ~f:Char.to_int

type t =
  { bit : float (* cycles a bit *)
  ; ms : float (* cycles a millisecond *)
  ; address : char
  ; value : string (* what D0 reports *)
  ; ready_after : float
  ; mutable awake : bool
  ; mutable last : int
  ; mutable spacing_since : int
  ; mutable marking_since : int
  ; mutable after_break : int option (* a break ended here, and no command since *)
  ; mutable quiet_since : int (* the end of the last character or break on the line *)
  ; mutable service_sent : int option (* a service request ended here *)
  ; mutable quiet_before : (float * bool) option (* the current command: ms of marking before it
                                                     with no break, and whether a service request
                                                     ended within 87 ms of it *)
  ; mutable rx : (int * int) option (* a character being read: its start edge, the next bit *)
  ; mutable bits : int list (* newest first *)
  ; mutable command : int list (* newest first *)
  ; mutable command_end : int option
  ; mutable crc_next : bool
  ; mutable out : int option (* what the sensor drives: None = lets go *)
  ; mutable plan : (int * int option) list (* changes of [out] to come: at, value *)
  ; mutable service_due : int option
  ; mutable commands : string list (* newest first *)
  ; mutable responses : string list (* newest first *)
  ; mutable errors : string list
  ; mutable breaks : float list (* ms *)
  ; mutable markings : float list (* ms of marking between a break and a command *)
  ; mutable gap_max : float (* ms between the characters of a command *)
  ; mutable releases : float list (* ms from a command's end to the recorder letting go *)
  ; mutable edge_off : float (* cycles, the farthest a recorder's edge was from its bit grid *)
  }

let create ?(value = "+3.14") ?(ready_after = 20.) ~bit ~ms address =
  { bit
  ; ms
  ; address
  ; value
  ; ready_after
  ; awake = false
  ; last = 0
  ; spacing_since = 0
  ; marking_since = 0
  ; after_break = None
  ; quiet_since = 0
  ; service_sent = None
  ; quiet_before = None
  ; rx = None
  ; bits = []
  ; command = []
  ; command_end = None
  ; crc_next = false
  ; out = None
  ; plan = []
  ; service_due = None
  ; commands = []
  ; responses = []
  ; errors = []
  ; breaks = []
  ; markings = []
  ; gap_max = 0.
  ; releases = []
  ; edge_off = 0.
  }
;;

let err t c s = t.errors <- sprintf "cycle %d: %s" c s :: t.errors
let ms t cycles = Float.of_int cycles /. t.ms
let after t c ms = c + Float.iround_nearest_exn (ms *. t.ms)

(* send [chars] with the first start bit at [first], driving marking from 8.4 ms before *)
let send t ~first chars =
  let bit_at k = first + Float.iround_nearest_exn (Float.of_int k *. t.bit) in
  let bits =
    List.concat_mapi chars ~f:(fun i ch ->
      let binary = [ 0 ] @ List.init 7 ~f:(fun k -> (ch lsr k) land 1) @ [ even_parity ch; 1 ] in
      List.mapi binary ~f:(fun k b -> bit_at ((i * 11) + k), Some (1 - b)))
  in
  t.plan <- ((after t first (-8.4), Some 0) :: bits) @ [ bit_at ((List.length chars * 11) - 1), None ];
  t.responses <- String.of_char_list (List.map chars ~f:Char.of_int_exn) :: t.responses
;;

let response t cmd =
  let a = Char.to_int t.address in
  let crlf = [ 13; 10 ] in
  if String.equal cmd "?!"
  then Some (a :: crlf)
  else if String.length cmd < 2 || not (Char.equal cmd.[0] t.address)
  then None
  else (
    match String.drop_prefix cmd 1 with
    | "!" -> Some (a :: crlf)
    | "I!" -> Some ((a :: of_string "14PEMUTESTSENSOR100") @ crlf)
    | "M!" ->
      t.crc_next <- false;
      Some ((a :: of_string "0011") @ crlf)
    | "MC!" ->
      t.crc_next <- true;
      Some ((a :: of_string "0001") @ crlf)
    | "D0!" ->
      let body = a :: of_string t.value in
      Some (body @ (if t.crc_next then crc_chars body else []) @ crlf)
    | _ -> None)
;;

(* a character has been read: [start] its start edge *)
let character t c ~start ch =
  if List.is_empty t.command
  then (
    (* the first character of a command *)
    let quiet = ms t (start - t.quiet_since) in
    (match t.after_break with
     | Some e ->
       let m = ms t (start - e) in
       t.markings <- m :: t.markings;
       if Float.(m < 8.33 - 0.40) then err t c "less than 8.33 ms of marking after the break"
     | None ->
       let after_service =
         Option.value_map t.service_sent ~default:false ~f:(fun s ->
           let since = start - s in
           Float.(ms t since <= 87.))
       in
       t.quiet_before <- Some (quiet, after_service));
    t.after_break <- None)
  else (
    let gap = ms t (start - t.quiet_since) in
    t.gap_max <- Float.max t.gap_max gap;
    if Float.(gap > 1.66) then err t c (sprintf "%.2f ms between the characters of a command" gap));
  t.quiet_since <- start + Float.iround_nearest_exn (10. *. t.bit);
  if t.awake
  then (
    t.command <- ch :: t.command;
    if ch = Char.to_int '!'
    then (
      let cmd = String.of_char_list (List.rev_map t.command ~f:Char.of_int_exn) in
      t.command <- [];
      t.commands <- cmd :: t.commands;
      t.command_end <- Some t.quiet_since;
      (* after 87 ms of marking a command needs a break, but a D0 within 87 ms of a service request *)
      Option.iter t.quiet_before ~f:(fun (quiet, after_service) ->
        let d0 = String.equal (String.drop_prefix cmd 1) "D0!" in
        if Float.(quiet > 87.) && not (after_service && d0)
        then err t c "a command after more than 87 ms of marking, with no break");
      t.quiet_before <- None;
      match response t cmd with
      | Some r ->
        send t ~first:(after t t.quiet_since 10.4) r;
        if String.equal (String.drop_prefix cmd 1) "M!" then t.service_due <- Some 0
      | None -> ()))
;;

(* one cycle: the line as it is now (0 marking, 1 spacing), and whether the recorder drives it *)
let step t ~cycle:c ~line ~recorder_drives =
  Option.iter t.command_end ~f:(fun e ->
    if not recorder_drives
    then (
      t.releases <- ms t (c - e) :: t.releases;
      t.command_end <- None)
    else if (let held = c - e in Float.(ms t held > 7.9))
    then (
      err t c "the recorder held the line more than 7.5 ms after the command";
      t.command_end <- None));
  if recorder_drives && Option.is_some t.out then err t c "the recorder and the sensor both drive the line";
  (* breaks, and standby *)
  if line = 1 && t.last = 0 then t.spacing_since <- c;
  if line = 0 && t.last = 1
  then (
    t.marking_since <- c;
    let len = ms t (c - t.spacing_since) in
    if Float.(len >= 12.)
    then (
      t.breaks <- len :: t.breaks;
      t.awake <- true;
      t.rx <- None;
      t.bits <- [];
      t.command <- [];
      t.after_break <- Some c;
      t.quiet_since <- c)
    else if Float.(len > 6.5)
    then err t c (sprintf "spacing for %.2f ms: neither a character nor a break" len));
  if line = 0 && Option.is_none t.rx && Option.is_none t.out && List.is_empty t.plan
     && (let marking = c - t.marking_since in Float.(ms t marking >= 100.))
  then t.awake <- false;
  (* reading the recorder's characters *)
  if Option.is_none t.out
  then (
    match t.rx with
    | None -> if line = 1 && t.last = 0 then t.rx <- Some (c, 0)
    | Some (start, k) ->
      if line <> t.last
      then (
        let pos = Float.of_int (c - start) /. t.bit in
        t.edge_off <- Float.max t.edge_off (Float.abs (pos -. Float.round_nearest pos) *. t.bit));
      if c = start + Float.iround_nearest_exn ((Float.of_int k +. 0.5) *. t.bit)
      then (
        t.bits <- (1 - line) :: t.bits;
        if k < 9
        then t.rx <- Some (start, k + 1)
        else (
          let b = Array.of_list (List.rev t.bits) in
          t.bits <- [];
          t.rx <- None;
          let ch = Array.foldi (Array.sub b ~pos:1 ~len:7) ~init:0 ~f:(fun i acc v -> acc lor (v lsl i)) in
          if Array.for_all b ~f:(fun v -> v = 0)
          then () (* all spacing: a break, not a character *)
          else (
            if b.(0) <> 0 || b.(9) <> 1 then err t c "a frame error";
            if b.(8) <> even_parity ch then err t c "a parity error";
            character t c ~start ch))));
  (* driving: the planned changes, then the service request *)
  (match t.plan with
   | (when_, v) :: rest when c >= when_ ->
     t.out <- v;
     t.plan <- rest;
     if List.is_empty rest
     then (
       t.quiet_since <- c;
       t.marking_since <- c;
       match t.service_due with
       | Some 0 -> t.service_due <- Some (after t c t.ready_after)
       | Some _ ->
         t.service_due <- None;
         t.service_sent <- Some c
       | None -> ())
   | _ -> ());
  (match t.service_due with
   | Some due when due > 0 && c = due && List.is_empty t.plan ->
     send t ~first:(after t c 8.4) [ Char.to_int t.address; 13; 10 ]
   | _ -> ());
  t.last <- line
;;
