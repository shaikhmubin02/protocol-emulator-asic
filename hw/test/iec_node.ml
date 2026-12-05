(* The other end for iec.s: a device on the Commodore serial bus (IEC), a disk drive, written from
   the Commodore 64 Programmer's Reference Guide (1982), Figure 6-4 and the SERIAL BUS TIMING
   table (pages 364-365), with the handshake in words from "How The VIC/64 Serial Bus Works"
   (COMPUTE!, July 1983) and the command bytes from Commodore's C64 KERNAL source (LISTEN is the
   device number OR $20, TALK OR $40, UNLISTEN $3F, UNTALK $5F; a secondary address OR $60, for a
   CLOSE OR $E0, for an OPEN OR $F0). Not from the firmware.
   - Three open-collector lines, ATN, CLK and DATA, pulled up: a line is "true" (low) if any
     device pulls it, "false" (high) only if none does. Normally only the computer pulls ATN.
   - A byte: the talker holds CLK true, each listener DATA true. The talker releases CLK: ready to
     send. Each listener, when it is ready, releases DATA: ready for data. The talker pulls CLK
     true again within 200 us (Tne). If it waits longer, the byte is the last one (EOI): a
     listener answers by pulling DATA true for at least 60 us (Tei; 80 us for a listener other
     than the computer, note 5) and releasing it, and the talker pulls CLK true within 60 us
     (Try). Then 8 bits, least significant first: with CLK true the talker puts the bit on DATA
     (false for a 1, as the KERNAL sends it), releases CLK for the bit to be read, and pulls CLK
     true again. After the 8th it
     holds CLK true and releases DATA, and the listener accepts the byte by pulling DATA true
     within 1 ms (Tf), or it is a frame error.
   - ATN true: every device stops, lets go of CLK and becomes a listener, and must pull DATA true
     within 1 ms (Tat), or the computer reports "device not present". The bytes sent while ATN is
     true are commands, with the same handshake.
   - After TALK and a secondary address the computer turns the bus around: it holds DATA true,
     releases ATN and releases CLK; the device, seeing that, releases DATA and pulls CLK true,
     and is the talker from then on.
   This device checks ten of the table's limits on the computer's side. As a talker: the bit on
   DATA for 20 us or more before CLK is released (Ts), CLK released for 20 us or more with DATA
   steady (Tv), CLK true within 200 us of ready for data unless it is an EOI (Tne), and within
   60 us of an EOI answer (Try), 100 us or more between a byte's acceptance and the next ready to
   send (Tbb), 20 us or more from a byte's acceptance to the release of ATN (Tr), and at a
   turnaround 20 to 100 us from the release of ATN to the release of CLK (Ttk, as I read the
   figure). As a listener: each byte accepted within 1 ms (Tf), an EOI answered no sooner than
   200 us after ready for data (Tye) and held for 60 us or more (Tei). Its own times are the
   table's typical ones, or its minimums for a device other than the computer (notes 4 and 5),
   or my choice where the table gives neither: 100 us to answer ATN, 30 us before ready for data,
   20 us before it takes CLK at a turnaround. *)
open! Core

type phase =
  | Idle (* lets go of both lines *)
  | Atn_answer of int (* under ATN: pull DATA true at this cycle *)
  | Hold (* a listener holding DATA true, waiting for ready to send *)
  | Holdoff of int (* release DATA (ready for data) at this cycle *)
  | Ready_for_data of int (* DATA released at this cycle; waiting for CLK true *)
  | Eoi_ack of int (* holding DATA true for the EOI until this cycle *)
  | Eoi_wait of int (* EOI answered, DATA released at this cycle; waiting for CLK true *)
  | Bits (* reading bits *)
  | Accept of int (* pull DATA true (byte accepted) at this cycle *)
  | Turn_wait of int (* ATN released at this cycle; waiting for the computer to release CLK *)
  | Turn_ack of int (* release DATA and pull CLK at this cycle *)
  | Talk_hold of int (* holding CLK true; release it (ready to send) at this cycle *)
  | Talk_rts (* CLK released; waiting for ready for data *)
  | Talk_eoi of int (* ready for data at this cycle; waiting for the EOI answer *)
  | Talk_eoi_held of int (* the EOI answer came at this cycle; waiting for its end *)
  | Talk_start of int (* pull CLK true at this cycle *)
  | Talk_bit of int * int (* bit k; the next edge at this cycle *)
  | Talk_frame of int (* the 8th bit ended at this cycle; waiting for DATA true *)
  | Talk_end of int (* after the last byte: release CLK at this cycle *)

type t =
  { us : int (* cycles in a microsecond *)
  ; device : int
  ; talk : int -> int list (* what the device sends when it talks on a secondary address *)
  ; mutable phase : phase
  ; mutable clk_out : int (* 0: pulls the line true; 1: lets go *)
  ; mutable data_out : int
  ; mutable last_atn : int
  ; mutable last_clk : int
  ; mutable last_data : int
  ; mutable clk_true_at : int
  ; mutable clk_false_at : int
  ; mutable data_changed_at : int
  ; mutable bits : int list (* newest first *)
  ; mutable eoi : bool
  ; mutable accepted_at : int option (* when this device last accepted a byte *)
  ; mutable listening : bool
  ; mutable talking : bool
  ; mutable secondary : int option
  ; mutable sending : int list
  ; mutable sending_byte : int
  ; mutable atn_released_at : int
  ; mutable received : (bool * int * bool) list (* newest first: under ATN, byte, EOI *)
  ; mutable sent : (int * bool) list (* newest first: byte, EOI *)
  ; mutable bus : (int * bool) list (* every byte on the bus, both ways, newest first: byte, EOI *)
  ; mutable errors : string list
  ; mutable ts_min : int (* the shortest times the computer gave, in cycles *)
  ; mutable tv_min : int
  ; mutable tbb_min : int
  ; mutable tr_min : int
  ; mutable ttk : int list
  ; mutable tf_max : int
  ; mutable tye : int list
  ; mutable tei : int list
  }

let create ~us ~device ~talk =
  { us
  ; device
  ; talk
  ; phase = Idle
  ; clk_out = 1
  ; data_out = 1
  ; last_atn = 1
  ; last_clk = 1
  ; last_data = 1
  ; clk_true_at = 0
  ; clk_false_at = 0
  ; data_changed_at = 0
  ; bits = []
  ; eoi = false
  ; accepted_at = None
  ; listening = false
  ; talking = false
  ; secondary = None
  ; sending = []
  ; sending_byte = 0
  ; atn_released_at = 0
  ; received = []
  ; sent = []
  ; bus = []
  ; errors = []
  ; ts_min = Int.max_value
  ; tv_min = Int.max_value
  ; tbb_min = Int.max_value
  ; tr_min = Int.max_value
  ; ttk = []
  ; tf_max = 0
  ; tye = []
  ; tei = []
  }
;;

let err t c s = t.errors <- sprintf "cycle %d: %s" c s :: t.errors
let us t n = n * t.us

(* a command byte, received under ATN *)
let command t b =
  if b = 0x3F
  then t.listening <- false
  else if b = 0x5F
  then t.talking <- false
  else if b land 0xE0 = 0x20
  then (
    t.listening <- b land 0x1F = t.device;
    t.secondary <- None)
  else if b land 0xE0 = 0x40
  then (
    t.talking <- b land 0x1F = t.device;
    t.secondary <- None)
  else if b land 0xF0 = 0x60 || b land 0xF0 = 0xE0 || b land 0xF0 = 0xF0
  then t.secondary <- Some (b land 0x0F)
;;

(* one cycle, with the lines as they are now (1 = false, 0 = true) *)
let step t ~cycle:c ~atn ~clk ~data =
  let atn_fell = t.last_atn = 1 && atn = 0
  and atn_rose = t.last_atn = 0 && atn = 1
  and clk_fell = t.last_clk = 1 && clk = 0
  and clk_rose = t.last_clk = 0 && clk = 1 in
  if clk_fell then t.clk_true_at <- c;
  if clk_rose then t.clk_false_at <- c;
  if data <> t.last_data then t.data_changed_at <- c;
  if atn_fell
  then (
    (* every device becomes a listener and answers within 1 ms *)
    t.clk_out <- 1;
    t.data_out <- 1;
    t.phase <- Atn_answer (c + us t 100))
  else if atn_rose
  then (
    Option.iter t.accepted_at ~f:(fun a ->
      t.tr_min <- Int.min t.tr_min (c - a);
      if c - a < us t 20 then err t c "ATN released less than 20 us after the last byte (Tr)");
    t.atn_released_at <- c;
    if t.talking && Option.is_some t.secondary
    then t.phase <- Turn_wait c
    else if t.listening
    then t.phase <- Hold
    else (
      t.data_out <- 1;
      t.phase <- Idle))
  else (
    match t.phase with
    | Idle -> ()
    | Atn_answer at ->
      if c >= at
      then (
        t.data_out <- 0;
        t.phase <- Hold)
    | Hold ->
      if clk_rose
      then (
        (* ready to send *)
        Option.iter t.accepted_at ~f:(fun a ->
          t.tbb_min <- Int.min t.tbb_min (c - a);
          if c - a < us t 100 then err t c "ready to send less than 100 us after the last byte (Tbb)");
        t.phase <- Holdoff (c + us t 30))
    | Holdoff at ->
      if c >= at
      then (
        t.data_out <- 1;
        t.phase <- Ready_for_data c)
    | Ready_for_data since ->
      if clk = 0
      then (
        if c - since > us t 200 then err t c "CLK true more than 200 us after ready for data (Tne)";
        t.eoi <- false;
        t.bits <- [];
        t.phase <- Bits)
      else if c - since >= us t 250
      then (
        (* the talker is signalling EOI: answer it *)
        t.eoi <- true;
        t.data_out <- 0;
        t.phase <- Eoi_ack (c + us t 80))
    | Eoi_ack until ->
      if c >= until
      then (
        t.data_out <- 1;
        t.phase <- Eoi_wait c)
    | Eoi_wait since ->
      if clk = 0
      then (
        if c - since > us t 60 then err t c "CLK true more than 60 us after the EOI answer (Try)";
        t.bits <- [];
        t.phase <- Bits)
    | Bits ->
      if clk_rose
      then (
        (* the bit has been on DATA, with CLK true, since the later of the two changes *)
        let ts = c - Int.max t.clk_true_at t.data_changed_at in
        t.ts_min <- Int.min t.ts_min ts;
        if ts < us t 20 then err t c "a bit set up for less than 20 us (Ts)";
        t.bits <- data :: t.bits)
      else if clk = 1 && data <> t.last_data
      then err t c "DATA changed while CLK was released"
      else if clk_fell
      then (
        let tv = c - t.clk_false_at in
        t.tv_min <- Int.min t.tv_min tv;
        if tv < us t 20 then err t c "CLK released less than 20 us for a bit (Tv)";
        if List.length t.bits = 8 then t.phase <- Accept (c + us t 20))
    | Accept at ->
      if c >= at
      then (
        let b = List.foldi (List.rev t.bits) ~init:0 ~f:(fun k acc v -> acc lor (v lsl k)) in
        let under_atn = atn = 0 in
        t.received <- (under_atn, b, t.eoi) :: t.received;
        t.bus <- (b, t.eoi) :: t.bus;
        if under_atn then command t b;
        t.data_out <- 0;
        t.accepted_at <- Some c;
        t.phase <- Hold)
    | Turn_wait since ->
      if clk_rose
      then (
        let ttk = c - since in
        t.ttk <- ttk :: t.ttk;
        if ttk < us t 20 || ttk > us t 100
        then err t c "CLK released outside 20 to 100 us after ATN (Ttk)";
        t.phase <- Turn_ack (c + us t 20))
    | Turn_ack at ->
      if c >= at
      then (
        t.data_out <- 1;
        t.clk_out <- 0;
        t.sending <- t.talk (Option.value_exn t.secondary);
        t.accepted_at <- None;
        t.phase <- Talk_hold (c + us t 100))
    | Talk_hold at ->
      if c >= at
      then (
        match t.sending with
        | [] -> t.phase <- Idle
        | b :: rest ->
          t.sending_byte <- b;
          t.sending <- rest;
          t.clk_out <- 1;
          t.phase <- Talk_rts)
    | Talk_rts ->
      if data = 1
      then
        if List.is_empty t.sending
        then t.phase <- Talk_eoi c
        else t.phase <- Talk_start (c + us t 40)
    | Talk_eoi since ->
      if data = 0
      then (
        let tye = c - since in
        t.tye <- tye :: t.tye;
        if tye < us t 200 then err t c "EOI answered less than 200 us after ready for data (Tye)";
        t.phase <- Talk_eoi_held c)
      else if c - since > us t 1000
      then (
        err t c "no EOI answer within 1 ms";
        t.phase <- Idle)
    | Talk_eoi_held since ->
      if data = 1
      then (
        let tei = c - since in
        t.tei <- tei :: t.tei;
        if tei < us t 60 then err t c "EOI answer held less than 60 us (Tei)";
        t.phase <- Talk_start (c + us t 30))
    | Talk_start at ->
      if c >= at
      then (
        (* CLK true, and the first bit on DATA *)
        t.clk_out <- 0;
        t.data_out <- t.sending_byte land 1;
        t.phase <- Talk_bit (0, c + us t 70))
    | Talk_bit (k, at) ->
      if c >= at
      then
        if t.clk_out = 0
        then (
          (* the bit has been on DATA; release CLK for it to be read *)
          t.clk_out <- 1;
          t.phase <- Talk_bit (k, c + us t 60))
        else (
          t.clk_out <- 0;
          if k = 7
          then (
            t.data_out <- 1;
            t.phase <- Talk_frame c)
          else (
            t.data_out <- (t.sending_byte lsr (k + 1)) land 1;
            t.phase <- Talk_bit (k + 1, c + us t 70)))
    | Talk_frame since ->
      if data = 0
      then (
        t.tf_max <- Int.max t.tf_max (c - since);
        t.sent <- (t.sending_byte, List.is_empty t.sending) :: t.sent;
        t.bus <- (t.sending_byte, List.is_empty t.sending) :: t.bus;
        if List.is_empty t.sending
        then t.phase <- Talk_end (c + us t 60)
        else t.phase <- Talk_hold (c + us t 100))
      else if c - since > us t 1000
      then (
        err t c "byte not accepted within 1 ms (Tf)";
        t.phase <- Idle)
    | Talk_end at ->
      if c >= at
      then (
        t.clk_out <- 1;
        t.phase <- Idle));
  t.last_atn <- atn;
  t.last_clk <- clk;
  t.last_data <- data
;;
