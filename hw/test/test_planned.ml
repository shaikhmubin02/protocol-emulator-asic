(* The last protocols of the planned list in docs/post-freeze/pool.md, written after the RTL
   freeze like the others: firmware only, each run on the engine RTL in lockstep with the model
   against a model of the other end written from the protocol's description. *)
open! Core
open Pemu


(* ---------------- DShot ---------------- *)

(* dshot.s with the timing of one speed: the same program, other constants *)
let dshot_program (t0h, t0l, t1h, t1l) =
  let src = In_channel.read_all "../firmware/dshot.s" in
  let set name v s =
    let pattern = sprintf ".equ %s " name in
    let i = String.substr_index_exn s ~pattern in
    let j = String.index_from_exn s i '\n' in
    String.sub s ~pos:0 ~len:i ^ sprintf ".equ %s %d" name v ^ String.subo s ~pos:j
  in
  let src = src |> set "T0H" t0h |> set "T0L" t0l |> set "T1H" t1h |> set "T1L" t1l in
  match Asm.assemble src with
  | Ok w -> w
  | Error e -> failwith e
;;

(* (name, bit time in ns, cycle counts at 50 MHz) *)
let dshot_speeds =
  [ "DShot600", 1667, (31, 52, 62, 21); "DShot300", 3333, (63, 104, 125, 42); "DShot150", 6667, (125, 208, 250, 83) ]
;;

(* disarmed, commands with and without a telemetry request, the lowest and highest throttle *)
let dshot_values = [ 0, false; 1, true; 47, false; 48, false; 1000, false; 1046, true; 2047, false; 2047, true ]

let%expect_test "dshot.s: DShot600, 300 and 150 frames read by an ESC written from the DShot description" =
  List.iter dshot_speeds ~f:(fun (name, bit_ns, timing) ->
    let ls = Lockstep.create (dshot_program timing) in
    let pending =
      Queue.of_list (List.map dshot_values ~f:(fun (t, telem) -> (t lsl 1) lor Bool.to_int telem))
    in
    let cycles = (List.length dshot_values + 1) * 20 * (bit_ns / 20) in
    let line = Array.create ~len:cycles 0 in
    for c = 0 to cycles - 1 do
      let send = Queue.peek pending in
      let _, wrote = Lockstep.step ?send ls Model.Pads.zero in
      if wrote then ignore (Queue.dequeue_exn pending : int);
      line.(c) <- Lockstep.uo ls land 1
    done;
    let r = Dshot_node.read ~ns_per_cycle:20. ~bit_ns line in
    if not (List.is_empty r.errors) then raise_s [%message name (r.errors : string list)];
    let got = List.map r.frames ~f:(fun f -> f.throttle, f.telemetry) in
    if not ([%equal: (int * bool) list] got dshot_values)
    then raise_s [%message name (got : (int * bool) list)];
    let all_ok = List.for_all r.frames ~f:(fun f -> f.checksum_ok) in
    let pct l f = 100. *. f l in
    let lo l = List.reduce_exn l ~f:Float.min in
    let us c = Float.of_int c *. 0.02 in
    printf "%s: %d frames, checksums %s: %s\n" name (List.length r.frames)
      (if all_ok then "good" else "BAD")
      (String.concat ~sep:" "
         (List.map r.frames ~f:(fun f -> sprintf "%d%s" f.throttle (if f.telemetry then "t" else ""))));
    printf "  bit %.2f to %.2f us (standard %.2f); a 1 high %.1f%%, a 0 high %.1f%%; at least %.1f bit times low between frames\n"
      (us (List.reduce_exn r.periods ~f:Int.min))
      (us (List.reduce_exn r.periods ~f:Int.max))
      (Float.of_int bit_ns /. 1000.)
      (pct r.high_one lo) (pct r.high_zero lo) (lo r.gaps));
  [%expect {|
    DShot600: 8 frames, checksums good: 0 1t 47 48 1000 1046t 2047 2047t
      bit 1.66 to 1.66 us (standard 1.67); a 1 high 74.4%, a 0 high 37.2%; at least 2.5 bit times low between frames
    DShot300: 8 frames, checksums good: 0 1t 47 48 1000 1046t 2047 2047t
      bit 3.34 to 3.34 us (standard 3.33); a 1 high 74.9%, a 0 high 37.7%; at least 2.4 bit times low between frames
    DShot150: 8 frames, checksums good: 0 1t 47 48 1000 1046t 2047 2047t
      bit 6.66 to 6.66 us (standard 6.67); a 1 high 75.0%, a 0 high 37.5%; at least 2.3 bit times low between frames
    |}]
;;

(* ---------------- I2S ---------------- *)

let%expect_test "i2s_tx.s: 16-bit stereo at 48 kHz from a 50 MHz clock, within the timing limits of the I2S specification, read by a receiver written from it" =
  let ls = Lockstep.create (Post_util.load "i2s_tx.s") in
  Lockstep.record ls ~ns_per_cycle:20. "i2s_tx";
  let step = 0x0123 in
  let pending = Queue.of_list [ step ] in
  let cycles = 45_000 in
  let bclk = Array.create ~len:cycles 0
  and ws = Array.create ~len:cycles 0
  and sd = Array.create ~len:cycles 0 in
  for c = 0 to cycles - 1 do
    let send = Queue.peek pending in
    let _, wrote = Lockstep.step ?send ls Model.Pads.zero in
    if wrote then ignore (Queue.dequeue_exn pending : int);
    let uo = Lockstep.uo ls in
    bclk.(c) <- uo land 1;
    ws.(c) <- (uo lsr 1) land 1;
    sd.(c) <- (uo lsr 2) land 1
  done;
  let r = I2s_node.read ~bclk ~ws ~sd in
  let left = List.filter_map r.words ~f:(fun (right, v) -> if right then None else Some v)
  and right = List.filter_map r.words ~f:(fun (right, v) -> if right then Some v else None) in
  let steps l = List.map2_exn (List.drop_last_exn l) (List.tl_exn l) ~f:(fun a b -> (b - a) land 0xFFFF) in
  let all_equal l v = List.for_all l ~f:(fun x -> x = v) in
  let mn l = List.reduce_exn l ~f:Int.min
  and mx l = List.reduce_exn l ~f:Int.max in
  let mean l = Float.of_int (List.sum (module Int) l ~f:Fn.id) /. Float.of_int (List.length l) in
  printf "%d left and %d right words, %s bits each\n" (List.length left) (List.length right)
    (String.concat ~sep:"/" (List.map (List.dedup_and_sort r.lengths ~compare:Int.compare) ~f:Int.to_string));
  printf "left rises by %s, right falls by %s, every frame\n"
    (if all_equal (steps left) step then sprintf "0x%04x" step else "SOMETHING ELSE")
    (if all_equal (steps right) ((0x10000 - step) land 0xFFFF) then sprintf "0x%04x" step else "SOMETHING ELSE");
  printf "BCLK %.4f MHz (periods %d to %d cycles, high %d to %d); sample rate %.3f kHz\n"
    (50. /. mean r.periods) (mn r.periods) (mx r.periods) (mn r.highs) (mx r.highs)
    (50_000. /. mean r.frames);
  printf "SD and WS steady for at least %d cycles before every rising edge\n" r.min_setup;
  (* the I2S specification (1996), figure 2 and table 1: a transmitter that makes the clock keeps
     it high and low for 0.35 Ttr at least (Ttr its shortest allowed period; here the longest
     period, which is stricter), and changes SD and WS no later than 0.8 T after a rising edge, so
     they are steady 0.2 T before the next. A low lasts at least the shortest period less the
     longest high. *)
  let t = Float.of_int (mx r.periods)
  and high = Float.of_int (mn r.highs)
  and low = Float.of_int (mn r.periods - mx r.highs)
  and setup = Float.of_int r.min_setup in
  let ok = Float.(high >= 0.35 * t && low >= 0.35 * t && setup >= 0.2 * t) in
  printf "I2S transmitter timing (high and low 0.35 T, SD and WS steady 0.2 T before a rising edge, at least): %s\n"
    (if ok then "met" else "NOT MET");
  (* the first 16 words in the order they were sent, right and left in turn *)
  Lockstep.note ls "words" (List.map (List.take r.words 16) ~f:snd);
  [%expect {|
    42 left and 43 right words, 16 bits each
    left rises by 0x0123, right falls by 0x0123, every frame
    BCLK 1.5359 MHz (periods 32 to 33 cycles, high 16 to 17); sample rate 47.997 kHz
    SD and WS steady for at least 13 cycles before every rising edge
    I2S transmitter timing (high and low 0.35 T, SD and WS steady 0.2 T before a rising edge, at least): met
    |}]
;;

(* ---------------- MDIO ---------------- *)

let mdio_write phy reg data = [ (1 lsl 10) lor (phy lsl 5) lor reg; data ]
let mdio_read phy reg = [ (2 lsl 10) lor (phy lsl 5) lor reg ]

let%expect_test "mdio.s: clause 22 reads and writes to a PHY written from IEEE 802.3 clause 22, within its timing limits" =
  let ls = Lockstep.create (Post_util.load "mdio.s") in
  Lockstep.record ls ~ns_per_cycle:20. "mdio";
  let phy = Mdio_node.create ~addr:1 ~delay:10 in
  let commands =
    [ mdio_read 1 2; mdio_read 1 3; mdio_write 1 0 0x1200; mdio_read 1 0; mdio_read 1 1
    ; mdio_write 1 4 0x0DE1; mdio_read 1 4; mdio_read 5 2; mdio_write 1 2 0x1234; mdio_read 1 2 ]
  in
  let pending = Queue.of_list (List.concat commands) in
  let replies = ref [] in
  let cycles = List.length commands * 80 * 24 in
  for cycle = 0 to cycles - 1 do
    let station_drives = Lockstep.uio_oe ls land 1 = 1 in
    let line =
      if station_drives then Lockstep.uio_out ls land 1 else Option.value phy.drive ~default:1
    in
    ignore (Mdio_node.step phy ~cycle ~mdc:(Lockstep.uo ls land 1) ~line ~station_drives : int option);
    let send = Queue.peek pending in
    let read, wrote = Lockstep.step ?send ~receive:true ls { Model.Pads.zero with uio_in = line } in
    if wrote then ignore (Queue.dequeue_exn pending : int);
    Option.iter read ~f:(fun w -> replies := w :: !replies)
  done;
  if not (List.is_empty phy.errors) then raise_s [%message (phy.errors : string list)];
  List.iter (List.rev phy.frames) ~f:(fun f ->
    printf "PHY %d saw: %s register %d = 0x%04x\n" f.phy (if f.write then "write" else "read") f.reg f.data);
  printf "the chip read: %s\n" (String.concat ~sep:" " (List.rev_map !replies ~f:(sprintf "%04x")));
  let periods = List.map2_exn (List.drop_last_exn phy.rises) (List.tl_exn phy.rises) ~f:(fun a b -> a - b) in
  let highs =
    List.filter_map phy.falls ~f:(fun f -> List.find phy.rises ~f:(fun r -> r < f) |> Option.map ~f:(fun r -> f - r))
  in
  let lows =
    List.filter_map phy.rises ~f:(fun r -> List.find phy.falls ~f:(fun f -> f < r) |> Option.map ~f:(fun f -> r - f))
  in
  let mn l = List.reduce_exn l ~f:Int.min in
  let inside = List.filter periods ~f:(fun p -> p < 100) in
  (* 22.2.2.13: MDC high and low for 160 ns at least, a period of 400 ns at least; 22.3.4: MDIO
     from the station set up 10 ns before the rising edge and held 10 ns after it (no change in
     the cycle of the edge: held 20 ns) *)
  if mn inside * 20 < 400 || mn highs * 20 < 160 || mn lows * 20 < 160 || phy.min_setup * 20 < 10 || phy.hold_bad > 0
  then raise_s [%message "outside clause 22's timing" (mn inside : int) (mn highs : int) (mn lows : int)];
  printf "MDC: period at least %d cycles (%d ns), high and low at least %d and %d cycles; MDIO steady %d+ cycles before each rising edge, %d changes on an edge\n"
    (mn inside) (mn inside * 20) (mn highs) (mn lows) phy.min_setup phy.hold_bad;
  Lockstep.note ls "reads" (List.rev !replies);
  Lockstep.note ls "writes" (List.filter_map phy.frames ~f:(fun f -> if f.write then Some f.data else None) |> List.rev);
  [%expect {|
    PHY 1 saw: read register 2 = 0x0007
    PHY 1 saw: read register 3 = 0xc0f1
    PHY 1 saw: write register 0 = 0x1200
    PHY 1 saw: read register 0 = 0x1200
    PHY 1 saw: read register 1 = 0x782d
    PHY 1 saw: write register 4 = 0x0de1
    PHY 1 saw: read register 4 = 0x0de1
    PHY 1 saw: write register 2 = 0x1234
    PHY 1 saw: read register 2 = 0x0007
    the chip read: 0007 c0f1 1200 782d 0de1 ffff 0007
    MDC: period at least 24 cycles (480 ns), high and low at least 12 and 12 cycles; MDIO steady 4+ cycles before each rising edge, 0 changes on an edge
    |}]
;;

(* ---------------- SD card, nRF24L01+, LoRa: host-driven over spi_master.s ---------------- *)

(* No new engine firmware here: spi_master.s, unchanged since before the freeze, moves the
   bytes, and the host (the test here, on a board the microcontroller next to the chip) runs
   each device's protocol, as host software does over any SPI controller. *)
type spi_bus =
  { ls : Lockstep.t
  ; dev : Spi_device.t
  ; now : float ref (* ns *)
  ; mutable ns_per_cycle : float
  ; log : (int * int) Queue.t (* (byte sent, byte back) *)
  }

let spi_bus ?(ns_per_cycle = 20.) ~now dev =
  { ls = Lockstep.create (Post_util.load "spi_master.s"); dev; now; ns_per_cycle; log = Queue.create () }
;;

(* one cycle of the chip and the device *)
let spi_cycle ?send bus =
  let pads = { Model.Pads.zero with ui_in = bus.dev.miso lsl 4 } in
  let result = Lockstep.step ?send ~receive:true bus.ls pads in
  bus.now := !(bus.now) +. bus.ns_per_cycle;
  let uo = Lockstep.uo bus.ls in
  Spi_device.step bus.dev ~now:!(bus.now) ~sck:(Spi_device.bit uo 1) ~mosi:(Spi_device.bit uo 2)
    ~cs:(Spi_device.bit uo 3);
  result
;;

(* run the chip and the device until every host word has its reply, and CS is high again if
   the last word raises it (the chip sends the last reply a few cycles before it does) *)
let spi_words bus words =
  let pending = Queue.of_list words
  and got = Queue.create () in
  let n = List.length words in
  let raises = Option.value_map (List.last words) ~default:false ~f:(fun w -> w land 0x200 <> 0) in
  let limit = bus.ls.cycle + (400 * n) + 2000 in
  while Queue.length got < n || (raises && bus.dev.cs = 0) do
    if bus.ls.cycle > limit then failwith "an SPI transfer did not finish";
    let read, wrote = spi_cycle ?send:(Queue.peek pending) bus in
    if wrote then ignore (Queue.dequeue_exn pending : int);
    Option.iter read ~f:(Queue.enqueue got)
  done;
  let got = Queue.to_list got in
  List.iter2_exn words got ~f:(fun w g -> Queue.enqueue bus.log (w land 0xFF, g));
  got
;;

(* bytes in one go: CS low before the first if [select], high after the last if [deselect] *)
let spi ?(select = false) ?(deselect = false) bus bytes =
  let last = List.length bytes - 1 in
  spi_words bus
    (List.mapi bytes ~f:(fun k b ->
       b lor (if select && k = 0 then 0x100 else 0) lor if deselect && k = last then 0x200 else 0))
;;

let spi_transaction bus bytes = spi ~select:true ~deselect:true bus bytes

(* the bus left idle for a while: the end of a capture, which a decoder may need to see the last
   rise of CS *)
let spi_idle bus = for _ = 1 to 100 do ignore (spi_cycle bus : int option * bool) done
let hex l = String.concat ~sep:" " (List.map l ~f:(sprintf "%02x"))
let ascii s = List.map (String.to_list s) ~f:Char.to_int
let text l = String.of_char_list (List.map l ~f:Char.of_int_exn)

(* --- SD card --- *)

(* the host's CRCs: CRC7 (x^7 + x^3 + 1) for commands, CRC16 (x^16 + x^12 + x^5 + 1) for data *)
let sd_crc7 bytes =
  List.fold bytes ~init:0 ~f:(fun crc b ->
    let c = ref crc in
    for k = 7 downto 0 do
      let feedback = ((!c lsr 6) lxor (b lsr k)) land 1 in
      c := (!c lsl 1) land 0x7F;
      if feedback = 1 then c := !c lxor 0x09
    done;
    !c)
;;

let sd_crc16 bytes =
  List.fold bytes ~init:0 ~f:(fun crc b ->
    let c = ref (crc lxor (b lsl 8)) in
    for _ = 1 to 8 do
      c := if !c land 0x8000 <> 0 then ((!c lsl 1) lxor 0x1021) land 0xFFFF else (!c lsl 1) land 0xFFFF
    done;
    !c)
;;

(* a command, CS low from its first byte; gives R1, the first byte other than 0xFF within 8 *)
let sd_command bus idx arg =
  let frame = [ 0x40 lor idx; (arg lsr 24) land 0xFF; (arg lsr 16) land 0xFF; (arg lsr 8) land 0xFF; arg land 0xFF ] in
  ignore (spi ~select:true bus (frame @ [ (sd_crc7 frame lsl 1) lor 1 ]) : int list);
  let rec r1 n =
    match spi bus [ 0xFF ] with
    | [ 0xFF ] when n > 1 -> r1 (n - 1)
    | [ r ] -> r
    | _ -> assert false
  in
  r1 8
;;

let sd_bytes bus n = spi bus (List.init n ~f:(fun _ -> 0xFF))
let sd_end bus = ignore (spi ~deselect:true bus [ 0xFF ] : int list)

let%expect_test "SD card in SPI mode over spi_master.s, host-driven: start-up, a block written and read back" =
  (* the examples in the specification's CRC section *)
  assert (sd_crc7 [ 0x40; 0; 0; 0; 0 ] = 0x4A);
  assert (sd_crc16 (List.init 512 ~f:(fun _ -> 0xFF)) = 0x7FA1);
  let now = ref 0. in
  let card = Sdcard_node.create ~clock:(fun () -> !now) in
  let dev =
    Spi_device.create
      ~select:(fun () -> Sdcard_node.select card)
      ~byte:(Sdcard_node.byte card)
      ~deselect:(fun () -> Sdcard_node.deselect card)
      ~clock_deselected:(Sdcard_node.clock_deselected card)
      ()
  in
  (* until the card is ready the host runs the chip at 5 MHz, which makes SCK 333 kHz *)
  let bus = spi_bus ~ns_per_cycle:200. ~now dev in
  Lockstep.record bus.ls ~ns_per_cycle:200. "sdcard";
  let log = ref [] in
  let command idx arg =
    let r = sd_command bus idx arg in
    log := (idx, arg, r) :: !log;
    r
  in
  let note_log data =
    let l = List.rev !log in
    Lockstep.note bus.ls "commands" (List.map l ~f:(fun (i, _, _) -> i));
    Lockstep.note bus.ls "args" (List.map l ~f:(fun (_, a, _) -> a));
    Lockstep.note bus.ls "r1" (List.map l ~f:(fun (_, _, r) -> r));
    Lockstep.note bus.ls "block" data;
    log := []
  in
  (* power-up: 80 clocks with CS and MOSI high *)
  ignore (spi bus (List.init 10 ~f:(fun _ -> 0xFF)) : int list);
  printf "power-up: %d clocks with CS high\n" card.clocks;
  let r = command 0 0 in
  sd_end bus;
  printf "CMD0: R1 %02x\n" r;
  let r = command 8 0x1AA in
  let r7 = sd_bytes bus 4 in
  sd_end bus;
  printf "CMD8 1aa: R1 %02x, then %s\n" r (hex r7);
  let r = command 59 1 in
  sd_end bus;
  printf "CMD59 1 (CRC on): R1 %02x\n" r;
  let rec start acc =
    let r55 = command 55 0 in
    sd_end bus;
    let r41 = command 41 0x40000000 in
    sd_end bus;
    let acc = sprintf "%02x %02x" r55 r41 :: acc in
    if r41 = 0 || List.length acc = 10 then List.rev acc else start acc
  in
  printf "CMD55 and ACMD41 with HCS, R1s: %s\n" (String.concat ~sep:", " (start []));
  let r = command 58 0 in
  let ocr = sd_bytes bus 4 in
  sd_end bus;
  printf "CMD58: R1 %02x, OCR %s\n" r (hex ocr);
  let ready = Option.value_exn card.ready_at in
  (* ready: the host runs the chip at 50 MHz from here on *)
  bus.ns_per_cycle <- 20.;
  Lockstep.set_clock bus.ls 20.;
  let fast_from = !now in
  let block =
    let s = "Block 5 of an SD card, written through the chip's SPI controller. " in
    List.init 512 ~f:(fun k -> Char.to_int s.[k mod String.length s])
  in
  let r = command 24 5 in
  ignore (sd_bytes bus 1 : int list);
  let crc = sd_crc16 block in
  ignore (spi bus ((0xFE :: block) @ [ crc lsr 8; crc land 0xFF ]) : int list);
  let response = List.hd_exn (sd_bytes bus 1) in
  let rec busy n = if [%equal: int list] (sd_bytes bus 1) [ 0x00 ] then busy (n + 1) else n in
  let busy = busy 0 in
  sd_end bus;
  printf "CMD24 block 5: R1 %02x; data response %02x (%s), then busy for %d bytes\n" r response
    (if response land 0x1F = 0x05 then "accepted" else "REJECTED") busy;
  spi_idle bus;
  note_log block;
  (* a second capture of the same run: the stock decoder reads one data block per capture *)
  Lockstep.record bus.ls ~ns_per_cycle:20. "sdcard_read";
  let r = command 17 5 in
  let rec token n =
    match sd_bytes bus 1 with
    | [ 0xFE ] -> n
    | [ 0xFF ] when n < 100 -> token (n + 1)
    | l -> raise_s [%message "no start token" (l : int list)]
  in
  let waited = token 0 in
  let back = sd_bytes bus 514 in
  sd_end bus;
  let data = List.take back 512
  and crc = (List.nth_exn back 512 lsl 8) lor List.nth_exn back 513 in
  printf "CMD17 block 5: R1 %02x; %d bytes of ff, the start token, 512 bytes, CRC16 %s; %s\n" r waited
    (if sd_crc16 data = crc then "right" else "WRONG")
    (if [%equal: int list] data block then "the block written" else "SOMETHING ELSE");
  spi_idle bus;
  note_log data;
  if not (List.is_empty card.errors) then raise_s [%message (card.errors : string list)];
  if not (List.is_empty dev.errors) then raise_s [%message (dev.errors : string list)];
  let seen = List.rev card.seen in
  printf "the card saw: %s; every CRC7 %s\n"
    (String.concat ~sep:" " (List.map seen ~f:Sdcard_node.name))
    (if List.for_all seen ~f:(fun (_, _, _, ok) -> ok) then "right" else "WRONG");
  let p = Spi_device.min_period in
  printf "SCK until the card was ready: %.0f kHz at most (400 allowed); after: %.2f MHz\n"
    (1e6 /. Option.value_exn (p dev ~until:ready))
    (1000. /. Option.value_exn (p dev ~from:fast_from));
  [%expect {|
    power-up: 80 clocks with CS high
    CMD0: R1 01
    CMD8 1aa: R1 01, then 00 00 01 aa
    CMD59 1 (CRC on): R1 01
    CMD55 and ACMD41 with HCS, R1s: 01 01, 01 01, 01 00
    CMD58: R1 00, OCR c0 ff 80 00
    CMD24 block 5: R1 00; data response 05 (accepted), then busy for 4 bytes
    CMD17 block 5: R1 00; 2 bytes of ff, the start token, 512 bytes, CRC16 right; the block written
    the card saw: CMD0 CMD8 CMD59 CMD55 ACMD41 CMD55 ACMD41 CMD55 ACMD41 CMD58 CMD24 CMD17; every CRC7 right
    SCK until the card was ready: 333 kHz at most (400 allowed); after: 3.33 MHz
    |}]
;;

(* --- nRF24L01+ --- *)

let%expect_test "nRF24L01+ over spi_master.s, host-driven: registers, a packet received, a payload loaded" =
  let radio = Nrf24_node.create () in
  let dev =
    Spi_device.create
      ~select:(fun () -> Nrf24_node.select radio)
      ~byte:(Nrf24_node.byte radio)
      ~deselect:(fun () -> Nrf24_node.deselect radio)
      ()
  in
  let bus = spi_bus ~now:(ref 0.) dev in
  Lockstep.record bus.ls "nrf24l01";
  let log = ref [] in
  (* one command: STATUS comes back first, then the data *)
  let command c data =
    let r = spi_transaction bus (c :: data) in
    log := (c, data, r) :: !log;
    List.hd_exn r, List.tl_exn r
  in
  let read name a n =
    let status, v = command a (List.init n ~f:(fun _ -> 0xFF)) in
    printf "R_REGISTER %s: STATUS %02x, %s\n" name status (hex (List.rev v))
  in
  let write name a v =
    let status, _ = command (0x20 lor a) v in
    printf "W_REGISTER %s %s: STATUS %02x\n" name (hex (List.rev v)) status
  in
  let nop () =
    let status, _ = command 0xFF [] in
    printf "NOP: STATUS %02x\n" status
  in
  nop ();
  read "CONFIG" 0x00 1;
  read "RF_CH" 0x05 1;
  read "RX_ADDR_P0" 0x0A 5;
  read "FIFO_STATUS" 0x17 1;
  write "RF_CH" 0x05 [ 0x4C ];
  read "RF_CH" 0x05 1;
  write "RX_ADDR_P0" 0x0A [ 0xE5; 0xD4; 0xC3; 0xB2; 0xA1 ];
  read "RX_ADDR_P0" 0x0A 5;
  write "RX_PW_P0" 0x11 [ 4 ];
  write "CONFIG" 0x00 [ 0x0B ];
  Nrf24_node.receive radio ~pipe:0 (ascii "ping");
  printf "a packet arrives on pipe 0\n";
  nop ();
  let status, p = command 0x61 [ 0xFF; 0xFF; 0xFF; 0xFF ] in
  printf "R_RX_PAYLOAD: STATUS %02x, %S\n" status (text p);
  write "STATUS" 0x07 [ 0x40 ];
  nop ();
  read "FIFO_STATUS" 0x17 1;
  let status, _ = command 0xA0 (ascii "pong") in
  printf "W_TX_PAYLOAD \"pong\": STATUS %02x\n" status;
  read "FIFO_STATUS" 0x17 1;
  let status, _ = command 0xE1 [] in
  printf "FLUSH_TX: STATUS %02x\n" status;
  read "FIFO_STATUS" 0x17 1;
  spi_idle bus;
  if not (List.is_empty radio.errors) then raise_s [%message (radio.errors : string list)];
  if not (List.is_empty dev.errors) then raise_s [%message (dev.errors : string list)];
  print_endline (Spi_device.timing_line dev);
  let l = List.rev !log in
  let pick f = List.concat_map l ~f:(fun (c, d, r) -> f c d (List.tl_exn r)) in
  Lockstep.note bus.ls "commands" (List.map l ~f:(fun (c, _, _) -> c));
  Lockstep.note bus.ls "status" (List.map l ~f:(fun (_, _, r) -> List.hd_exn r));
  Lockstep.note bus.ls "registers" (pick (fun c _ r -> if c land 0xE0 = 0 then List.rev r else []));
  Lockstep.note bus.ls "writes" (pick (fun c d _ -> if c land 0xE0 = 0x20 then List.rev d else []));
  Lockstep.note bus.ls "payloads"
    (pick (fun c d r -> if c = 0x61 then r else if c = 0xA0 then d else []));
  [%expect {|
    NOP: STATUS 0e
    R_REGISTER CONFIG: STATUS 0e, 08
    R_REGISTER RF_CH: STATUS 0e, 02
    R_REGISTER RX_ADDR_P0: STATUS 0e, e7 e7 e7 e7 e7
    R_REGISTER FIFO_STATUS: STATUS 0e, 11
    W_REGISTER RF_CH 4c: STATUS 0e
    R_REGISTER RF_CH: STATUS 0e, 4c
    W_REGISTER RX_ADDR_P0 a1 b2 c3 d4 e5: STATUS 0e
    R_REGISTER RX_ADDR_P0: STATUS 0e, a1 b2 c3 d4 e5
    W_REGISTER RX_PW_P0 04: STATUS 0e
    W_REGISTER CONFIG 0b: STATUS 0e
    a packet arrives on pipe 0
    NOP: STATUS 40
    R_RX_PAYLOAD: STATUS 40, "ping"
    W_REGISTER STATUS 40: STATUS 4e
    NOP: STATUS 0e
    R_REGISTER FIFO_STATUS: STATUS 0e, 11
    W_TX_PAYLOAD "pong": STATUS 0e
    R_REGISTER FIFO_STATUS: STATUS 0e, 01
    FLUSH_TX: STATUS 0e
    R_REGISTER FIFO_STATUS: STATUS 0e, 11
    SCK 3.33 MHz at most, high 60 ns and low 240 ns at least; MOSI steady 100 ns before each rising edge; CS high 140 ns between transactions
    |}]
;;

(* --- LoRa --- *)

let%expect_test "SX1276 LoRa radio over spi_master.s, host-driven: registers, a packet sent, one received" =
  let radio = Sx127x_node.create () in
  let dev =
    Spi_device.create
      ~select:(fun () -> Sx127x_node.select radio)
      ~byte:(Sx127x_node.byte radio)
      ~deselect:(fun () -> Sx127x_node.deselect radio)
      ()
  in
  let bus = spi_bus ~now:(ref 0.) dev in
  Lockstep.record bus.ls "sx127x";
  let read a n = List.tl_exn (spi_transaction bus (a :: List.init n ~f:(fun _ -> 0x00))) in
  let write a data = ignore (spi_transaction bus ((0x80 lor a) :: data) : int list) in
  let reg a = List.hd_exn (read a 1) in
  let mhz l = Float.of_int (List.fold l ~init:0 ~f:(fun a b -> (a lsl 8) lor b)) *. 32. /. 524288. in
  let poll flag =
    let rec go n =
      let f = reg 0x12 in
      if f land flag <> 0 || n = 0 then f else go (n - 1)
    in
    go 10
  in
  printf "RegVersion: %02x\n" (reg 0x42);
  let frf = read 0x06 3 in
  printf "RegFrf at reset: %s (%.3f MHz)\n" (hex frf) (mhz frf);
  write 0x01 [ 0x00 ];
  write 0x01 [ 0x80 ];
  write 0x01 [ 0x81 ];
  printf "sleep, LoRa mode, standby: RegOpMode %02x\n" (reg 0x01);
  write 0x06 [ 0xD9; 0x00; 0x00 ];
  let frf = read 0x06 3 in
  printf "RegFrf written d9 00 00 in one burst, reads %s (%.3f MHz)\n" (hex frf) (mhz frf);
  let base = reg 0x0E in
  write 0x0D [ base ];
  write 0x00 (ascii "hello");
  write 0x22 [ 5 ];
  write 0x01 [ 0x83 ];
  let flags = poll 0x08 in
  write 0x12 [ 0x08 ];
  printf "transmit: 5 bytes into the FIFO from %02x, RegPayloadLength 5, transmit mode; RegIrqFlags %02x, %02x once cleared; RegOpMode %02x\n"
    base flags (reg 0x12) (reg 0x01);
  printf "the radio sent: %s\n" (String.concat ~sep:", " (List.rev_map radio.sent ~f:(fun p -> sprintf "%S" (text p))));
  write 0x01 [ 0x85 ];
  Sx127x_node.receive radio (ascii "world!");
  let flags = poll 0x40 in
  let n = reg 0x13
  and at = reg 0x10 in
  write 0x0D [ at ];
  let p = read 0x00 n in
  write 0x12 [ 0xFF ];
  printf "receive: a packet arrives; RegIrqFlags %02x, RegRxNbBytes %d, RegFifoRxCurrentAddr %02x; read from the FIFO: %S; flags %02x once cleared\n"
    flags n at (text p) (reg 0x12);
  spi_idle bus;
  if not (List.is_empty radio.errors) then raise_s [%message (radio.errors : string list)];
  if not (List.is_empty dev.errors) then raise_s [%message (dev.errors : string list)];
  print_endline (Spi_device.timing_line dev);
  let l = Queue.to_list bus.log in
  Lockstep.note bus.ls "mosi" (List.map l ~f:fst);
  Lockstep.note bus.ls "miso" (List.map l ~f:snd);
  [%expect {|
    RegVersion: 12
    RegFrf at reset: 6c 80 00 (434.000 MHz)
    sleep, LoRa mode, standby: RegOpMode 81
    RegFrf written d9 00 00 in one burst, reads d9 00 00 (868.000 MHz)
    transmit: 5 bytes into the FIFO from 80, RegPayloadLength 5, transmit mode; RegIrqFlags 08, 00 once cleared; RegOpMode 81
    the radio sent: "hello"
    receive: a packet arrives; RegIrqFlags 50, RegRxNbBytes 6, RegFifoRxCurrentAddr 00; read from the FIFO: "world!"; flags 00 once cleared
    SCK 3.33 MHz at most, high 60 ns and low 240 ns at least; MOSI steady 100 ns before each rising edge; CS high 140 ns between transactions
    |}]
;;
