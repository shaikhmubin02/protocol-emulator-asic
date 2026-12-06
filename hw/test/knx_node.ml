(* A KNX TP1 node behind a transceiver, and the bus, written from public documents (the KNX
   standard is not free): onsemi's NCN5110/NCN5121/NCN5130 data sheets, ST's STKNX data sheet,
   Siemens' TP-UART 2 manual, Elmos' E981.03 data sheet, and the KNX Association's seminar
   "Serial Data Transmission and KNX Protocol".

   - Bits (NCN5110 p.14, STKNX p.15-16): "Each bit period is 104 us"; a logical 0 is an active
     pulse of 35 us, a 1 the idle bus; "the KNX_TX has to be forced high for 35 us (active pulse)
     and then low for 69 us", "The KNX_RX pin is high during the active pulse". A 0 overrides a 1.
   - The transceivers' delay: "the transmission delay must not exceed 10 us" (seminar p.26); 1 us
     each way here unless a test says otherwise.
   - Characters (seminar p.22, TP-UART p.21): a start bit (0), eight data bits, D0 first, even
     parity, a stop bit (1), then "A delay t4 of 2 bit pulses", 13 bit times in all.
   - The frame (seminar p.18-21): control field (D7 1, D6 0, D5 R, D4 1, D3 D2 priority, D1 D0 0),
     source address, destination address (high byte first, TP-UART p.24), the N_PDU (address
     type, routing counter, length), the data, and the check field by "odd horizontal parity" on
     each bit position over all the characters: the check byte is NOT the XOR of the others.
   - The acknowledge (seminar p.21-23; TP-UART p.33; NCN5121 p.36): ACK CCh, NACK 0Ch, BUSY C0h,
     one character after a break: "at least one character width" (seminar), "15 bit times idle
     time" (TP-UART), a time-out "after 30 bit times" (NCN5121). Accepted here from 13 to 30 bit
     times after the end of the frame's last stop bit; this node sends its own after 15.
   - Bus access (seminar p.22-23): "A bus idle time t3 of 50 bit pulses is observed after the
     transmission of the acknowledgement"; "messages of the lower priorities are delayed by the
     time t1 (= 3 bit pulses)".
   - No source gives a tolerance for the 35 us pulse; ST's STKNX evaluation kit guide (AN5274)
     warns against holding TX high longer.
     This model flags a pulse of the chip's longer than 35 us and reports the widths; it reads a
     bit as 0 when a pulse starts within a quarter of a bit time of the bit's place. *)
open! Core

let bit_t = 5200 (* cycles in 104 us *)
let pulse_t = 1750 (* 35 us *)

let check_byte bytes = lnot (List.fold bytes ~init:0 ~f:( lxor )) land 0xFF
let parity v = Int.popcount v land 1

type char_rx =
  { start : int
  ; mutable zeros : int list (* bit numbers (1 to 10) that had a pulse *)
  ; by_chip : bool
  }

type t =
  { tx_delay : int
  ; rx_delay : int
  ; chip_line : int Queue.t
  ; rx_line : int Queue.t
  ; address : int (* this node's individual address *)
  ; mutable ack_value : int option (* what it answers to a frame for it; None: no answer *)
  ; mutable sends : (int * int) list (* this node's pulses still to come: (start, end) *)
  ; mutable own : int
  ; mutable bus : int (* 1 while an active pulse is on the bus *)
  ; mutable pulse_start : int
  ; mutable chip_pulse_start : int option
  ; mutable cur : char_rx option
  ; mutable frame : (int * bool) list (* the frame being received: (byte, by the chip), newest first *)
  ; mutable last_end : int (* the end of the last character's stop bit *)
  ; mutable frame_end : int
  ; mutable frames : (bool * int list) list (* newest first *)
  ; mutable acks : (bool * int * int) list (* (by the chip, value, cycles after the frame) *)
  ; mutable chip_widths : int list
  ; mutable chip_offsets : int list (* where each of the chip's pulses starts in its bit, cycles *)
  ; mutable idle_before_chip : int list (* bit times of idle bus before each of the chip's frames *)
  ; mutable pending_idle : (int * int) option (* (idle cycles, start) before a character of the chip's that starts a frame *)
  ; mutable errors : string list
  }

let create ?(tx_delay = 50) ?(rx_delay = 50) ?(ack_value = Some 0xCC) ~address () =
  { tx_delay
  ; rx_delay
  ; chip_line = Queue.of_list (List.init tx_delay ~f:(fun _ -> 0))
  ; rx_line = Queue.of_list (List.init rx_delay ~f:(fun _ -> 0))
  ; address
  ; ack_value
  ; sends = []
  ; own = 0
  ; bus = 0
  ; pulse_start = 0
  ; chip_pulse_start = None
  ; cur = None
  ; frame = []
  ; last_end = -1_000_000
  ; frame_end = -1_000_000
  ; frames = []
  ; acks = []
  ; chip_widths = []
  ; chip_offsets = []
  ; idle_before_chip = []
  ; pending_idle = None
  ; errors = []
  }
;;

let error t cycle fmt = ksprintf (fun s -> t.errors <- sprintf "cycle %d: %s" cycle s :: t.errors) fmt

(* the pulses of one character starting at [at] *)
let char_pulses at v =
  let bits = (0 :: List.init 8 ~f:(fun i -> (v lsr i) land 1)) @ [ parity v; 1 ] in
  List.filter_mapi bits ~f:(fun i b -> if b = 0 then Some (at + (i * bit_t), at + (i * bit_t) + pulse_t) else None)
;;

(* send [bytes] (the check byte is added) from [at], 13 bit times a character *)
let send ?(check = true) t ~at bytes =
  let bytes = if check then bytes @ [ check_byte bytes ] else bytes in
  t.sends <- t.sends @ List.concat_mapi bytes ~f:(fun i v -> char_pulses (at + (i * 13 * bit_t)) v)
;;

let finish_char t cycle (c : char_rx) =
  let bit k = if List.mem c.zeros k ~equal:Int.equal then 0 else 1 in
  let v = List.fold (List.init 8 ~f:(fun i -> i)) ~init:0 ~f:(fun v i -> v lor (bit (i + 1) lsl i)) in
  if bit 9 <> parity v then error t cycle "parity wrong in a character %02x" v;
  if bit 10 <> 1 then error t cycle "no stop bit after %02x" v;
  t.last_end <- c.start + (11 * bit_t);
  t.frame <- (v, c.by_chip) :: t.frame
;;

let end_frame t cycle =
  match List.rev t.frame with
  | [] -> ()
  | [ (v, by_chip) ] ->
    (* a single character: an acknowledge; its start bit counted from the frame's last stop bit *)
    let gap = t.last_end - (11 * bit_t) - t.frame_end in
    if by_chip && (gap < 13 * bit_t || gap > 30 * bit_t)
    then error t cycle "the chip's acknowledge came %.2f bit times after the frame (13 to 30)" (Float.of_int gap /. Float.of_int bit_t);
    t.acks <- (by_chip, v, gap) :: t.acks;
    t.frame <- []
  | chars ->
    let bytes = List.map chars ~f:fst in
    let by_chip = snd (List.hd_exn chars) in
    (* the idle time before a frame of the chip's: 50 bit times, 53 for the lower priorities *)
    Option.iter t.pending_idle ~f:(fun (idle, start) ->
      let need = if (List.hd_exn bytes lsr 2) land 3 = 3 || (List.hd_exn bytes lsr 2) land 3 = 1 then 53 else 50 in
      t.idle_before_chip <- (idle / bit_t) :: t.idle_before_chip;
      if idle < need * bit_t
      then error t start "the chip started a frame after %.1f bit times of idle bus (%d needed)" (Float.of_int idle /. Float.of_int bit_t) need);
    t.pending_idle <- None;
    if List.fold bytes ~init:0 ~f:( lxor ) <> 0xFF
    then error t cycle "check field wrong in %s" (String.concat ~sep:" " (List.map bytes ~f:(sprintf "%02x")));
    t.frames <- (by_chip, bytes) :: t.frames;
    t.frame_end <- t.last_end;
    t.frame <- [];
    (* answer a frame for this node, 15 bit times after its last stop bit *)
    (match bytes, t.ack_value with
     | _ :: _ :: _ :: dh :: dl :: npdu :: _, Some a when by_chip ->
       let dest = (dh lsl 8) lor dl in
       if npdu land 0x80 = 0 && dest = t.address then t.sends <- t.sends @ char_pulses (t.last_end + (15 * bit_t)) a
     | _ -> ())
;;

(* [chip_tx]: the chip's TX pin. Returns its RX pin. *)
let step t ~cycle ~chip_tx =
  Queue.enqueue t.chip_line chip_tx;
  let chip_bus = Queue.dequeue_exn t.chip_line in
  (* the chip's own pulses, at its pin *)
  (match chip_tx, t.chip_pulse_start with
   | 1, None -> t.chip_pulse_start <- Some cycle
   | 0, Some s ->
     let w = cycle - s in
     t.chip_widths <- w :: t.chip_widths;
     if w > pulse_t then error t cycle "the chip held TX high %.2f us (35 at most)" (Float.of_int w /. 50.);
     t.chip_pulse_start <- None
   | _ -> ());
  (match t.sends with
   | (s, e) :: rest ->
     if cycle >= s && cycle < e then t.own <- 1 else t.own <- 0;
     if cycle >= e then t.sends <- rest
   | [] -> t.own <- 0);
  let bus = if chip_bus = 1 || t.own = 1 then 1 else 0 in
  if bus = 1 && t.bus = 0
  then (
    t.pulse_start <- cycle;
    match t.cur with
    | None ->
      (* a start bit *)
      let by_chip = chip_bus = 1 && t.own = 0 in
      if List.is_empty t.frame
      then t.pending_idle <- (if by_chip then Some (cycle - t.last_end, cycle) else None);
      t.cur <- Some { start = cycle; zeros = []; by_chip }
    | Some c ->
      let k = Float.iround_nearest_exn (Float.of_int (cycle - c.start) /. Float.of_int bit_t) in
      let off = cycle - c.start - (k * bit_t) in
      if abs off > bit_t / 4 || k < 1 || k > 10
      then error t cycle "a pulse %.1f us off its bit" (Float.of_int off /. 50.)
      else (
        c.zeros <- k :: c.zeros;
        if c.by_chip then t.chip_offsets <- off :: t.chip_offsets));
  t.bus <- bus;
  (* a character ends after its stop bit's place *)
  (match t.cur with
   | Some c when cycle >= c.start + (10 * bit_t) + (bit_t / 2) ->
     finish_char t cycle c;
     t.cur <- None
   | _ -> ());
  (* a frame ends when no start bit follows within 4 bit times of the last stop bit *)
  if Option.is_none t.cur && (not (List.is_empty t.frame)) && cycle >= t.last_end + (4 * bit_t)
  then end_frame t cycle;
  Queue.enqueue t.rx_line bus;
  Queue.dequeue_exn t.rx_line
;;

let frames t = List.rev t.frames
let acks t = List.rev t.acks
let errors t = List.rev t.errors
