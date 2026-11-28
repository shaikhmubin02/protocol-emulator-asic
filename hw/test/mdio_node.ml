(* A PHY's management interface, written from IEEE 802.3 clause 22 (22.2.2.13, 22.2.4, 22.3.4):
   the station drives MDC; frames are a preamble of 32 ones, start 01, op 01 (write) or 10 (read),
   a 5-bit PHY address, a 5-bit register address, a 2-bit turnaround and 16 data bits, MSB first.
   The PHY takes MDIO on the rising edge of MDC. In a read addressed to it, the PHY drives a 0 in
   the second turnaround bit and then the 16 data bits, each between 0 and 300 ns after a rising
   edge of MDC (this one takes 200 ns), and lets go after the last. A frame for another PHY address
   is ignored. Registers 1 to 3 (status and the PHY identifier) are read-only.

   It also measures the station's side: MDC's period and its high and low times (at least 400,
   160 and 160 ns), and that MDIO, while the station drives it, is steady from before each rising
   edge of MDC to after it. *)
open! Core

type frame =
  { write : bool
  ; phy : int
  ; reg : int
  ; data : int
  }

type t =
  { addr : int
  ; regs : int array
  ; delay : int (* cycles from a rising edge of MDC to the PHY's next bit *)
  ; mutable ones : int
  ; mutable state : [ `Idle | `Start | `Header of int * int | `Ta of int * int * int | `Data of int * int * int * int ]
  ; mutable drive : int option
  ; mutable schedule : (int * int option) list (* (cycle, what to drive from then on) *)
  ; mutable frames : frame list
  ; mutable errors : string list
  ; mutable last_mdc : int
  ; mutable rises : int list
  ; mutable falls : int list
  ; mutable last_line : int
  ; mutable last_change : int
  ; mutable min_setup : int
  ; mutable hold_bad : int
  }

let create ~addr ~delay =
  let regs = Array.create ~len:32 0 in
  regs.(0) <- 0x3100;
  regs.(1) <- 0x782D;
  regs.(2) <- 0x0007;
  regs.(3) <- 0xC0F1;
  regs.(4) <- 0x01E1;
  { addr; regs; delay; ones = 0; state = `Idle; drive = None; schedule = []; frames = []; errors = []
  ; last_mdc = 0; rises = []; falls = []; last_line = 1; last_change = 0; min_setup = Int.max_value
  ; hold_bad = 0 }
;;

let read_only reg = reg >= 1 && reg <= 3

(* One cycle: [mdc] and [line] as they are now, [station_drives] whether the station drives MDIO.
   Returns what the PHY drives this cycle. *)
let step t ~cycle ~mdc ~line ~station_drives =
  (* scheduled changes of the PHY's own drive *)
  let now, later = List.partition_tf t.schedule ~f:(fun (c, _) -> c <= cycle) in
  List.iter now ~f:(fun (_, d) -> t.drive <- d);
  t.schedule <- later;
  let rising = mdc = 1 && t.last_mdc = 0
  and changed = line <> t.last_line in
  if mdc = 0 && t.last_mdc = 1 then t.falls <- cycle :: t.falls;
  (* setup: the line steady since before the edge; hold: no change in the edge's own cycle *)
  if rising && station_drives
  then (
    t.min_setup <- Int.min t.min_setup (cycle - t.last_change);
    if changed then t.hold_bad <- t.hold_bad + 1);
  if changed then t.last_change <- cycle;
  if rising
  then (
    t.rises <- cycle :: t.rises;
    (* the bit, as it stood just before the edge *)
    let b = t.last_line in
    let after d = t.schedule <- t.schedule @ [ cycle + t.delay, d ] in
    match t.state with
    | `Idle ->
      if b = 1
      then t.ones <- t.ones + 1
      else (
        if t.ones >= 32 then t.state <- `Start;
        t.ones <- 0)
    | `Start -> t.state <- (if b = 1 then `Header (0, 0) else `Idle)
    | `Header (n, v) ->
      let v = (v lsl 1) lor b in
      if n + 1 < 12
      then t.state <- `Header (n + 1, v)
      else (
        let op = v lsr 10
        and phy = (v lsr 5) land 31
        and reg = v land 31 in
        if phy <> t.addr || (op <> 1 && op <> 2)
        then t.state <- `Idle
        else t.state <- `Ta (0, op, reg))
    | `Ta (n, op, reg) ->
      if op = 2
      then (
        if n = 0
        then (
          (* the first turnaround bit is over: drive the second, a 0 *)
          after (Some 0);
          t.state <- `Ta (1, op, reg))
        else (
          (* then the data, MSB first *)
          after (Some ((t.regs.(reg) lsr 15) land 1));
          t.state <- `Data (0, op, reg, 0)))
      else (
        let want = if n = 0 then 1 else 0 in
        if b <> want then t.errors <- sprintf "write turnaround bit %d was %d" n b :: t.errors;
        t.state <- (if n = 0 then `Ta (1, op, reg) else `Data (0, op, reg, 0)))
    | `Data (n, op, reg, v) ->
      if op = 2
      then (
        (* the station takes data bit 15 - n on this edge; send the next, or let go *)
        if n + 1 < 16
        then (
          after (Some ((t.regs.(reg) lsr (14 - n)) land 1));
          t.state <- `Data (n + 1, op, reg, v))
        else (
          after None;
          t.frames <- { write = false; phy = t.addr; reg; data = t.regs.(reg) } :: t.frames;
          t.state <- `Idle))
      else (
        let v = (v lsl 1) lor b in
        if n + 1 < 16
        then t.state <- `Data (n + 1, op, reg, v)
        else (
          if not (read_only reg) then t.regs.(reg) <- v;
          t.frames <- { write = true; phy = t.addr; reg; data = v } :: t.frames;
          t.state <- `Idle)));
  t.last_mdc <- mdc;
  t.last_line <- line;
  if station_drives && Option.is_some t.drive then t.errors <- sprintf "cycle %d: both drive MDIO" cycle :: t.errors;
  t.drive
;;
