(* The STM8 side of SWIM, written from ST's UM0470 "STM8 SWIM communication protocol and debug
   module" (DocID14024 Rev 4), with the HSI accuracy of the STM8S003 datasheet (DS7147 Rev 10).

   - The line is open drain with a pull-up (UM0470 2, 3.9): it is low when either side pulls it.
   - Entry (3.2): "the SWIM pin must be forced low during a period of 16 us", then "four pulses at
     1 kHz followed by four pulses at 2 kHz"; "After this delay, the SWIM sends a synchronization
     frame ... of 128 x SWIM clocks periods with the SWIM line at 0"; then "the SWIM line must be
     released at 1 ... (at least 300 ns)" before the host's first command. UM0470 gives no
     tolerance for the entry pulses, and not whether a pulse starts with its low or its high half;
     this model takes the first low from 12 to 20 us, then eight low halves of 450 to 550 us four
     times and 225 to 275 us four times, with the high halves between them the same, the one
     between the two groups either (my choices, said where the result is reported).
   - Bits (3.3): return to zero, one per falling edge. Low speed: "2 pulses at '0' followed by 20
     pulses at '1' for '1' value", "20 pulses at '0' followed by 2 pulses at '1' for '0' value";
     the receiver decodes "'1' when the number of consecutive samples at '0' is less or equal to
     8" and "'0' when ... greater or equal to 9". High speed: 10 clocks a bit, 2 or 8 low,
     thresholds 4 and 5. This model samples the line once per SWIM clock, free running, and
     decodes the host's bits exactly that way.
   - The SWIM clock: "SWIM clock is at HSI/2 = 8 Mhz" (3.2 item 8), but the pin table is given
     "for HSI = 10 MHz" with a "100 ns" sampling period (3.9). The clock period is a parameter;
     the tests use both, and the datasheet's +-5% for a factory-trimmed HSI.
   - Frames (3.4): host to target, "Header: 1 bit at '0'", "b2-b0: 3-bit command", "pb: parity bit:
     XOR between all b(i)", then the ack "sent by the device" ('1', or '0' for a NACK on a parity
     error); data from the host the same with 8 bits. Target to host: "Header: 1 bit at '1'",
     8 bits, parity, and the ack sent by the host. Most significant bit first (Figures 8, 9).
   - Commands (3.5): SRST 000, ROTF 001, WOTF 010; ROTF and WOTF take N (1 to 255) and the
     address @E @H @L, then N data bytes ("D[@] ... D[@+N]", read here as consecutive addresses).
     "If the host sends a NACK to a data byte, the device will send the same byte again." For a
     WOTF byte not yet written, the next one gets a NACK and "the host must send D [i+1] again
     until it is acknowledged".
   - SWIM_CSR at 7F80h (3.10.1): bit 5 SWIM_DM ("0: The SWIM can access only the SWIM_CSR
     register"), bit 4 HS ("The speed change occurs when the communication is IDLE"), bit 1 HSIT
     (read only; "the SWIM must remain in low speed mode" while it is 0).
   - Communication reset (3.6): low "for more than 64 x SWIM clocks periods" resets the state
     machine and the speed to low, and the target answers with the synchronization frame.

   UM0470 gives no time for the target's answers; the delays here are parameters, and a host has
   to wait for the target's edges rather than count on them. *)
open! Core

type speed =
  | Low
  | High

type rx =
  | Idle
  | Command of int * int (* bits so far, count *)
  | Header_byte (* expecting a host data frame's header *)
  | Byte of int * int
  | Host_ack (* expecting the host's ack after a byte the target sent *)

type t =
  { clk : float (* SWIM clock period, in 20 ns cycles *)
  ; ack_delay : int (* SWIM clocks from the end of the host's bit to the target's ack bit *)
  ; early : bool (* the ack counted from the end of the host's low, not of its bit slot *)
  ; read_delay : int (* SWIM clocks from the end of an ack to the next byte the target sends *)
  ; entry_delay : int (* cycles from the end of the entry sequence to the sync frame *)
  ; mem : (int, int) Hashtbl.t
  ; mutable hsit : bool
  ; mutable nack_once : int list (* WOTF data byte numbers (from 0) to NACK the first time *)
  (* the line *)
  ; mutable line : int
  ; mutable target_low : bool
  ; mutable host_was_low : bool
  ; mutable fall : int
  ; mutable rise : int
  (* entry *)
  ; mutable active : bool
  ; mutable first_low : int option (* width of the 16 us pulse, once seen *)
  ; mutable pulses : (int * int) list (* (fall, rise) after it, newest first *)
  ; mutable entry_report : string
  ; mutable sync_end : int option
  ; mutable first_command : int option
  (* receiving *)
  ; mutable next_sample : float
  ; mutable lows : int
  ; mutable reset_seen : bool
  ; mutable rx : rx
  ; mutable speed : speed
  ; mutable pending_hs : bool option
  ; mutable cmd : int
  ; mutable params : int list (* N, @E, @H, @L as received, newest first *)
  ; mutable count : int (* data bytes done *)
  ; mutable sending : int option (* the byte being sent, for a resend *)
  (* sending: (start, low, length) of each bit or sync frame still to go, in cycles *)
  ; mutable tx : (float * float * float) list
  ; mutable tx_end : float
  (* what happened *)
  ; mutable log : string list (* newest first: commands and data *)
  ; mutable errors : string list
  ; mutable host_one : int * int (* min, max cycles low of a host '1' *)
  ; mutable host_zero : int * int
  ; mutable host_lows : (string * int) list (* distinct (speed and bit, cycles low) of the host's bits *)
  ; mutable acks_to_host : int
  ; mutable nacks_to_host : int
  ; mutable host_nacks : int
  }

let create ?(ack_delay = 2) ?(early = false) ?(read_delay = 8) ?(entry_delay = 2500) ?(hsit = true)
    ~clk_ns ()
  =
  { clk = clk_ns /. 20.
  ; ack_delay
  ; early
  ; read_delay
  ; entry_delay
  ; mem = Hashtbl.create (module Int)
  ; hsit
  ; nack_once = []
  ; line = 1
  ; target_low = false
  ; host_was_low = false
  ; fall = 0
  ; rise = 0
  ; active = false
  ; first_low = None
  ; pulses = []
  ; entry_report = "no entry sequence"
  ; sync_end = None
  ; first_command = None
  ; next_sample = 0.
  ; lows = 0
  ; reset_seen = false
  ; rx = Idle
  ; speed = Low
  ; pending_hs = None
  ; cmd = 0
  ; params = []
  ; count = 0
  ; sending = None
  ; tx = []
  ; tx_end = 0.
  ; log = []
  ; errors = []
  ; host_one = Int.max_value, 0
  ; host_zero = Int.max_value, 0
  ; host_lows = []
  ; acks_to_host = 0
  ; nacks_to_host = 0
  ; host_nacks = 0
  }
;;

let csr = 0x7F80
let error t cycle fmt = ksprintf (fun s -> t.errors <- sprintf "cycle %d: %s" cycle s :: t.errors) fmt
let log t fmt = ksprintf (fun s -> t.log <- s :: t.log) fmt
let parity v = Int.popcount v land 1
let clocks_per_bit t = if Poly.equal t.speed Low then 22 else 10
let dm t = Hashtbl.find t.mem csr |> Option.value ~default:0 |> fun v -> v land 0x20 <> 0

(* queue bits to send, the first starting [delay] SWIM clocks from [now] or after what is queued *)
let send t ~now ~delay bits =
  let start = Float.max (Float.of_int now) t.tx_end +. (Float.of_int delay *. t.clk) in
  let len = Float.of_int (clocks_per_bit t) *. t.clk in
  let low1 = 2. *. t.clk
  and low0 = Float.of_int (clocks_per_bit t - 2) *. t.clk in
  let bits_t =
    List.mapi bits ~f:(fun i b ->
      start +. (Float.of_int i *. len), (if b then low1 else low0), len)
  in
  t.tx <- t.tx @ bits_t;
  t.tx_end <- start +. (Float.of_int (List.length bits) *. len)
;;

let send_sync t ~now ~delay =
  let start = Float.of_int now +. (Float.of_int delay *. t.clk) in
  let len = 128. *. t.clk in
  t.tx <- t.tx @ [ start, len, len ];
  t.tx_end <- start +. len
;;

let bits_of v n = List.init n ~f:(fun i -> (v lsr (n - 1 - i)) land 1 = 1)

let read_mem t a =
  if a = csr
  then (
    let v = Hashtbl.find t.mem csr |> Option.value ~default:0 in
    (v land lnot 0x02) lor if t.hsit then 0x02 else 0)
  else if dm t
  then Hashtbl.find t.mem a |> Option.value ~default:0
  else 0
;;

let write_mem t cycle a v =
  if a = csr
  then (
    if v land 0x10 <> 0 && not t.hsit
    then error t cycle "HS set while HSIT is 0 (the SWIM must remain in low speed mode)";
    let hs = v land 0x10 <> 0 in
    if Bool.( <> ) hs (Poly.equal t.speed High) then t.pending_hs <- Some hs;
    Hashtbl.set t.mem ~key:csr ~data:(v land 0xFD))
  else if dm t
  then Hashtbl.set t.mem ~key:a ~data:v
;;

let send_byte t ~now ~delay v =
  t.sending <- Some v;
  send t ~now ~delay ((true :: bits_of v 8) @ [ parity v = 1 ]);
  t.rx <- Host_ack
;;

let address t =
  match t.params with
  | [ l; h; e; _n ] -> (e lsl 16) lor (h lsl 8) lor l
  | _ -> 0
;;

let n_bytes t = List.last t.params |> Option.value ~default:0

let finish_command t =
  t.rx <- Idle;
  Option.iter t.pending_hs ~f:(fun hs -> t.speed <- (if hs then High else Low));
  t.pending_hs <- None
;;

(* one bit from the host, [low] cycles long *)
let host_bit t cycle ~low b =
  let lo, hi = if b then t.host_one else t.host_zero in
  let r = Int.min lo low, Int.max hi low in
  if b then t.host_one <- r else t.host_zero <- r;
  let key = sprintf "%s %d" (if Poly.equal t.speed Low then "low speed" else "high speed") (Bool.to_int b) in
  if not (List.mem t.host_lows (key, low) ~equal:Poly.equal) then t.host_lows <- (key, low) :: t.host_lows;
  (* the target's next bit: after the host's bit slot (its falling edge plus a bit of SWIM clocks,
     at the target's clock), or with [early] as soon as its low has ended *)
  let next = if t.early then cycle else t.fall + Float.to_int (Float.of_int (clocks_per_bit t) *. t.clk) in
  let ack ok =
    send t ~now:next ~delay:t.ack_delay [ ok ];
    if ok then t.acks_to_host <- t.acks_to_host + 1 else t.nacks_to_host <- t.nacks_to_host + 1
  in
  match t.rx with
  | Idle ->
    if b
    then error t cycle "a header bit at '1' from the host"
    else (
      if Option.is_none t.first_command then t.first_command <- Some t.fall;
      t.rx <- Command (0, 0))
  | Command (v, 3) ->
    let ok = Bool.equal b (parity v = 1) in
    ack ok;
    if not ok
    then (
      error t cycle "command parity wrong";
      t.rx <- Idle)
    else (
      t.cmd <- v;
      t.params <- [];
      t.count <- 0;
      match v with
      | 0 ->
        log t "SRST%s" (if dm t then "" else " (no effect: SWIM_DM is 0)");
        t.rx <- Idle
      | 1 | 2 -> t.rx <- Header_byte
      | _ ->
        error t cycle "reserved command %d" v;
        t.rx <- Idle)
  | Command (v, k) -> t.rx <- Command ((v lsl 1) lor Bool.to_int b, k + 1)
  | Header_byte ->
    if b then error t cycle "a data header at '1' from the host" else t.rx <- Byte (0, 0)
  | Byte (v, 8) ->
    let ok = Bool.equal b (parity v = 1) in
    if not ok
    then (
      error t cycle "data parity wrong";
      ack false;
      t.rx <- Header_byte)
    else if List.length t.params < 4
    then (
      ack true;
      t.params <- v :: t.params;
      if List.length t.params = 4
      then
        if t.cmd = 1
        then (
          log t "ROTF %d at %06x" (n_bytes t) (address t);
          send_byte t ~now:cycle ~delay:t.read_delay (read_mem t (address t)))
        else (
          log t "WOTF %d at %06x" (n_bytes t) (address t);
          t.rx <- Header_byte)
      else t.rx <- Header_byte)
    else if List.mem t.nack_once t.count ~equal:Int.equal
    then (
      t.nack_once <- List.filter t.nack_once ~f:(fun k -> k <> t.count);
      ack false;
      t.rx <- Header_byte)
    else (
      ack true;
      write_mem t cycle (address t + t.count) v;
      log t "  wrote %02x" v;
      t.count <- t.count + 1;
      if t.count >= n_bytes t then finish_command t else t.rx <- Header_byte)
  | Byte (v, k) -> t.rx <- Byte ((v lsl 1) lor Bool.to_int b, k + 1)
  | Host_ack ->
    let v = Option.value t.sending ~default:0 in
    if not b
    then (
      t.host_nacks <- t.host_nacks + 1;
      send_byte t ~now:next ~delay:t.read_delay v)
    else (
      log t "  read %02x" v;
      t.count <- t.count + 1;
      if t.count >= n_bytes t
      then finish_command t
      else send_byte t ~now:next ~delay:t.read_delay (read_mem t (address t + t.count)))
;;

let check_entry t cycle =
  let p = Array.of_list (List.rev t.pulses) in
  let lows = Array.map p ~f:(fun (f, r) -> r - f) in
  let highs = Array.init 7 ~f:(fun i -> fst p.(i + 1) - snd p.(i)) in
  let slow v = v >= 22_500 && v <= 27_500 (* 450 to 550 us: half of a 1 kHz period *)
  and fast v = v >= 11_250 && v <= 13_750 (* 225 to 275 us: half of a 2 kHz period *) in
  let lows_ok = Array.for_alli lows ~f:(fun i v -> if i < 4 then slow v else fast v) in
  let highs_ok =
    Array.for_alli highs ~f:(fun i v -> if i < 3 then slow v else if i = 3 then slow v || fast v else fast v)
  in
  let us c = Float.of_int c *. 0.02 in
  let show a = String.concat ~sep:" " (Array.to_list (Array.map a ~f:(fun v -> sprintf "%.0f" (us v)))) in
  t.entry_report
  <- sprintf "first low %.1f us; lows %s us; highs between %s us"
       (us (Option.value t.first_low ~default:0)) (show lows) (show highs);
  if lows_ok && highs_ok
  then (
    t.active <- true;
    t.speed <- Low;
    t.rx <- Idle;
    t.next_sample <- Float.of_int cycle;
    (* the sync frame [entry_delay] cycles after the last pulse *)
    send_sync t ~now:(cycle + t.entry_delay) ~delay:0)
  else (
    error t cycle "entry sequence not accepted: %s" t.entry_report;
    t.first_low <- None;
    t.pulses <- [])
;;

(* [host_low]: the host pulls the line low in this cycle. Returns the line. *)
let step t ~cycle ~host_low =
  (* the target's own drive *)
  let now = Float.of_int cycle in
  t.tx <- List.drop_while t.tx ~f:(fun (s, _, len) -> Float.(now >= s + len));
  let low_now =
    match t.tx with
    | (s, low, _) :: _ -> Float.(now >= s && now < s + low)
    | _ -> false
  in
  (* inside a frame of the target's: a low of it still to come or going on. Between bits the
     line only has to be high for some time ("tib ... >0", Table 3), so once the target's last
     low has ended the host may start its next bit. *)
  let sending_now = List.exists t.tx ~f:(fun (s, low, _) -> Float.(now < s + low)) in
  t.target_low <- low_now;
  (match t.tx, t.sync_end with
   | [], None when t.active && Float.(t.tx_end > 0.) && Float.(now >= t.tx_end) ->
     t.sync_end <- Some cycle
   | _ -> ());
  if sending_now && host_low && not t.host_was_low
  then error t cycle "the host pulled the line low inside a frame the target was sending";
  t.host_was_low <- host_low;
  let line = if host_low || low_now then 0 else 1 in
  let fell = t.line = 1 && line = 0
  and rose = t.line = 0 && line = 1 in
  if fell then t.fall <- cycle;
  if rose then t.rise <- cycle;
  t.line <- line;
  if not t.active
  then (
    if rose
    then (
      let w = cycle - t.fall in
      match t.first_low with
      | None -> if w >= 600 && w <= 1000 then t.first_low <- Some w
      | Some _ ->
        t.pulses <- (t.fall, cycle) :: t.pulses;
        if List.length t.pulses = 8 then check_entry t cycle))
  else if Float.(now >= t.next_sample)
  then (
    t.next_sample <- t.next_sample +. t.clk;
    (* the receiver listens only while the target is not sending *)
    if not sending_now
    then
      if line = 0
      then (
        t.lows <- t.lows + 1;
        if t.lows > 64 then t.reset_seen <- true)
      else if t.lows > 0
      then (
        let lows = t.lows in
        t.lows <- 0;
        if t.reset_seen
        then (
          t.reset_seen <- false;
          log t "communication reset";
          t.speed <- Low;
          t.pending_hs <- None;
          t.rx <- Idle;
          send_sync t ~now:cycle ~delay:2)
        else (
          let one_max = if Poly.equal t.speed Low then 8 else 4 in
          host_bit t cycle ~low:(t.rise - t.fall) (lows <= one_max))));
  line
;;

let errors t = List.rev t.errors
let log_lines t = List.rev t.log
