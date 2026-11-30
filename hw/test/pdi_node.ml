(* The PDI side of an AVR XMEGA device, written from the XMEGA AU manual (Atmel-8331F),
   chapter 32 (Program and Debug Interface), with the device numbers of the ATxmega128A4U
   datasheet (Atmel-8387H) and the key's byte order from Atmel's PDI programming driver
   (application note AVR1612), which the manual does not give.
   - 32.3.1: PDI_DATA held high for longer than the minimum reset pulse width (1 us, datasheet
     Table 36-114) disables the RESET function of the RESET pin, which carries PDI_CLK; then 16
     PDI_CLK cycles with PDI_DATA high enable the PDI; the first must start within 100 us, or the
     sequence starts over. Before that the pin is still RESET, so PDI_CLK low resets the device
     (an inference from the pin's two roles; the model counts such resets).
   - 32.3.2: a clock slower than about 10 kHz is inactivity and disables the PDI (here: no rising
     edge for 100 us).
   - 32.3.3, 32.3.4: frames of a start bit (0), 8 data bits LSB first, even parity and two stop
     bits; changed on the falling edge of PDI_CLK, sampled on the rising edge; IDLE is high,
     BREAK 12 low bits.
   - 32.3.6, 32.5.4: a parity error or a low stop bit puts the PDI in ERROR state, where it stays
     until a BREAK, which brings it back to receiving.
   - 32.3.7: changing from receiving to transmitting, the PDI first sends the guard time of IDLE
     bits (CTRL.GUARDTIME, Table 32-1: 128 at reset); no guard time the other way.
   - 32.5.6, Figure 32-14: the instructions LDS, LD, STS, ST, LDCS, STCS, REPEAT and KEY, with
     their address, data and pointer fields; multi-byte values least significant byte first
     (32.6.2); REPEAT n makes the next instruction run n + 1 times.
   - 32.5.3 and AVR1612: KEY is followed by the 8 bytes of 0x1289AB45CDD888FF, least significant
     first; the right key sets STATUS.NVMEN (32.7.1).
   - 32.7: STATUS (NVMEN, bit 1), RESET (0x59 holds the device in reset; reading gives 1 while
     it is), CTRL (GUARDTIME).
   - The PDI bus: data memory from 0x01000000 (Figure 33-3), where the MCU's DEVID0..2 are at
     0x0090 (1E 97 46 for the ATxmega128A4U, datasheet Table 7-2) and the internal SRAM starts
     at 0x2000. It is reachable once NVMEN is set (32.5.2); before that an access is an error
     here, as the manual does not say what happens.
   Between the bytes of a response it sends [gap] IDLE bits (32.3.5 allows filler there). *)
open! Core

let key = [ 0xFF; 0x88; 0xD8; 0xCD; 0x45; 0xAB; 0x89; 0x12 ]
let reset_pulse = 50 (* 1 us, in cycles at 50 MHz *)
let first_clock_within = 5000 (* 100 us *)
let inactive_after = 5000 (* no rising edge for 100 us: slower than 10 kHz *)
let guard_bits = [| 128; 64; 32; 16; 8; 4; 2; 2 |]

type phase =
  | Off of int option (* DATA high, with CLK high, since this cycle *)
  | Enabling of int * int (* the reset function went off in this cycle; IDLE clocks seen *)
  | On
  | Error

type t =
  { mutable phase : phase
  ; mutable drive : int option (* what the device drives on PDI_DATA *)
  ; mutable last_clk : int
  ; mutable last_rise : int option
  ; mutable last_fall : int option
  ; mutable highs : int list
  ; mutable lows : int list
  ; mutable bits : int list (* the frame being received, newest first *)
  ; mutable zeros : int (* low bits in a row *)
  ; tx : int Queue.t (* bits still to send, one a falling edge *)
  ; mutable sending : bool
  ; need : (int * (int list -> unit)) Queue.t (* operand groups still to come *)
  ; mutable got : int list (* bytes of the current group, newest first *)
  ; mutable repeat : int
  ; mutable ptr : int
  ; mutable status : int
  ; mutable reset_reg : int
  ; mutable ctrl : int
  ; mem : (int, int) Hashtbl.t
  ; gap : int
  (* what happened *)
  ; mutable errors : string list
  ; mutable insns : int list
  ; mutable prog : int list (* operand and data items from the programmer, as numbers *)
  ; mutable dev : int list (* data items the device sent *)
  ; mutable guards : int list
  ; mutable breaks : int
  ; mutable resets : int
  ; mutable enabled_at : int list
  ; mutable both_drove : int
  }

let create ?(gap = 0) () =
  let mem = Hashtbl.create (module Int) in
  List.iteri [ 0x1E; 0x97; 0x46 ] ~f:(fun i v -> Hashtbl.set mem ~key:(0x01000090 + i) ~data:v);
  { phase = Off None; drive = None; last_clk = 0; last_rise = None; last_fall = None; highs = []; lows = []
  ; bits = []; zeros = 0; tx = Queue.create (); sending = false; need = Queue.create (); got = []
  ; repeat = 0; ptr = 0; status = 0; reset_reg = 0; ctrl = 0; mem; gap; errors = []; insns = []; prog = []
  ; dev = []; guards = []; breaks = 0; resets = 0; enabled_at = []; both_drove = 0 }
;;

let err t s = t.errors <- s :: t.errors
let le bytes = List.foldi bytes ~init:0 ~f:(fun i acc b -> acc lor (b lsl (8 * i)))
let bytes_of v n = List.init n ~f:(fun i -> (v lsr (8 * i)) land 0xff)
let parity v = Int.popcount (v land 0xff) land 1

let bus t addr =
  if t.status land 2 = 0 then err t (sprintf "PDI bus access at %08x before the key" addr);
  addr land 0xFFFFFFFF
;;

let read t addr =
  let a = bus t addr in
  if a >= 0x01000000 + 0x2000 && a < 0x01000000 + 0x4000 || Hashtbl.mem t.mem a
  then Option.value (Hashtbl.find t.mem a) ~default:0
  else (
    err t (sprintf "read of %08x, not modelled" a);
    0)
;;

let write t addr v =
  let a = bus t addr in
  if a >= 0x01000000 + 0x2000 && a < 0x01000000 + 0x4000
  then Hashtbl.set t.mem ~key:a ~data:v
  else err t (sprintf "write of %08x, not modelled" a)
;;

(* a response: its bytes as frames, after the guard time if this starts the transmission *)
let respond t bytes =
  t.dev <- le bytes :: t.dev;
  if Queue.is_empty t.tx
  then (
    let g = guard_bits.(t.ctrl land 7) in
    t.guards <- g :: t.guards;
    for _ = 1 to g do
      Queue.enqueue t.tx 1
    done)
  else
    for _ = 1 to t.gap do
      Queue.enqueue t.tx 1
    done;
  List.iteri bytes ~f:(fun i b ->
    if i > 0 then for _ = 1 to t.gap do Queue.enqueue t.tx 1 done;
    Queue.enqueue t.tx 0;
    for k = 0 to 7 do
      Queue.enqueue t.tx ((b lsr k) land 1)
    done;
    Queue.enqueue t.tx (parity b);
    Queue.enqueue t.tx 1;
    Queue.enqueue t.tx 1)
;;

let want t n f = Queue.enqueue t.need (n, f)

let cs_read t a =
  match a with
  | 0 -> t.status
  | 1 -> if t.reset_reg = 0x59 then 1 else 0
  | 2 -> t.ctrl
  | _ ->
    err t (sprintf "LDCS of reserved register %d" a);
    0
;;

let cs_write t a v =
  match a with
  | 0 -> if v land 2 = 0 then t.status <- t.status land lnot 2
  | 1 -> t.reset_reg <- v
  | 2 -> t.ctrl <- v land 7
  | _ -> err t (sprintf "STCS of reserved register %d" a)
;;

(* the pointer after loading [n] bytes into it: those bytes change, the rest stay *)
let load_ptr t bytes =
  let n = List.length bytes in
  let mask = (1 lsl (8 * n)) - 1 in
  t.ptr <- t.ptr land lnot mask lor le bytes
;;

let opcode t op =
  t.insns <- op :: t.insns;
  let times = t.repeat + 1 in
  let size_a = ((op lsr 2) land 3) + 1
  and size_b = (op land 3) + 1 in
  let prog bytes = t.prog <- le bytes :: t.prog in
  (match op lsr 5 with
   | 0 ->
     (* LDS *)
     want t size_a (fun a ->
       prog a;
       load_ptr t a;
       respond t (List.init size_b ~f:(fun i -> read t (t.ptr + i))))
   | 2 ->
     (* STS *)
     want t size_a (fun a ->
       prog a;
       load_ptr t a);
     want t size_b (fun d ->
       prog d;
       List.iteri d ~f:(fun i v -> write t (t.ptr + i) v))
   | 1 ->
     (* LD *)
     let mode = (op lsr 2) land 3 in
     for _ = 1 to times do
       match mode with
       | 0 | 1 ->
         let v = List.init size_b ~f:(fun i -> read t (t.ptr + i)) in
         if mode = 1 then t.ptr <- t.ptr + size_b;
         respond t v
       | 2 -> respond t (bytes_of t.ptr size_b)
       | _ -> err t "LD ptr++ (reserved)"
     done
   | 3 ->
     (* ST *)
     let mode = (op lsr 2) land 3 in
     for _ = 1 to times do
       want t size_b (fun d ->
         prog d;
         match mode with
         | 0 | 1 ->
           List.iteri d ~f:(fun i v -> write t (t.ptr + i) v);
           if mode = 1 then t.ptr <- t.ptr + size_b
         | 2 -> load_ptr t d
         | _ -> err t "ST ptr++ (reserved)")
     done
   | 4 -> respond t [ cs_read t (op land 15) ]
   | 6 ->
     want t 1 (fun d ->
       prog d;
       cs_write t (op land 15) (List.hd_exn d))
   | 5 ->
     (* REPEAT: its count applies to the next instruction *)
     want t size_b (fun d ->
       prog d;
       t.repeat <- le d)
   | _ ->
     (* KEY: the 8 key bytes; it also overrides the repeat counter *)
     want t 8 (fun d ->
       prog d;
       if [%equal: int list] d key then t.status <- t.status lor 2 else err t "wrong key"));
  if op lsr 5 <> 5 then t.repeat <- 0
;;

let byte t b =
  match Queue.peek t.need with
  | None -> opcode t b
  | Some (n, f) ->
    t.got <- b :: t.got;
    if List.length t.got = n
    then (
      ignore (Queue.dequeue_exn t.need : int * (int list -> unit));
      let g = List.rev t.got in
      t.got <- [];
      f g)
;;

let abort t =
  Queue.clear t.need;
  t.got <- [];
  t.repeat <- 0;
  t.bits <- []
;;

(* a bit sampled on a rising edge while receiving *)
let rx_bit t c v =
  t.zeros <- (if v = 0 then t.zeros + 1 else 0);
  if t.zeros = 12
  then (
    (* BREAK, in any state *)
    t.breaks <- t.breaks + 1;
    abort t;
    t.phase <- On)
  else if Poly.equal t.phase On
  then
    if List.is_empty t.bits && v = 1
    then () (* IDLE *)
    else (
      t.bits <- v :: t.bits;
      if List.length t.bits = 12
      then (
        let f = Array.of_list (List.rev t.bits) in
        t.bits <- [];
        let d = List.foldi (Array.to_list (Array.sub f ~pos:1 ~len:8)) ~init:0 ~f:(fun k acc b -> acc lor (b lsl k)) in
        if f.(9) <> parity d
        then (
          err t (sprintf "parity error at cycle %d" c);
          t.phase <- Error)
        else if f.(10) = 0 || f.(11) = 0
        then (
          if t.zeros < 12 then err t (sprintf "frame error at cycle %d" c);
          t.phase <- Error)
        else byte t d))
;;

(* one cycle: PDI_CLK and the line as they are now *)
let step t ~cycle:c ~clk ~line ~chip_drives =
  if chip_drives && Option.is_some t.drive then t.both_drove <- t.both_drove + 1;
  let rise = t.last_clk = 0 && clk = 1
  and fall = t.last_clk = 1 && clk = 0 in
  t.last_clk <- clk;
  (* the clock's high and low times, once the PDI is on *)
  let on = match t.phase with On | Error -> true | Off _ | Enabling _ -> false in
  if rise then (if on then Option.iter t.last_fall ~f:(fun f -> t.lows <- (c - f) :: t.lows); t.last_rise <- Some c);
  if fall then (if on then Option.iter t.last_rise ~f:(fun r -> t.highs <- (c - r) :: t.highs); t.last_fall <- Some c);
  match t.phase with
  | Off high_since ->
    if fall then t.resets <- t.resets + 1;
    if clk = 1 && line = 1
    then (
      let since = Option.value high_since ~default:c in
      t.phase <- (if c - since >= reset_pulse then Enabling (c, 0) else Off (Some since)))
    else t.phase <- Off None
  | Enabling (since, n) ->
    if rise && line = 1
    then (
      if n + 1 = 16
      then (
        t.phase <- On;
        t.enabled_at <- c :: t.enabled_at)
      else t.phase <- Enabling (since, n + 1))
    else if (rise && line = 0) || (n = 0 && c - since > first_clock_within)
    then t.phase <- Off None
  | On | Error ->
    if Option.value_map t.last_rise ~default:false ~f:(fun r -> c - r > inactive_after)
    then (
      err t (sprintf "PDI disabled by inactivity at cycle %d" c);
      t.phase <- Off None;
      t.drive <- None;
      Queue.clear t.tx)
    else if t.sending
    then (
      if fall
      then (
        match Queue.dequeue t.tx with
        | Some b -> t.drive <- Some b
        | None ->
          (* done: back to receiving, no guard time *)
          t.sending <- false;
          t.drive <- None))
    else if rise
    then (
      rx_bit t c line;
      (* a response is ready: transmit from the next falling edge *)
      if not (Queue.is_empty t.tx) then t.sending <- true)
;;
