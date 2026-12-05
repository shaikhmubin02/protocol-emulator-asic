(* The protocols of docs/post-freeze/next.md, whose predictions were written before any of this
   firmware: firmware and configuration only, on the chip as it was taped out, each run on the
   engine RTL in lockstep with the model against a model of the other end written from the
   protocol's specification. *)
open! Core
open Pemu

(* ---------------- Morse code ---------------- *)

(* every character the keyer has a signal for, in upper and lower case; '#' has none *)
let morse_text = "The quick brown fox jumps over the lazy dog 0123456789 .,:?'-/()\"=+@ Q#R"

(* run morse.s with a tick (cycles) and ticks per dot until the text is sent and the key has been
   up for [idle_dots] more *)
let morse_run ?record ?(idle_dots = 12) ~tick ~ticks_per_dot text =
  let ls = Lockstep.create (Post_util.load "morse.s") in
  Option.iter record ~f:(fun name -> Lockstep.record ls ~ns_per_cycle:20. name);
  let pending = Queue.of_list ([ tick; ticks_per_dot ] @ List.map (String.to_list text) ~f:Char.to_int) in
  let dot = tick * ticks_per_dot in
  let key = Queue.create ()
  and tone = Queue.create () in
  let idle = ref 0 in
  while !idle < idle_dots * dot do
    let send = Queue.peek pending in
    let _, wrote = Lockstep.step ?send ls Model.Pads.zero in
    if wrote then ignore (Queue.dequeue_exn pending : int);
    let uo = Lockstep.uo ls in
    Queue.enqueue key (uo land 1);
    Queue.enqueue tone ((uo lsr 1) land 1);
    if Queue.is_empty pending && uo land 1 = 0 then incr idle else idle := 0
  done;
  ls, Morse_node.read ~dot ~key:(Queue.to_array key) ~tone:(Queue.to_array tone)
;;

let%expect_test "morse.s: every character of the keyer, with the timing of ITU-R M.1677-1, read by a receiver written from it" =
  (* the shortest tick and about the shortest dot the program allows, so its longest paths
     between two ticks and its longest look-up are tested *)
  let tick = 32
  and ticks_per_dot = 13 in
  let ls, r = morse_run ~record:"morse" ~tick ~ticks_per_dot morse_text in
  if not (List.is_empty r.errors) then raise_s [%message (r.errors : string list)];
  let count l = List.map (List.sort_and_group l ~compare:Int.compare) ~f:(fun g -> sprintf "%d x %d" (List.length g) (List.hd_exn g)) in
  let mn l = List.reduce_exn l ~f:Int.min
  and mx l = List.reduce_exn l ~f:Int.max in
  printf "read: %s\n" r.text;
  printf "marks, in dots: %s\n" (String.concat ~sep:", " (count r.marks));
  printf "spaces, in dots: %s\n" (String.concat ~sep:", " (count r.spaces));
  printf "every mark and space a whole number of dots of %d cycles\n" (tick * ticks_per_dot);
  printf "sidetone: half periods %d to %d cycles; high while the key is up: %d cycles; late at key down: %d\n"
    (mn r.tone_half_periods) (mx r.tone_half_periods) r.tone_while_up r.tone_late;
  (* what sigrok's decoder should read: the letters, without the spaces between words *)
  Lockstep.note ls "letters"
    (List.filter_map (String.to_list r.text) ~f:(fun c -> if Char.equal c ' ' then None else Some (Char.to_int c)));
  [%expect {|
    read: the quick brown fox jumps over the lazy dog 0123456789 .,:?'-/()"=+@ qr
    marks, in dots: 120 x 1, 115 x 3
    spaces, in dots: 175 x 1, 48 x 3, 11 x 7
    every mark and space a whole number of dots of 416 cycles
    sidetone: half periods 32 to 32 cycles; high while the key is up: 0 cycles; late at key down: 0
    |}]
;;

let%expect_test "morse.s: an 800 Hz sidetone at 50 MHz, the longest tick in use" =
  (* 31250 cycles a tick is 800 Hz; at 96 ticks a dot this is 20 words a minute (60 ms dots),
     too long to simulate here, so a dot is one tick: the same program, a smaller count *)
  let tick = 31_250 in
  let _, r = morse_run ~idle_dots:4 ~tick ~ticks_per_dot:1 "et" in
  if not (List.is_empty r.errors) then raise_s [%message (r.errors : string list)];
  let periods = List.dedup_and_sort r.tone_half_periods ~compare:Int.compare in
  printf "read: %s; marks %s, spaces %s dots\n" r.text
    (String.concat ~sep:" " (List.map r.marks ~f:Int.to_string))
    (String.concat ~sep:" " (List.map r.spaces ~f:Int.to_string));
  printf "sidetone half periods: %s cycles (%.1f Hz); high while the key is up: %d cycles\n"
    (String.concat ~sep:" " (List.map periods ~f:Int.to_string))
    (50e6 /. (2. *. Float.of_int tick)) r.tone_while_up;
  [%expect {|
    read: et; marks 1 3, spaces 3 dots
    sidetone half periods: 31250 cycles (800.0 Hz); high while the key is up: 0 cycles
    |}]
;;

(* ---------------- Qi ---------------- *)

(* run qi_tx.s: the half-bit tick, the preamble length, then the packets (header and message;
   the program adds the checksum). Stops when the line has been still for [still] bits after the
   last word was taken. *)
let qi_run ?record ?(scale = 1) ~tick ~preamble ~still packets =
  let ls = Lockstep.create ~fabric:(Pemu_post.Fabric_post.bmc_tx ~n_le:Model.n_le) (Post_util.load "qi_tx.s") in
  Option.iter record ~f:(fun name -> Lockstep.record ls ~ns_per_cycle:(20. *. Float.of_int scale) name);
  let pending = Queue.of_list ([ tick; preamble ] @ List.concat_map packets ~f:(fun (h, m) -> h :: m)) in
  let line = Queue.create () in
  let quiet = ref 0
  and moved = ref false in
  while not (Queue.is_empty pending && !moved && !quiet >= still * 2 * tick) do
    let send = Queue.peek pending in
    let _, wrote = Lockstep.step ?send ls Model.Pads.zero in
    if wrote then ignore (Queue.dequeue_exn pending : int);
    let v = Lockstep.uo ls land 1 in
    if Queue.length line > 0 && v <> Queue.last_exn line then (moved := true; quiet := 0) else incr quiet;
    Queue.enqueue line v
  done;
  ls, Qi_node.read ~bit:(2 * tick) (Queue.to_array line)
;;

(* one packet of each message size range in Table 25, as a receiver could send them *)
let qi_packets =
  [ 0x01, [ 0x80 ] (* Signal Strength *)
  ; 0x71, [ 0x11; 0x12; 0x34; 0x81; 0x23; 0x45; 0x67 ] (* Identification: version 1.1, Ext set *)
  ; 0x81, [ 0x01; 0x23; 0x45; 0x67; 0x89; 0xab; 0xcd; 0xef ] (* Extended Identification *)
  ; 0x51, [ 0x0a; 0x00; 0x00; 0x42; 0x00 ] (* Configuration: 5 W, window 32 ms, offset 8 ms *)
  ; 0x03, [ 0xfb ] (* Control Error: -5 *)
  ; 0x04, [ 0x40 ] (* Received Power *)
  ; 0x05, [ 0x64 ] (* Charge Status: 100% *)
  ; 0xa4, List.init 12 ~f:(fun k -> 0x10 + k) (* Proprietary, 12 bytes *)
  ; 0xe2, List.init 20 ~f:(fun k -> 0xff - (7 * k)) (* Proprietary, 20 bytes *)
  ; 0x02, [ 0x01 ] (* End Power Transfer: Charge Complete *)
  ]
;;

let qi_print ~ms_per_cycle (r : Qi_node.t) =
  if not (List.is_empty r.errors) then raise_s [%message (r.errors : string list)];
  List.iter r.packets ~f:(fun p ->
    printf "%02x: %d message bytes, checksum %02x, preamble %d bits\n" p.header (List.length p.message) p.checksum p.preamble_bits);
  let ms c = Float.of_int c *. ms_per_cycle in
  (* 5.2.2.2: f_CLK is 2 kHz +- 4%, so transitions come half a bit (250 us at 2 kHz) or a bit
     (500 us) apart, at a clock of 1920 to 2080 Hz *)
  List.iter r.intervals ~f:(fun c ->
    let us = ms c *. 1000. in
    let at nominal = Float.(us >= nominal / 1.04 && us <= nominal / 0.96) in
    if not (at 250. || at 500.) then raise_s [%message "transitions outside 2 kHz +- 4%" (us : float)]);
  printf "transitions %s cycles apart (%s us)\n"
    (String.concat ~sep:" and " (List.map r.intervals ~f:Int.to_string))
    (String.concat ~sep:" and " (List.map r.intervals ~f:(fun c -> sprintf "%.0f" (ms c *. 1000.))));
  match r.packets with
  | _ :: _ :: _ ->
    let pairs = List.zip_exn (List.drop_last_exn r.packets) (List.tl_exn r.packets) in
    let silent = List.map pairs ~f:(fun (a, b) -> ms (b.preamble_start - a.end_))
    and start = List.map pairs ~f:(fun (a, b) -> ms (b.start - a.end_)) in
    let mn l = List.reduce_exn l ~f:Float.min
    and mx l = List.reduce_exn l ~f:Float.max in
    if Float.(mn silent < 6. || mn start < 11.5 || mx start > 19.)
    then raise_s [%message "outside Table 17" (silent : float list) (start : float list)];
    printf "silent %.3f to %.3f ms (t_silent: 6 at least); next packet %.3f to %.3f ms after one ends (t_start: 11.5 to 19)\n"
      (mn silent) (mx silent) (mn start) (mx start)
  | _ -> ()
;;

let%expect_test "qi_tx.s: Qi packets of every size range, within the timing limits of Qi v1.2.3, read by a power transmitter written from it" =
  (* 50 times faster than real time: a half bit is 250 cycles, and the recording is written at
     1 us a cycle, so it has the real timing *)
  let ls, r = qi_run ~record:"qi" ~scale:50 ~tick:250 ~preamble:11 ~still:20 qi_packets in
  qi_print ~ms_per_cycle:0.001 r;
  let sent = List.map qi_packets ~f:(fun (h, m) -> h, m) in
  let got = List.map r.packets ~f:(fun p -> p.header, p.message) in
  printf "the transmitter read what the host sent: %b\n" ([%equal: (int * int list) list] sent got);
  (* What sigrok's Qi decoder can read. It takes a ONE bit at the edge that starts the next bit,
     so it sees a packet's last stop bit only if an edge follows it: the line going back to 0,
     the modulator off. The line is 0 before each packet, the preamble has an even number of
     transitions and every byte an odd number, so the line is high after a packet with an odd
     number of bytes and low after one with an even number: for those the decoder never sees
     the checksum byte. The transmitter here reads all of them (above). *)
  let odd p = (List.length p.Qi_node.message + 2) % 2 = 1 in
  Lockstep.note ls "bytes"
    (List.concat_map r.packets ~f:(fun p -> (p.header :: p.message) @ if odd p then [ p.checksum ] else []));
  Lockstep.note ls "checksums" (List.filter_map r.packets ~f:(fun p -> if odd p then Some 1 else None));
  [%expect {|
    01: 1 message bytes, checksum 81, preamble 11 bits
    71: 7 message bytes, checksum c6, preamble 11 bits
    81: 8 message bytes, checksum 81, preamble 11 bits
    51: 5 message bytes, checksum 19, preamble 11 bits
    03: 1 message bytes, checksum f8, preamble 11 bits
    04: 1 message bytes, checksum 44, preamble 11 bits
    05: 1 message bytes, checksum 61, preamble 11 bits
    a4: 12 message bytes, checksum a4, preamble 11 bits
    e2: 20 message bytes, checksum 2e, preamble 11 bits
    02: 1 message bytes, checksum 03, preamble 11 bits
    transitions 250 and 500 cycles apart (250 and 500 us)
    silent 7.515 to 7.521 ms (t_silent: 6 at least); next packet 13.015 to 13.021 ms after one ends (t_start: 11.5 to 19)
    the transmitter read what the host sent: true
    |}]
;;

let%expect_test "qi_tx.s: a Control Error packet at the real 2 kHz from a 50 MHz clock, with the longest preamble" =
  let _, r = qi_run ~tick:12_500 ~preamble:25 ~still:2 [ 0x03, [ 0x07 ] ] in
  qi_print ~ms_per_cycle:0.00002 r;
  [%expect {|
    03: 1 message bytes, checksum 04, preamble 25 bits
    transitions 12500 and 25000 cycles apart (250 and 500 us)
    |}]
;;

(* ---------------- AVR PDI ---------------- *)

let pdi_tx b = b
let pdi_rx n = 0x100 lor n
let pdi_idle n = 0x200 lor n
let pdi_break = 0x300
let pdi_enable = 0x400

(* a programming session, as the host sends it to pdi.s *)
let pdi_session =
  List.concat
    [ [ pdi_enable ]
    ; [ 0x80; pdi_rx 1 ] (* LDCS STATUS, answered after the guard time of 128 bits *)
    ; [ 0xc2; 0x06 ] (* STCS CTRL: guard time 2 bits *)
    ; [ 0xc1; 0x59 ] (* STCS RESET: hold the device in reset *)
    ; [ 0x81; pdi_rx 1 ] (* LDCS RESET *)
    ; 0xe0 :: Pdi_node.key (* KEY *)
    ; [ 0x80; pdi_rx 1 ] (* LDCS STATUS: NVMEN *)
    ; [ 0x0c; 0x90; 0x00; 0x00; 0x01; pdi_rx 1 ] (* LDS, 4-byte address, 1 byte: DEVID0 *)
    ; [ 0x6b; 0x90; 0x00; 0x00; 0x01 ] (* ST ptr, 4 bytes *)
    ; [ 0xa0; 0x02 ] (* REPEAT 2 *)
    ; [ 0x24; pdi_rx 3 ] (* LD *(ptr++), 1 byte, 3 times: DEVID0..2 *)
    ; [ 0x4c; 0x00; 0x20; 0x00; 0x01; 0xa5 ] (* STS, 4-byte address, 1 byte, to the SRAM *)
    ; [ 0x6b; 0x01; 0x20; 0x00; 0x01 ] (* ST ptr *)
    ; [ 0xa0; 0x03 ] (* REPEAT 3 *)
    ; [ 0x64; 0x11; 0x22; 0x33; 0x44 ] (* ST *(ptr++), 1 byte, 4 times *)
    ; [ 0x6b; 0x00; 0x20; 0x00; 0x01 ]
    ; [ 0xa0; 0x04 ]
    ; [ 0x24; pdi_rx 5 ] (* LD *(ptr++) 5 times: the 5 bytes written *)
    ; [ 0x2b; pdi_rx 4 ] (* LD ptr, 4 bytes: the pointer itself *)
    ; [ 0x0d; 0x00; 0x20; 0x00; 0x01; pdi_rx 2 ] (* LDS, 2 bytes *)
    ; [ pdi_break; pdi_idle 1; pdi_break; pdi_idle 2 ] (* two BREAKs, as the manual suggests to resynchronise *)
    ; [ 0x81; pdi_rx 1 ] (* LDCS RESET: still held *)
    ; [ 0xc1; 0x00 ] (* STCS RESET: let it run *)
    ]
;;

(* What sigrok should read: the instructions, the programmer's operands and the device's data,
   each a number (multi-byte ones least significant byte first) *)
let pdi_note ls (dev : Pdi_node.t) ~from:(i, p, d) =
  let since l n = List.drop (List.rev l) n in
  Lockstep.note ls "insns" (since dev.insns i);
  Lockstep.note ls "prog" (since dev.prog p);
  Lockstep.note ls "dev" (since dev.dev d)
;;

(* With [record], the pads go to <name>.vcd until the last reply before the BREAKs is in, and to
   <name>_after.vcd from the moment the device has seen the second BREAK: the avr_pdi decoder of
   libsigrokdecode 0.5.3 (with sigrok-cli 0.7.2) stops at a BREAK (a TypeError at line 487 of its
   pd.py), so the BREAKs themselves are checked only by the model here. *)
let pdi_run ?record ?gap ~half session =
  let ls = Lockstep.create (Post_util.load "pdi.s") in
  Option.iter record ~f:(fun name -> Lockstep.record ls ~ns_per_cycle:20. name);
  let before_breaks =
    let rec go acc = function
      | [] -> acc
      | w :: _ when w = pdi_break -> acc
      | w :: rest -> go (if w lsr 8 = 1 then acc + (w land 0xff) else acc) rest
    in
    go 0 session
  in
  let part = ref 0
  and marks = ref (0, 0, 0) in
  let dev = Pdi_node.create ?gap () in
  let pending = Queue.of_list (half :: session) in
  let expected = List.sum (module Int) session ~f:(fun w -> if w lsr 8 = 1 then w land 0xff else 0) in
  let replies = ref [] in
  let keeper = ref 0 in
  let after = ref 0 in
  let cycle = ref 0 in
  (* until every word is taken and every reply is in, and 40 more bits *)
  while !after < 80 * half do
    let chip_drives = Lockstep.uio_oe ls land 1 = 1 in
    let line =
      if chip_drives then Lockstep.uio_out ls land 1 else Option.value dev.drive ~default:!keeper
    in
    keeper := line;
    Pdi_node.step dev ~cycle:!cycle ~clk:(Lockstep.uo ls land 1) ~line ~chip_drives;
    let send = Queue.peek pending in
    let read, wrote = Lockstep.step ?send ~receive:true ls { Model.Pads.zero with uio_in = line } in
    if wrote then ignore (Queue.dequeue_exn pending : int);
    Option.iter read ~f:(fun w -> replies := w :: !replies);
    Option.iter record ~f:(fun name ->
      if !part = 0 && List.length !replies = before_breaks
      then (
        pdi_note ls dev ~from:(0, 0, 0);
        Lockstep.record ls ~ns_per_cycle:20. (name ^ "_breaks");
        part := 1);
      if !part = 1 && dev.breaks = 2
      then (
        marks := (List.length dev.insns, List.length dev.prog, List.length dev.dev);
        Lockstep.record ls ~ns_per_cycle:20. (name ^ "_after");
        part := 2));
    if Queue.is_empty pending && List.length !replies = expected then incr after;
    incr cycle;
    if !cycle > 2_000_000 then failwith "pdi: the session did not finish"
  done;
  if Option.is_some record then pdi_note ls dev ~from:!marks;
  ls, dev, List.rev !replies
;;

let pdi_print (dev : Pdi_node.t) replies =
  if not (List.is_empty dev.errors) then raise_s [%message (dev.errors : string list)];
  let mn l = List.reduce_exn l ~f:Int.min
  and mx l = List.reduce_exn l ~f:Int.max in
  printf "the programmer read: %s\n" (String.concat ~sep:" " (List.map replies ~f:(sprintf "%02x")));
  printf "the device decoded %d instructions; enabled %d time(s); %d BREAKs; device resets %d\n"
    (List.length dev.insns) (List.length dev.enabled_at) dev.breaks dev.resets;
  printf "guard times: %s bits; NVMEN %d; held in reset %b\n"
    (String.concat ~sep:" " (List.rev_map dev.guards ~f:Int.to_string))
    ((dev.status lsr 1) land 1) (dev.reset_reg = 0x59);
  printf "PDI_CLK: high %d to %d cycles, low %d to %d; both sides driving PDI_DATA at once: %d cycles\n"
    (mn dev.highs) (mx dev.highs) (mn dev.lows) (mx dev.lows) dev.both_drove
;;

let%expect_test "pdi.s: a programming session with an XMEGA PDI written from the XMEGA AU manual, within its enable timing limits and above its slowest clock" =
  let _, dev, replies = pdi_run ~record:"pdi" ~half:25 pdi_session in
  pdi_print dev replies;
  [%expect {|
    the programmer read: 00 01 02 1e 1e 97 46 a5 11 22 33 44 05 20 00 01 a5 11 01
    the device decoded 21 instructions; enabled 1 time(s); 2 BREAKs; device resets 0
    guard times: 128 2 2 2 2 2 2 2 2 bits; NVMEN 1; held in reset false
    PDI_CLK: high 25 to 25 cycles, low 25 to 25; both sides driving PDI_DATA at once: 0 cycles
    |}]
;;

let%expect_test "pdi.s: the same session at the shortest half period, with IDLE bits between the device's response bytes" =
  let _, dev, replies = pdi_run ~gap:5 ~half:22 pdi_session in
  pdi_print dev replies;
  [%expect {|
    the programmer read: 00 01 02 1e 1e 97 46 a5 11 22 33 44 05 20 00 01 a5 11 01
    the device decoded 21 instructions; enabled 1 time(s); 2 BREAKs; device resets 0
    guard times: 128 2 2 2 2 2 2 2 2 bits; NVMEN 1; held in reset false
    PDI_CLK: high 22 to 22 cycles, low 22 to 22; both sides driving PDI_DATA at once: 0 cycles
    |}]
;;


(* ---------------- ARM ITM over SWO ---------------- *)

let itm_word ?(stamp = false) ~port ~size () =
  port lor ((match size with 1 -> 1 | 2 -> 2 | _ -> 3) lsl 5) lor if stamp then 0x80 else 0
;;

(* (cycles to wait before offering the words, words) *)
let itm_session =
  [ 0, [ 0x0100 ] (* Synchronization *)
  ; 0, List.concat_map (String.to_list "hi chip") ~f:(fun c -> [ itm_word ~port:0 ~size:1 (); Char.to_int c ])
  ; 0, [ itm_word ~stamp:true ~port:1 ~size:2 (); 0x1234 ]
  ; 0, [ itm_word ~stamp:true ~port:2 ~size:4 (); 0xbeef; 0xdead ]
  ; 300_000, [ itm_word ~stamp:true ~port:31 ~size:1 (); 0x05 ] (* after a pause: a 3-byte time *)
  ; 0, [ itm_word ~stamp:true ~port:3 ~size:4 (); 0x0001; 0x0000 ]
  ; 0, [ itm_word ~port:0 ~size:1 (); 0x00 ]
  ]
;;

let%expect_test "itm.s: ITM packets on SWO with local timestamps, read by a trace receiver that follows ARM's documents" =
  let bit = 25 in
  let ls = Lockstep.create (Post_util.load "itm.s") in
  Lockstep.record ls ~ns_per_cycle:20. "itm";
  let pending = Queue.of_list [ bit ] in
  let groups = Queue.of_list itm_session in
  let line = Queue.create () in
  let cycle = ref 0
  and hold_until = ref 0
  and quiet = ref 0 in
  while not (Queue.is_empty groups && Queue.is_empty pending && !quiet > 40 * bit) do
    if Queue.is_empty pending && !cycle >= !hold_until
    then
      Option.iter (Queue.dequeue groups) ~f:(fun (wait, words) ->
        hold_until := !cycle + wait;
        List.iter words ~f:(Queue.enqueue pending));
    let send = if !cycle >= !hold_until then Queue.peek pending else None in
    let _, wrote = Lockstep.step ?send ls Model.Pads.zero in
    if wrote then ignore (Queue.dequeue_exn pending : int);
    let v = Lockstep.uo ls land 1 in
    if Queue.length line > 0 && v = Queue.last_exn line then incr quiet else quiet := 0;
    Queue.enqueue line v;
    incr cycle
  done;
  let r = Itm_node.read ~bit (Queue.to_array line) in
  if not (List.is_empty r.errors) then raise_s [%message (r.errors : string list)];
  printf "%d frames, every edge on the %d-cycle bit grid\n" (List.length r.frames) bit;
  let text = Buffer.create 16 in
  List.iter r.packets ~f:(function
    | Itm_node.Instrumentation { port = 0; size = 1; value; _ } when value >= 0x20 -> Buffer.add_char text (Char.of_int_exn value)
    | p -> print_s [%sexp (p : Itm_node.packet)]);
  printf "port 0 text: %S\n" (Buffer.contents text);
  (* each timestamp against the line: the cycles between the starts of the last bytes of the
     packets it follows *)
  let rec check prev = function
    | Itm_node.Instrumentation { last_byte_at; _ } :: Itm_node.Timestamp { value; _ } :: rest ->
      (match prev with
       | None -> printf "first timestamp: %d cycles since the program started\n" value
       | Some p ->
         printf "timestamp %d, line %d: %s\n" value (last_byte_at - p)
           (if value = last_byte_at - p then "equal" else "DIFFERENT"));
      check (Some last_byte_at) rest
    | _ :: rest -> check prev rest
    | [] -> ()
  in
  check None r.packets;
  (* what sigrok's arm_itm decoder should show: the joined text, the other values, and the
     timestamps added up *)
  Lockstep.note ls "text" (List.map (String.to_list (Buffer.contents text)) ~f:Char.to_int);
  Lockstep.note ls "values"
    (List.concat_map r.packets ~f:(function
       | Itm_node.Instrumentation { port; size; value; _ } when not (port = 0 && size = 1 && value >= 0x20) -> [ port; value ]
       | _ -> []));
  Lockstep.note ls "timestamps"
    (List.folding_map r.packets ~init:0 ~f:(fun acc p ->
       match p with
       | Itm_node.Timestamp { value; _ } -> acc + value, Some (acc + value)
       | _ -> acc, None)
     |> List.filter_opt);
  [%expect {|
    50 frames, every edge on the 25-cycle bit grid
    Sync
    (Instrumentation (port 1) (size 2) (value 4660) (last_byte_at 5532))
    (Timestamp (tc 0) (value 5525))
    (Instrumentation (port 2) (size 4) (value 3735928559) (last_byte_at 7532))
    (Timestamp (tc 0) (value 2000))
    (Instrumentation (port 31) (size 1) (value 5) (last_byte_at 306332))
    (Timestamp (tc 0) (value 298800))
    (Instrumentation (port 3) (size 4) (value 1) (last_byte_at 308582))
    (Timestamp (tc 0) (value 2250))
    (Instrumentation (port 0) (size 1) (value 0) (last_byte_at 309832))
    port 0 text: "hi chip"
    first timestamp: 5525 cycles since the program started
    timestamp 2000, line 2000: equal
    timestamp 298800, line 298800: equal
    timestamp 2250, line 2250: equal
    |}]
;;

(* ---------------- Commodore serial bus (IEC) ---------------- *)

(* run iec.s as the computer against [devices] (Iec_node, cycles in a microsecond [us]) with the
   host words [words], until the last word is taken and [replies] words have come back, then a
   while more; the lines are open collector: each is low if the chip or any device pulls it *)
let iec_run ?record ~us ~devices ~replies words =
  let ls = Lockstep.create (Post_util.load "iec.s") in
  Option.iter record ~f:(fun name -> Lockstep.record ls ~ns_per_cycle:(1000. /. Float.of_int us) name);
  let pending = Queue.of_list words in
  let got = ref [] in
  let drove_high = ref 0 in
  let after = ref 0
  and cycle = ref 0 in
  while !after < 2000 * us do
    let oe = Lockstep.uio_oe ls
    and out = Lockstep.uio_out ls in
    if oe land out land 7 <> 0 then incr drove_high;
    let chip k = if (oe lsr k) land 1 = 1 && (out lsr k) land 1 = 0 then 0 else 1 in
    let data = chip 0 land List.fold devices ~init:1 ~f:(fun a (d : Iec_node.t) -> a land d.data_out)
    and clk = chip 1 land List.fold devices ~init:1 ~f:(fun a (d : Iec_node.t) -> a land d.clk_out)
    and atn = chip 2 in
    List.iter devices ~f:(fun d -> Iec_node.step d ~cycle:!cycle ~atn ~clk ~data);
    let send = Queue.peek pending in
    let read, wrote =
      Lockstep.step ?send ~receive:true ls { Model.Pads.zero with uio_in = data lor (clk lsl 1) lor (atn lsl 2) }
    in
    if wrote then ignore (Queue.dequeue_exn pending : int);
    Option.iter read ~f:(fun w -> got := w :: !got);
    if Queue.is_empty pending && List.length !got >= replies then incr after;
    incr cycle;
    if !cycle > 20_000_000 then failwith "iec: the session did not finish"
  done;
  if !drove_high > 0 then raise_s [%message "the chip drove a line high" (!drove_high : int)];
  ls, List.rev !got
;;

let iec_command b = 0x100 lor b
let iec_data ?(last = false) b = (if last then 0x300 else 0x200) lor b
let iec_release = 0x400
let iec_read = 0x500

(* what the C64 sends for OPEN 15,8,15,"I0", then for reading the status channel, then for
   CLOSE 15: LISTEN 8, OPEN 15, "I0" (EOI on the last byte), UNLISTEN; TALK 8, secondary 15,
   the turnaround, the bytes up to the last, UNTALK; LISTEN 8, CLOSE 15, UNLISTEN *)
let iec_session =
  [ iec_command 0x28; iec_command 0xFF; iec_data (Char.to_int 'I'); iec_data ~last:true (Char.to_int '0')
  ; iec_command 0x3F; iec_release
  ; iec_command 0x48; iec_command 0x6F; iec_read; iec_command 0x5F; iec_release
  ; iec_command 0x28; iec_command 0xEF; iec_command 0x3F; iec_release ]
;;

let iec_status = List.map (String.to_list "00, OK,00,00\r") ~f:Char.to_int

let iec_drive ~us = Iec_node.create ~us ~device:8 ~talk:(fun sa -> if sa = 15 then iec_status else [])

let iec_print ~us (d : Iec_node.t) replies =
  if not (List.is_empty d.errors) then raise_s [%message (d.errors : string list)];
  let name (atn, b, eoi) =
    let s =
      if not atn
      then if b >= 0x20 && b < 0x7f then sprintf "%C" (Char.of_int_exn b) else sprintf "%02x" b
      else if b = 0x3F then "UNLISTEN"
      else if b = 0x5F then "UNTALK"
      else if b land 0xE0 = 0x20 then sprintf "LISTEN %d" (b land 0x1F)
      else if b land 0xE0 = 0x40 then sprintf "TALK %d" (b land 0x1F)
      else if b land 0xF0 = 0x60 then sprintf "SECOND %d" (b land 0xF)
      else if b land 0xF0 = 0xE0 then sprintf "CLOSE %d" (b land 0xF)
      else if b land 0xF0 = 0xF0 then sprintf "OPEN %d" (b land 0xF)
      else sprintf "%02x" b
    in
    if eoi then s ^ " (EOI)" else s
  in
  printf "the drive read: %s\n" (String.concat ~sep:", " (List.rev_map d.received ~f:name));
  printf "the drive sent: %S, EOI on the last byte: %b\n"
    (String.of_char_list (List.rev_map d.sent ~f:(fun (b, _) -> Char.of_int_exn b)))
    (List.equal Bool.equal (List.rev_map d.sent ~f:snd) (List.init (List.length d.sent) ~f:(fun k -> k = List.length d.sent - 1)));
  printf "the computer got: %s\n" (String.concat ~sep:" " (List.map replies ~f:(sprintf "%04x")));
  let u c = Float.of_int c /. Float.of_int us in
  let mn l = List.reduce_exn l ~f:Int.min
  and mx l = List.reduce_exn l ~f:Int.max in
  printf "as talker: Ts %.1f us, Tv %.1f us, Tbb %.1f us, Tr %.1f us at least; Ttk %.1f to %.1f us\n"
    (u d.ts_min) (u d.tv_min) (u d.tbb_min) (u d.tr_min) (u (mn d.ttk)) (u (mx d.ttk));
  printf "as listener: bytes accepted within %.1f us; EOI answered after %.1f us, held %.1f us\n"
    (u d.tf_max) (u (mn d.tye)) (u (mn d.tei))
;;

let%expect_test "iec.s: a command to the drive's channel 15, its status read back and CLOSE, against a drive written from Commodore's documents that checks ten timing limits of the serial bus table" =
  (* 10 times faster than real time: 5 cycles a microsecond, and the recording is written at 200
     ns a cycle, so it has the real timing *)
  let us = 5 in
  let d = iec_drive ~us in
  let ls, replies = iec_run ~record:"iec" ~us ~devices:[ d ] ~replies:16 ((20 * us) :: iec_session) in
  iec_print ~us d replies;
  Lockstep.note ls "bytes" (List.rev_map d.bus ~f:fst);
  Lockstep.note ls "eoi" (List.rev_map d.bus ~f:(fun (_, eoi) -> Bool.to_int eoi));
  [%expect {|
    the drive read: LISTEN 8, OPEN 15, 'I', '0' (EOI), UNLISTEN, TALK 8, SECOND 15, UNTALK, LISTEN 8, CLOSE 15, UNLISTEN
    the drive sent: "00, OK,00,00\r", EOI on the last byte: true
    the computer got: 8000 0030 0030 002c 0020 004f 004b 002c 0030 0030 002c 0030 0030 010d 8000 8000
    as talker: Ts 59.0 us, Tv 60.0 us, Tbb 104.8 us, Tr 24.4 us at least; Ttk 21.4 to 21.4 us
    as listener: bytes accepted within 1.2 us; EOI answered after 266.2 us, held 81.2 us
    |}]
;;

let%expect_test "iec.s: a device that is not there, and one that is not listening" =
  let us = 5 in
  (* no device on the bus: nobody pulls DATA under ATN *)
  let _, replies = iec_run ~us ~devices:[] ~replies:1 [ 20 * us; iec_command 0x28 ] in
  printf "nobody on the bus: %s\n" (String.concat ~sep:" " (List.map replies ~f:(sprintf "%04x")));
  (* device 8 on the bus, LISTEN 9: the commands go through, the data finds no listener *)
  let d = iec_drive ~us in
  let _, replies =
    iec_run ~us ~devices:[ d ] ~replies:2 [ 20 * us; iec_command 0x29; iec_command 0x6F; iec_data 0x41; iec_command 0x3F; iec_release ]
  in
  printf "LISTEN 9 with device 8 there: %s\n" (String.concat ~sep:" " (List.map replies ~f:(sprintf "%04x")));
  if not (List.is_empty d.errors) then raise_s [%message (d.errors : string list)];
  [%expect {|
    nobody on the bus: 8001
    LISTEN 9 with device 8 there: 8001 8000
    |}]
;;

let%expect_test "iec.s: the same at the real rate (20 us = 1000 cycles), with the same timing checks" =
  let us = 50 in
  let d = iec_drive ~us in
  let _, replies = iec_run ~us ~devices:[ d ] ~replies:16 ((20 * us) :: iec_session) in
  iec_print ~us d replies;
  [%expect {|
    the drive read: LISTEN 8, OPEN 15, 'I', '0' (EOI), UNLISTEN, TALK 8, SECOND 15, UNTALK, LISTEN 8, CLOSE 15, UNLISTEN
    the drive sent: "00, OK,00,00\r", EOI on the last byte: true
    the computer got: 8000 0030 0030 002c 0020 004f 004b 002c 0030 0030 002c 0030 0030 010d 8000 8000
    as talker: Ts 59.9 us, Tv 60.0 us, Tbb 100.5 us, Tr 20.4 us at least; Ttk 20.1 to 20.1 us
    as listener: bytes accepted within 0.1 us; EOI answered after 260.6 us, held 80.1 us
    |}]
;;

(* ---------------- SDI-12 ---------------- *)

let sdi12_break = 0x100
let sdi12_wait = 0x400

let sdi12_command s =
  let n = String.length s in
  List.mapi (String.to_list s) ~f:(fun i c -> (if i = n - 1 then 0x300 else 0x200) lor Char.to_int c)
;;

(* run sdi12.s, [speedup] times faster than 1200 baud at 50 MHz, against [sensors] on the line:
   the line is the recorder's TX while its driver is on, else what a sensor drives, else marking
   (0); the line receiver is off while the recorder drives *)
let sdi12_run ?record ~speedup ~sensors ~replies words =
  let bit = 50_000_000. /. 1200. /. Float.of_int speedup in
  let whole = Float.to_int bit in
  let frac = Float.iround_nearest_exn ((bit -. Float.of_int whole) *. 256.) in
  let ls = Lockstep.create (Post_util.load "sdi12.s") in
  Option.iter record ~f:(fun name -> Lockstep.record ls ~ns_per_cycle:(20. *. Float.of_int speedup) name);
  let pending = Queue.of_list (whole :: frac :: words) in
  let got = ref []
  and cycle = ref 0
  and after = ref 0 in
  while !after < Float.to_int (20. *. bit) do
    let uo = Lockstep.uo ls in
    let de = (uo lsr 1) land 1 = 1 in
    let sensor = List.find_map sensors ~f:(fun (s : Sdi12_node.t) -> s.out) in
    let line = if de then uo land 1 else Option.value sensor ~default:0 in
    List.iter sensors ~f:(fun s -> Sdi12_node.step s ~cycle:!cycle ~line ~recorder_drives:de);
    let rx = if de then 0 else line in
    let send = Queue.peek pending in
    let read, wrote = Lockstep.step ?send ~receive:true ls { Model.Pads.zero with ui_in = rx lsl 3 } in
    if wrote then ignore (Queue.dequeue_exn pending : int);
    Option.iter read ~f:(fun w -> got := w :: !got);
    if Queue.is_empty pending && List.length !got >= replies then incr after;
    incr cycle;
    if !cycle > 50_000_000 then failwith "sdi12: the session did not finish"
  done;
  ls, List.rev !got
;;

(* the replies as text: characters, and <8001> for the error words *)
let sdi12_text replies =
  String.concat
    (List.map replies ~f:(fun w ->
       if w land 0x8000 <> 0
       then sprintf "<%04x>" w
       else if w land 0x100 <> 0
       then sprintf "<bad %02x>" (w land 0x7f)
       else if w = 13
       then "<CR>"
       else if w = 10
       then "<LF>\n"
       else String.of_char (Char.of_int_exn w)))
;;

let sdi12_print (s : Sdi12_node.t) replies =
  if not (List.is_empty s.errors) then raise_s [%message (s.errors : string list)];
  printf "the sensor read: %s\n" (String.concat ~sep:" " (List.rev s.commands));
  printf "the recorder got:\n%s" (sdi12_text replies);
  let mn l = List.reduce_exn l ~f:Float.min
  and mx l = List.reduce_exn l ~f:Float.max in
  printf "break %.2f ms; marking after it %.2f ms; at most %.2f ms between a command's characters; line let go %.2f to %.2f ms after a command; edges at most %.1f cycles off the bit grid\n"
    (mn s.breaks) (mn s.markings) s.gap_max (mn s.releases) (mx s.releases) s.edge_off
;;

let sdi12_session =
  List.concat
    [ [ sdi12_break ]; sdi12_command "0!"; sdi12_command "0I!"; sdi12_command "?!"
    ; sdi12_command "0M!"; [ sdi12_wait ]; sdi12_command "0D0!"
    ; sdi12_command "0MC!"; sdi12_command "0D0!" ]
;;

let%expect_test "sdi12.s: a data recorder's session with a sensor written from SDI-12 1.4, within its timing limits" =
  (* the standard's example of a CRC (4.4.12.3): 0D0!0+3.14OqZ<CR><LF> *)
  printf "CRC of \"0+3.14\": %s\n"
    (String.of_char_list (List.map (Sdi12_node.crc_chars (Sdi12_node.of_string "0+3.14")) ~f:Char.of_int_exn));
  (* 100 times faster than real time: a bit is 416.67 cycles, and the recording is written at 2 us
     a cycle, so it has the real timing *)
  let s = Sdi12_node.create ~bit:(50_000. /. 120.) ~ms:500. '0' in
  let ls, replies = sdi12_run ~record:"sdi12" ~speedup:100 ~sensors:[ s ] ~replies:64 sdi12_session in
  sdi12_print s replies;
  let cmds = List.concat_map (List.rev s.commands) ~f:Sdi12_node.of_string in
  Lockstep.note ls "commands" cmds;
  Lockstep.note ls "responses" (List.filter replies ~f:(fun w -> w < 0x100));
  Lockstep.note ls "breaks" [ List.length s.breaks ];
  [%expect {|
    CRC of "0+3.14": OqZ
    the sensor read: 0! 0I! ?! 0M! 0D0! 0MC! 0D0!
    the recorder got:
    0<CR><LF>
    014PEMUTESTSENSOR100<CR><LF>
    0<CR><LF>
    00011<CR><LF>
    0<CR><LF>
    0+3.14<CR><LF>
    00001<CR><LF>
    0+3.14OqZ<CR><LF>
    break 12.50 ms; marking after it 10.00 ms; at most 0.00 ms between a command's characters; line let go 0.00 to 0.00 ms after a command; edges at most 0.7 cycles off the bit grid
    |}]
;;

let%expect_test "sdi12.s: no sensor at the address, and the host's retries" =
  let s = Sdi12_node.create ~bit:(50_000. /. 120.) ~ms:500. '0' in
  let _, replies =
    sdi12_run ~speedup:100 ~sensors:[ s ] ~replies:3
      (List.concat [ [ sdi12_break ]; sdi12_command "1!"; sdi12_command "1!"; sdi12_command "1!" ])
  in
  printf "%s\n" (sdi12_text replies);
  if not (List.is_empty s.errors) then raise_s [%message (s.errors : string list)];
  [%expect {| <8001><8001><8001> |}]
;;

let%expect_test "sdi12.s: acknowledge active at the real 1200 baud" =
  let s = Sdi12_node.create ~bit:(50_000_000. /. 1200.) ~ms:50_000. '0' in
  let _, replies = sdi12_run ~speedup:1 ~sensors:[ s ] ~replies:3 (sdi12_break :: sdi12_command "0!") in
  sdi12_print s replies;
  [%expect {|
    the sensor read: 0!
    the recorder got:
    0<CR><LF>
    break 12.50 ms; marking after it 10.00 ms; at most 0.00 ms between a command's characters; line let go 0.00 to 0.00 ms after a command; edges at most 0.7 cycles off the bit grid
    |}]
;;

(* ---------------- TDM audio ---------------- *)

let%expect_test "tdm_tx.s: 4 slots of 16 bits at 48 kHz from a 49.152 MHz clock, within the timing limits of the TLV320ADC3140's TDM output, read by a receiver written from its data sheet" =
  let ns_per_cycle = 1e9 /. 49.152e6 in
  let ls = Lockstep.create (Post_util.load "tdm_tx.s") in
  Lockstep.record ls ~ns_per_cycle "tdm_tx";
  let first = 0x1234
  and step = 0x4321 in
  let pending = Queue.of_list [ first; step ] in
  let cycles = (12 * 1024) + 100 in
  let bclk = Array.create ~len:cycles 0
  and fsync = Array.create ~len:cycles 0
  and sd = Array.create ~len:cycles 0 in
  for c = 0 to cycles - 1 do
    let send = Queue.peek pending in
    let _, wrote = Lockstep.step ?send ls Model.Pads.zero in
    if wrote then ignore (Queue.dequeue_exn pending : int);
    let uo = Lockstep.uo ls in
    bclk.(c) <- uo land 1;
    fsync.(c) <- (uo lsr 1) land 1;
    sd.(c) <- (uo lsr 2) land 1
  done;
  let r = Tdm_node.read ~ns_per_cycle ~slots:4 ~bits:16 ~bclk ~fsync ~sd in
  if not (List.is_empty r.errors) then raise_s [%message (r.errors : string list)];
  let sent = List.init (List.length r.words) ~f:(fun k -> (first + (k * step)) land 0xFFFF) in
  let mn l = List.reduce_exn l ~f:Int.min
  and mx l = List.reduce_exn l ~f:Int.max in
  printf "%d FSYNC pulses, %d words, each the one sent: %b\n" r.frames (List.length r.words)
    ([%equal: int list] r.words sent);
  printf "first frame: %s\n" (String.concat ~sep:" " (List.map (List.take r.words 4) ~f:(sprintf "%04x")));
  printf "BCLK period %d to %d cycles (%.1f ns, %.4f MHz), high %d to %d, low %d to %d; a frame every %.3f us\n"
    (mn r.periods) (mx r.periods) (Float.of_int (mx r.periods) *. ns_per_cycle)
    (1000. /. (Float.of_int (mx r.periods) *. ns_per_cycle))
    (mn r.highs) (mx r.highs) (mn r.lows) (mx r.lows)
    (64. *. Float.of_int (mx r.periods) *. ns_per_cycle /. 1000.);
  printf "FSYNC and SDOUT change only in the cycle of a BCLK rising edge; FSYNC one BCLK wide, every 64\n";
  Lockstep.note ls "words" r.words;
  [%expect {|
    13 FSYNC pulses, 48 words, each the one sent: true
    first frame: 1234 5555 9876 db97
    BCLK period 16 to 16 cycles (325.5 ns, 3.0720 MHz), high 8 to 8, low 8 to 8; a frame every 20.833 us
    FSYNC and SDOUT change only in the cycle of a BCLK rising edge; FSYNC one BCLK wide, every 64
    |}]
;;

(* ---------------- Apple Desktop Bus ---------------- *)

let adb_talk addr reg = 0x100 lor (addr lsl 4) lor 0x0C lor reg
let adb_listen addr reg = 0x100 lor (addr lsl 4) lor 0x08 lor reg
let adb_reset = 0x400

(* run adb.s as the host of [bus] (Adb_node, 50 cycles a microsecond) with the host words [words],
   until every word is taken and 4 ms pass with no reply *)
let adb_run ?record bus words =
  let ls = Lockstep.create (Post_util.load "adb.s") in
  Option.iter record ~f:(fun name -> Lockstep.record ls ~ns_per_cycle:20. name);
  let pending = Queue.of_list (250 :: words) in
  let got = ref []
  and drove_high = ref 0
  and cycle = ref 0
  and after = ref 0 in
  while !after < 200_000 do
    let oe = Lockstep.uio_oe ls
    and out = Lockstep.uio_out ls in
    if oe land out land 1 = 1 then incr drove_high;
    let host = if oe land 1 = 1 && out land 1 = 0 then 0 else 1 in
    Adb_node.step bus ~cycle:!cycle ~host;
    let send = Queue.peek pending in
    let read, wrote = Lockstep.step ?send ~receive:true ls { Model.Pads.zero with uio_in = Adb_node.line bus } in
    if wrote then ignore (Queue.dequeue_exn pending : int);
    Option.iter read ~f:(fun w ->
      got := w :: !got;
      after := 0);
    if Queue.is_empty pending then incr after;
    incr cycle;
    if !cycle > 3_000_000 then failwith "adb: the session did not finish"
  done;
  if !drove_high > 0 then raise_s [%message "the chip drove the line high" (!drove_high : int)];
  ls, List.rev !got
;;

let%expect_test "adb.s: a keyboard and a mouse, written from Apple's Guide to the Macintosh Family Hardware, within the timing limits of its Table 8-14" =
  (* the keyboard has two key transitions to report (key code 0 down, then up); the mouse a move
     with the button down, Y -1 and X +2 *)
  let bus =
    Adb_node.create ~us:50.
      [ Adb_node.keyboard ~keys:[ [ 0x00; 0x80 ] ] (); Adb_node.mouse ~moves:[ [ 0x7F; 0x82 ] ] () ]
  in
  let words =
    [ adb_reset; adb_talk 2 3; adb_talk 3 3; adb_talk 2 0; adb_talk 2 0; adb_talk 3 0
    ; adb_listen 3 3; 0x223; 0x302 (* address 3, service requests on, handler 2 *)
    ; adb_talk 3 3; adb_talk 3 0 ]
  in
  let _, replies = adb_run ~record:"adb" bus words in
  printf "the host got: %s\n" (String.concat ~sep:" " (List.map replies ~f:(sprintf "%04x")));
  if not (List.is_empty bus.errors) then raise_s [%message (bus.errors : string list)];
  let name c =
    let a = c lsr 4 and r = c land 3 in
    match (c lsr 2) land 3 with
    | 3 -> sprintf "Talk %d R%d" a r
    | 2 -> sprintf "Listen %d R%d" a r
    | 1 -> sprintf "Flush %d" a
    | _ -> "SendReset"
  in
  printf "the devices read: %s\n" (String.concat ~sep:", " (List.rev_map bus.commands ~f:name));
  printf "they answered: %s\n"
    (String.concat ~sep:", "
       (List.rev_map bus.answers ~f:(fun (a, b) -> sprintf "%d: %s" a (String.concat ~sep:" " (List.map b ~f:(sprintf "%02x"))))));
  printf "Listen data: %s; service requests: %d; resets: %d\n"
    (String.concat ~sep:", "
       (List.rev_map bus.listened ~f:(fun (a, b) -> sprintf "%d: %s" a (String.concat ~sep:" " (List.map b ~f:(sprintf "%02x"))))))
    bus.srqs bus.resets;
  let range l = sprintf "%.1f to %.1f" (List.reduce_exn l ~f:Float.min) (List.reduce_exn l ~f:Float.max) in
  printf "the host's times (us): Attention %s, Sync %s, cells %s, a 0 low %s, a 1 low %s, stop bits %s, Listen data after %s\n"
    (range bus.attentions) (range bus.syncs) (range bus.cells) (range bus.lows0) (range bus.lows1) (range bus.stops)
    (range bus.tlts);
  [%expect {|
    the host got: 8000 0062 0001 c002 0063 0001 c002 0000 0080 c002 c000 007f 0082 8002 8000 0063 0002 8002 8000
    the devices read: Talk 2 R3, Talk 3 R3, Talk 2 R0, Talk 2 R0, Talk 3 R0, Listen 3 R3, Talk 3 R3, Talk 3 R0
    they answered: 2: 62 01, 3: 63 01, 2: 00 80, 3: 7f 82, 3: 63 02
    Listen data: 3: 23 02; service requests: 4; resets: 1
    the host's times (us): Attention 800.0 to 800.0, Sync 65.1 to 65.1, cells 99.8 to 100.2, a 0 low 64.8 to 65.0, a 1 low 34.9 to 35.0, stop bits 69.9 to 69.9, Listen data after 210.3 to 210.3
    |}]
;;
