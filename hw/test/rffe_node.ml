(* An RFFE device (a slave), written from public documents (the MIPI RFFE specification is for
   members only): data sheets of RFFE devices (Infineon BGS16MN14, BGSX24M2U16, BGSA403ML10, TI
   LM3279 and LM8335, Skyworks SKY13491-21, SG Micro SGM11112M, onsemi TCC-202), Infineon's TR1273,
   Gowin's RFFE IP guide, MIPI's 2015 webinar, and Prodigy's and SignalCraft's descriptions.

   - Lines: "Master initiated SCLK", "Bi-directional SDATA"; when no one drives SDATA it is held
     low ("Signal not driven; pull-down only"). The controller here owns the pull-down.
   - "The Sequence Start Condition (SSC) shall be a unique condition on the bus which is identified
     by a rising edge of SDATA, followed later by a falling edge on SDATA, all while SCLK remains at
     a logic '0' level" (Prodigy).
   - "Data is written on the rising edge ... of the SCLK signal by both Master and Slaves. Master
     and Slave both read the data on the falling edge" (LM3279). MSB first. A command frame is "a
     4-bit slave address field, an 8-bit command payload field, and a single parity bit", data and
     address frames eight bits and a parity bit, with odd parity on every frame (Prodigy).
   - Commands (SGM11112M, SKY13491-21, Gowin): Register 0 Write (command bit 7 = 1, seven data
     bits), Register Write 010 + a 5-bit address, Register Read 011 + address, Extended Register
     Write 0000 and Read 0010 + a byte count less one, then an address frame, Extended Write Long
     00110 and Read Long 00111 + a 3-bit count, then two address frames, high byte first.
   - The bus park cycle: "The device releasing SDATA shall drive the SDATA signal to a low level
     during the first half of the SCLK clock cycle" (Gowin). A read is the command frame, a bus
     park, the device's data frame, and a bus park (SGM11112M's table). Where the bus park goes in
     the extended reads is not in the sources; this model puts it after the address frames, as in a
     Register Read.
   - Errors: "Command frame with parity error received. On the occurrence of this error, the slave
     will ignore the entire Command Sequence" (TCC-202; SKY13491-21: "discard command"). A read
     addressed to someone else gets no answer, so the controller reads the pull-down's zeros.
   - Timing checked: SCLK below 26 MHz and above 32 kHz (no clock period over 32 us inside a
     sequence), high and low at least 11.25 ns (BGS16MN14 full speed), and SDATA from the controller
     not changing in the cycle SCLK falls (setup 1 ns, hold 5 ns; one simulated cycle is 20 ns). The
     device drives its read bits [delay] cycles after the rising edge (BGS16MN14: "Time for Data
     Output TD ... 10.25 ns" at full speed, 22 ns at half speed).
   - Registers, after SKY13491-21's table: PRODUCT_ID 0x1D = 5Dh, MANUFACTURER_ID 0x1E = A5h, 0x1F
     = 1Bh (manufacturer bits 01, USID 1011), PM_TRIG 0x1C = 40h (power mode 01, its default); the
     other registers start at 0. 0x1D to 0x1F are read only here. *)
open! Core

type step =
  | Recv of int (* frames to take from the controller *)
  | Park_master
  | Send
  | Park_slave

type t =
  { delay : int
  ; usid : int
  ; regs : int array
  ; mutable sclk : int
  ; mutable sdata : int (* the line as last seen *)
  ; mutable ssc_high : bool (* SDATA went high with SCLK low and no SCLK edge since *)
  ; mutable cmd_bits : int list option (* the command frame so far, newest first; None: not in one *)
  ; mutable plan : step list
  ; mutable frame : int list
  ; mutable frames : int list (* this sequence's frames received, payloads, newest first *)
  ; mutable cmd : int (* the 12 bits of the command frame *)
  ; mutable ok : bool (* parity right so far *)
  ; mutable send_bits : int list
  ; mutable slave_drive : (int * int) option (* (from cycle, level) *)
  ; mutable slave_release_at_fall : bool
  ; mutable last_rise : int option
  ; mutable last_fall : int option
  ; mutable sdata_changed : int (* the cycle the controller last changed SDATA *)
  ; mutable highs : int list
  ; mutable lows : int list
  ; mutable periods : int list
  ; mutable log : string list
  ; mutable errors : string list
  }

let create ?(delay = 1) () =
  let regs = Array.create ~len:256 0 in
  regs.(0x1C) <- 0x40;
  regs.(0x1D) <- 0x5D;
  regs.(0x1E) <- 0xA5;
  regs.(0x1F) <- 0x1B;
  { delay
  ; usid = 0xB
  ; regs
  ; sclk = 0
  ; sdata = 0
  ; ssc_high = false
  ; cmd_bits = None
  ; plan = []
  ; frame = []
  ; frames = []
  ; cmd = 0
  ; ok = true
  ; send_bits = []
  ; slave_drive = None
  ; slave_release_at_fall = false
  ; last_rise = None
  ; last_fall = None
  ; sdata_changed = -1
  ; highs = []
  ; lows = []
  ; periods = []
  ; log = []
  ; errors = []
  }
;;

let error t cycle fmt = ksprintf (fun s -> t.errors <- sprintf "cycle %d: %s" cycle s :: t.errors) fmt
let add l v = if List.mem l v ~equal:Int.equal then l else v :: l
let odd bits = List.count bits ~f:(fun b -> b = 1) % 2 = 1
let value bits = List.fold (List.rev bits) ~init:0 ~f:(fun v b -> (v lsl 1) lor b)

let bits_of v n = List.init n ~f:(fun i -> (v lsr (n - 1 - i)) land 1)
let with_parity v = let b = bits_of v 8 in b @ [ (if odd b then 0 else 1) ]

let sa t = t.cmd lsr 8
let c t = t.cmd land 0xFF
let for_me t ~read = sa t = t.usid || ((not read) && sa t = 0)

(* the register address and byte count of an extended command, once its address frames are in *)
let ext t =
  let fr = List.rev t.frames in
  match (c t) lsr 4, (c t) lsr 3 with
  | (0b0000 | 0b0010), _ -> List.hd_exn fr, (c t land 0xF) + 1, List.tl_exn fr
  | _, (0b00110 | 0b00111) -> (List.nth_exn fr 0 lsl 8) lor List.nth_exn fr 1, (c t land 0x7) + 1, List.drop fr 2
  | _ -> 0, 0, []
;;

let write t a v = if a < 256 && (a < 0x1D || a > 0x1F) then t.regs.(a) <- v

(* a write sequence is done: apply it *)
let finish_write t =
  if t.ok && for_me t ~read:false
  then (
    let fr = List.rev t.frames in
    if c t land 0x80 <> 0
    then (
      write t 0 (c t land 0x7F);
      t.log <- sprintf "reg0 write %02x" (c t land 0x7F) :: t.log)
    else if (c t) lsr 5 = 0b010
    then (
      write t (c t land 0x1F) (List.hd_exn fr);
      t.log <- sprintf "write %02x = %02x" (c t land 0x1F) (List.hd_exn fr) :: t.log)
    else (
      let a, _, data = ext t in
      List.iteri data ~f:(fun i v -> write t (Int.min 0xFF (a + i)) v);
      t.log <- sprintf "ext write %04x = %s" a (String.concat ~sep:" " (List.map data ~f:(sprintf "%02x"))) :: t.log))
;;

(* what a read sends: its bytes, each with its parity *)
let read_bits t =
  let a, n = if (c t) lsr 5 = 0b011 then c t land 0x1F, 1 else let a, n, _ = ext t in a, n in
  let bytes = List.init n ~f:(fun i -> t.regs.(Int.min 0xFF (a + i))) in
  t.log <- sprintf "read %04x = %s" a (String.concat ~sep:" " (List.map bytes ~f:(sprintf "%02x"))) :: t.log;
  List.concat_map bytes ~f:with_parity
;;

(* the command frame is in: what follows *)
let start_sequence t cycle =
  let c = c t in
  let reading = c lsr 5 = 0b011 || c lsr 4 = 0b0010 || c lsr 3 = 0b00111 in
  t.plan <-
    (if c land 0x80 <> 0
     then [ Park_master ]
     else if c lsr 5 = 0b010
     then [ Recv 1; Park_master ]
     else if c lsr 5 = 0b011
     then [ Park_master; Send; Park_slave ]
     else if c lsr 4 = 0b0000
     then [ Recv (1 + (c land 0xF) + 1); Park_master ]
     else if c lsr 4 = 0b0010
     then [ Recv 1; Park_master; Send; Park_slave ]
     else if c lsr 3 = 0b00110
     then [ Recv (2 + (c land 7) + 1); Park_master ]
     else if c lsr 3 = 0b00111
     then [ Recv 2; Park_master; Send; Park_slave ]
     else (
       error t cycle "command %02x not supported by this device" c;
       []));
  if reading && not (t.ok && for_me t ~read:true) then t.plan <- List.filter t.plan ~f:(function Send | Park_slave -> false | _ -> true)
;;

let falling t cycle line =
  match t.cmd_bits with
  | Some bits ->
    let bits = line :: bits in
    if List.length bits = 13
    then (
      t.cmd_bits <- None;
      t.ok <- odd bits;
      if not t.ok then error t cycle "command frame with a parity error (the sequence is ignored)";
      t.cmd <- value (List.tl_exn bits);
      t.frames <- [];
      start_sequence t cycle)
    else t.cmd_bits <- Some bits
  | None ->
    (match t.plan with
     | Recv n :: rest ->
       t.frame <- line :: t.frame;
       if List.length t.frame = 9
       then (
         if not (odd t.frame) then (error t cycle "a frame with a parity error"; t.ok <- false);
         t.frames <- value (List.tl_exn t.frame) :: t.frames;
         t.frame <- [];
         t.plan <- (if n = 1 then rest else Recv (n - 1) :: rest))
     | Park_master :: rest ->
       (* the bus park cycle ends at this falling edge *)
       t.plan <- rest;
       (match rest with
        | Send :: _ -> t.send_bits <- read_bits t
        | [] -> finish_write t
        | _ -> ())
     | Send :: rest ->
       (* the controller reads a bit here; the last one ends the data *)
       if List.is_empty t.send_bits then t.plan <- rest
     | Park_slave :: rest ->
       if t.slave_release_at_fall then (t.slave_drive <- None; t.slave_release_at_fall <- false);
       t.plan <- rest
     | [] -> ())
;;

let rising t cycle =
  match t.plan with
  | Send :: _ ->
    (match t.send_bits with
     | b :: rest ->
       t.slave_drive <- Some (cycle + t.delay, b);
       t.send_bits <- rest
     | [] -> ())
  | Park_slave :: _ ->
    t.slave_drive <- Some (cycle + t.delay, 0);
    t.slave_release_at_fall <- true
  | _ -> ()
;;

(* [sclk], and SDATA as the controller drives it ([oe] 1 when it drives, [out] its level).
   Returns the line. *)
let step t ~cycle ~sclk ~oe ~out =
  let slave = match t.slave_drive with Some (from, v) when cycle >= from -> Some v | _ -> None in
  (match slave with
   | Some _ when oe = 1 -> error t cycle "the controller drove SDATA while the device was driving it"
   | _ -> ());
  let line = if oe = 1 then out else Option.value slave ~default:0 in
  if line <> t.sdata && oe = 1 then t.sdata_changed <- cycle;
  let in_sequence = Option.is_some t.cmd_bits || not (List.is_empty t.plan) in
  (match t.sclk, sclk with
   | 0, 1 ->
     Option.iter t.last_fall ~f:(fun f -> t.lows <- add t.lows (cycle - f));
     Option.iter t.last_rise ~f:(fun r ->
       let p = cycle - r in
       if in_sequence
       then (
         t.periods <- add t.periods p;
         if p * 20 > 32_000 then error t cycle "an SCLK period of %d ns inside a sequence (32 kHz at least)" (p * 20);
         if p * 20 < 38 then error t cycle "an SCLK period of %d ns (26 MHz at most)" (p * 20)));
     t.last_rise <- Some cycle;
     t.ssc_high <- false;
     rising t cycle
   | 1, 0 ->
     Option.iter t.last_rise ~f:(fun r -> t.highs <- add t.highs (cycle - r));
     if in_sequence && t.sdata_changed = cycle && oe = 1
     then error t cycle "SDATA changed in the cycle SCLK fell (setup 1 ns, hold 5 ns)";
     t.last_fall <- Some cycle;
     t.ssc_high <- false;
     falling t cycle line
   | _ ->
     (* the sequence start condition: SDATA up, then down, with SCLK low *)
     if sclk = 0 && line = 1 && t.sdata = 0 then t.ssc_high <- true;
     if sclk = 0 && line = 0 && t.sdata = 1 && t.ssc_high
     then (
       if in_sequence then error t cycle "a sequence start before the last sequence had ended";
       t.ssc_high <- false;
       t.plan <- [];
       t.slave_drive <- None;
       t.cmd_bits <- Some []));
  t.sclk <- sclk;
  t.sdata <- line;
  line
;;

let log t = List.rev t.log
let errors t = List.rev t.errors
