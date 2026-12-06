(* An SAE J1850 VPW node and its bus, written from public documents (SAE J1850 itself is not
   free): Motorola's BDLC Block Guide (S12BDLC_BG V01.03), AN1731 and AN1212, the MC33390
   transceiver data sheet, Intersil's HIP7010, Intel's 8XC196Lx manual (chapter 8) and its
   J1850 white paper.

   - Levels: the bus is "driven" (active) or left to its pull-down (passive); a driven level
     wins (Intel 8.3.3). With an MC33390, "A logic [1] input produces a high voltage at the BUS
     output" and Rx is a push-pull copy of the bus, so TX high = active and RX high = active.
   - The transceiver's delays (MC33390 Table 4): Tx to BUS 13 to 24 us (17.3 typical) in normal
     mode, BUS to Rx up to 2 us. Both edges are delayed alike here.
   - Symbols (BDLC 4.x; HIP7010 Table 2): "A logic zero is defined as either an active to passive
     transition followed by a passive period 64us in length, or a passive to active transition
     followed by an active period 128us in length", a one the other way round; SOF active 200 us;
     EOD passive 200 us; EOF passive 280 us; each byte starts with a passive bit, MSB first.
   - Receiving, the limits the receive tables share (BDLC Table 4-3, HIP7010 Table 1, Intel
     Table 8-4): a short pulse more than 34 and up to 96 us, a long one more than 96 and up to
     163, SOF and EOD more than 163 and up to 239, EOF from 239 (passive), BREAK from 239
     (active).
   - The CRC (BDLC p.38): "X8+X4+X3+X2+1", the remainder "initially set to all ones", "The one's
     complement of the remainder then becomes the 8-bit CRC byte"; a receiver running the whole
     frame through it gets C4.
   - Arbitration: a 0 beats a 1 ("logic zeroes are said to be `dominant'"); a node that sends a
     recessive bit and sees a dominant one "immediately stops transmitting".

   Checked on the chip's frames, on the bus: every pulse within the transmit limits of Intel's
   J1850 controller (Table 8-4: short 60 to 68 us, long 122 to 134, SOF 193 to 207; the BDLC's
   are tighter and AN1731's wider), the CRC, whole bytes, and a new SOF only after 300 us of
   passive bus (the IFS: "all nodes must then wait for the IFS symbol time to expire before
   transmitting an SOF", BDLC; 300 us in the BDLC and Intel tables). *)
open! Core

let us = 50 (* cycles per microsecond at 50 MHz *)

let crc8 bytes =
  let crc = ref 0xFF in
  List.iter bytes ~f:(fun b ->
    for i = 7 downto 0 do
      let bit = (b lsr i) land 1 in
      let fb = ((!crc lsr 7) land 1) lxor bit in
      crc := (!crc lsl 1) land 0xFF;
      if fb = 1 then crc := !crc lxor 0x1D
    done);
  !crc
;;

let with_crc bytes = bytes @ [ lnot (crc8 bytes) land 0xFF ]

type t =
  { tx_delay : int (* cycles *)
  ; rx_delay : int
  ; chip_line : int Queue.t (* the chip's TX pin, delayed by the transceiver *)
  ; rx_line : int Queue.t (* the bus, delayed to the chip's RX pin *)
  (* the model's own transmitter: (cycle, level) changes still to make *)
  ; mutable sends : (int * int) list
  ; mutable sending : int list option (* the frame being sent, until its EOF *)
  ; mutable own : int
  (* the bus and the decoder *)
  ; mutable bus : int
  ; mutable last_edge : int
  ; mutable frame_bits : int list option (* newest first; None outside a frame *)
  ; mutable chip_frame : bool (* the frame on the bus was started by the chip *)
  ; mutable widths : (string * int) list (* the chip's pulses: (kind, cycles) *)
  ; mutable frames : (bool * int list) list (* newest first: (chip sent it, bytes with CRC) *)
  ; mutable last_end : int (* the last transition of the last frame *)
  ; mutable ifs_min : int option (* passive time before each of the chip's SOFs *)
  ; mutable errors : string list
  }

let create ?(tx_delay = 17 * us) ?(rx_delay = us / 2) () =
  { tx_delay
  ; rx_delay
  ; chip_line = Queue.of_list (List.init tx_delay ~f:(fun _ -> 0))
  ; rx_line = Queue.of_list (List.init rx_delay ~f:(fun _ -> 0))
  ; sends = []
  ; sending = None
  ; own = 0
  ; bus = 0
  ; last_edge = 0
  ; frame_bits = None
  ; chip_frame = false
  ; widths = []
  ; frames = []
  ; last_end = -1_000_000
  ; ifs_min = None
  ; errors = []
  }
;;

let error t cycle fmt = ksprintf (fun s -> t.errors <- sprintf "cycle %d: %s" cycle s :: t.errors) fmt

(* Send [bytes] (the CRC is added) from [at], with pulses of [short], [long] and [sof] us. *)
let send ?(short = 64) ?(long = 128) ?(sof = 200) ?(crc = true) t ~at bytes =
  let bytes = if crc then with_crc bytes else bytes in
  let edges = ref [ at, 1 ] in
  let now = ref (at + (sof * us)) in
  let level = ref 0 in
  List.iter bytes ~f:(fun b ->
    for i = 7 downto 0 do
      let bit = (b lsr i) land 1 in
      edges := (!now, !level) :: !edges;
      let w = if Bool.equal (!level = 0) (bit = 0) then short else long in
      now := !now + (w * us);
      level := 1 - !level
    done);
  edges := (!now, 0) :: !edges;
  t.sends <- List.rev !edges;
  t.sending <- Some bytes
;;

let classify active w =
  if w <= 34 * us
  then `Invalid
  else if w <= 96 * us
  then if active then `Bit 1 else `Bit 0
  else if w <= 163 * us
  then if active then `Bit 0 else `Bit 1
  else if w <= 239 * us
  then if active then `Sof else `Eod
  else if active
  then `Break
  else `Eof
;;

let end_frame t cycle =
  (match t.frame_bits with
   | Some bits ->
     let bits = List.rev bits in
     let n = List.length bits in
     if n mod 8 <> 0 || n = 0
     then error t cycle "a frame of %d bits (not whole bytes)" n
     else (
       let bytes =
         List.groupi bits ~break:(fun i _ _ -> i mod 8 = 0)
         |> List.map ~f:(List.fold ~init:0 ~f:(fun v b -> (v lsl 1) lor b))
       in
       if crc8 bytes <> 0xC4 then error t cycle "CRC wrong in %s" (String.concat ~sep:" " (List.map bytes ~f:(sprintf "%02x")));
       t.frames <- (t.chip_frame, bytes) :: t.frames)
   | None -> ());
  t.frame_bits <- None
;;

let check_width t cycle kind w lo hi =
  if t.chip_frame
  then (
    t.widths <- (kind, w) :: t.widths;
    if w < lo * us || w > hi * us
    then error t cycle "the chip's %s pulse %.1f us (%d to %d allowed)" kind (Float.of_int w /. 50.) lo hi)
;;

(* [chip_tx]: the chip's TX pin this cycle. Returns the chip's RX pin. *)
let step t ~cycle ~chip_tx =
  Queue.enqueue t.chip_line chip_tx;
  let chip_bus = Queue.dequeue_exn t.chip_line in
  (match t.sends with
   | (c, l) :: rest when c <= cycle ->
     t.own <- l;
     t.sends <- rest
   | _ -> ());
  let bus = if chip_bus = 1 || t.own = 1 then 1 else 0 in
  if bus <> t.bus
  then (
    let w = cycle - t.last_edge in
    let was_active = t.bus = 1 in
    (match classify was_active w, t.frame_bits with
     | `Sof, _ ->
       (* who started it: the chip if the model was not driving *)
       t.chip_frame <- Option.is_none t.sending || chip_bus = 1 && t.own = 0;
       check_width t cycle "SOF" w 193 207;
       t.frame_bits <- Some []
     | `Bit b, Some bits ->
       let short = (was_active && b = 1) || ((not was_active) && b = 0) in
       if short then check_width t cycle "short" w 60 68 else check_width t cycle "long" w 122 134;
       t.frame_bits <- Some (b :: bits)
     | `Eod, _ -> ()
     | `Bit _, None -> ()
     | `Invalid, _ -> if was_active || Option.is_some t.frame_bits then error t cycle "a pulse of %.1f us" (Float.of_int w /. 50.)
     | `Break, _ -> error t cycle "a BREAK"
     | `Eof, _ -> ());
    (* a rising edge after a long passive time: the start of a frame *)
    if bus = 1 && Option.is_none t.frame_bits
    then (
      let gap = cycle - t.last_end in
      if chip_bus = 1 && t.own = 0
      then (
        t.ifs_min <- Some (Option.value_map t.ifs_min ~default:gap ~f:(Int.min gap));
        if gap < 300 * us then error t cycle "the chip started a frame %.1f us after the last one (300 us IFS)" (Float.of_int gap /. 50.)));
    t.bus <- bus;
    t.last_edge <- cycle);
  (* passive for 239 us ends a frame (EOF) *)
  if bus = 0 && Option.is_some t.frame_bits && cycle - t.last_edge >= 239 * us
  then (
    end_frame t cycle;
    t.last_end <- t.last_edge;
    t.sending <- None);
  if bus = 0 && Option.is_none t.frame_bits && Option.is_some t.sending && List.is_empty t.sends && cycle - t.last_edge >= 239 * us
  then t.sending <- None;
  Queue.enqueue t.rx_line bus;
  Queue.dequeue_exn t.rx_line
;;

let frames t = List.rev t.frames
let errors t = List.rev t.errors
