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

let%expect_test "i2s_tx.s: 16-bit stereo at 48 kHz from a 50 MHz clock, read by an I2S receiver written from the I2S specification" =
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
  (* the first 16 words in the order they were sent, right and left in turn *)
  Lockstep.note ls "words" (List.map (List.take r.words 16) ~f:snd);
  [%expect {|
    42 left and 43 right words, 16 bits each
    left rises by 0x0123, right falls by 0x0123, every frame
    BCLK 1.5359 MHz (periods 32 to 33 cycles, high 16 to 17); sample rate 47.997 kHz
    SD and WS steady for at least 13 cycles before every rising edge
    |}]
;;

(* ---------------- MDIO ---------------- *)

let mdio_write phy reg data = [ (1 lsl 10) lor (phy lsl 5) lor reg; data ]
let mdio_read phy reg = [ (2 lsl 10) lor (phy lsl 5) lor reg ]

let%expect_test "mdio.s: clause 22 reads and writes to a PHY written from IEEE 802.3 clause 22" =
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
  let mn l = List.reduce_exn l ~f:Int.min in
  let inside = List.filter periods ~f:(fun p -> p < 100) in
  printf "MDC: period at least %d cycles (%d ns), high at least %d cycles; MDIO steady %d+ cycles before each rising edge, %d changes on an edge\n"
    (mn inside) (mn inside * 20) (mn highs) phy.min_setup phy.hold_bad;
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
    MDC: period at least 24 cycles (480 ns), high at least 12 cycles; MDIO steady 4+ cycles before each rising edge, 0 changes on an edge
    |}]
;;
